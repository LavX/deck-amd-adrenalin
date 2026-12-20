#Requires -Version 5.1
<#
.SYNOPSIS
    Reversible Windows Update display driver overwrite blocker for Steam Deck OLED/LCD.
.DESCRIPTION
    Manages HKLM\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Restrictions\DenyDeviceIDs
    strictly for Steam Deck GPU PCI Hardware IDs (PCI\VEN_1002&DEV_1435 and/or DEV_163F) so
    Windows Update cannot silently downgrade a patched Adrenalin driver back to Valve's older
    inbox/WU driver on Windows 11 Home or Pro.
    Preserves all unrelated user DenyDeviceIDs entries and cleans up cleanly on -Action Unlock.
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Lock', 'Unlock')]
    [string]$Action = 'Status',

    [ValidateSet('Auto', 'Oled', 'Lcd', 'All')]
    [string]$Sku = 'Auto',

    [switch]$DryRun,
    [string]$ReceiptPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common.ps1')

$resolvedSku = $Sku
if ($resolvedSku -eq 'Auto') {
    $det = Get-DeckGpuSku
    $resolvedSku = if ($det.Detected) { $det.Sku } else { 'Oled' }
}

$targetIds = Get-DeckHardwareIdsForSku -Sku $resolvedSku
$before = Get-WuDriverLockState

if ($Action -eq 'Status') {
    Write-Host ''
    Write-Host '=== Windows Update GPU Driver Lock Status ===' -ForegroundColor Cyan
    Write-Host ("  Policy Active  : {0}" -f $(if ($before.IsDeckLocked) { 'LOCKED (Steam Deck GPU protected from WU overwrites)' } else { 'UNLOCKED' })) -ForegroundColor $(if ($before.IsDeckLocked) { 'Green' } else { 'Yellow' })
    Write-Host ("  Deck Locked IDs: {0}" -f $(if ($before.DeckLockedIds.Count -gt 0) { $before.DeckLockedIds -join ', ' } else { 'none' }))
    Write-Host ("  Other User IDs : {0}" -f $before.OtherLockedIds.Count)
    $before | ConvertTo-Json -Depth 4
    return
}

if (-not $DryRun -and -not (Test-IsAdministrator)) {
    throw "Action '$Action' requires Administrator elevation (or pass -DryRun to preview)."
}

$after = $before
if ($Action -eq 'Lock') {
    $merged = @($before.OtherLockedIds) + @($before.DeckLockedIds) + @($targetIds) | Select-Object -Unique
    if ($DryRun) {
        Write-Host "DRY RUN: Would lock Steam Deck ($resolvedSku) GPU PCI IDs against Windows Update: $($targetIds -join ', ')" -ForegroundColor Cyan
    } else {
        Set-WuDenyIdsList -Ids $merged -EnablePolicy $true
        $after = Get-WuDriverLockState
        Write-Host "LOCKED: Windows Update cannot overwrite Steam Deck ($resolvedSku) GPU driver ($($after.DeckLockedIds.Count) PCI IDs protected)." -ForegroundColor Green
        Write-Host '  Note: install / rollback automatically pause and re-arm this lock; run "wu-unlock" anytime to disable.' -ForegroundColor Gray
    }
} elseif ($Action -eq 'Unlock') {
    $remaining = @(if ($Sku -eq 'All' -or $Sku -eq 'Auto') {
        $before.OtherLockedIds
    } else {
        $before.LockedIds | Where-Object { $targetIds -notcontains $_ }
    })
    if ($DryRun) {
        Write-Host "DRY RUN: Would remove Steam Deck GPU PCI IDs from DenyDeviceIDs (preserving $(@($remaining).Count) unrelated entry/entries)." -ForegroundColor Cyan
    } else {
        Set-WuDenyIdsList -Ids $remaining -EnablePolicy:(@($remaining).Count -gt 0)
        $after = Get-WuDriverLockState
        Write-Host "UNLOCKED: Removed Steam Deck GPU PCI IDs from Windows Update DenyDeviceIDs (preserved $(@($after.OtherLockedIds).Count) unrelated entry/entries)." -ForegroundColor Green
    }
}

$out = [ordered]@{
    Schema = 'deck-amd-adrenalin-wu-lock/v1'
    Timestamp = (Get-Date).ToUniversalTime().ToString('o')
    Action = $Action
    Sku = $resolvedSku
    DryRun = [bool]$DryRun
    Before = $before
    After = $after
}
if (-not [string]::IsNullOrWhiteSpace($ReceiptPath)) {
    $parent = Split-Path -Parent $ReceiptPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    [IO.File]::WriteAllText($ReceiptPath, ($out | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
}
$out | ConvertTo-Json -Depth 6
