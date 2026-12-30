#Requires -Version 5.1
<#
.SYNOPSIS
    Pure PowerShell 5.1 + inline C# KMD patcher for AMD Adrenalin (25.10.45.xx branch)
    targeting Steam Deck OLED (DEV_1435) and Steam Deck LCD (DEV_163F).
.DESCRIPTION
    Zero external dependencies (no Python, no pip, no third-party DLLs).
    Supports two Steam Deck SKUs:
      - Oled (default) : 13 patches (AMDGCF bypass + VCE SWIP-12 skip + 11 verified
                         0x163F -> 0x1435 Van Gogh substitutions; 14 patches when
                         -EnableExperimentalVsrKmd is set).
      - Lcd            : 2 patches (AMDGCF bypass + VCE SWIP-12 skip; 3 patches when
                         -EnableExperimentalVsrKmd is set), preserving all native
                         DEV_163F sites untouched.

    Supports two discovery modes:
      - Recipe  : Fail-closed exact patching against a pinned JSON recipe (e.g. recipes\26.12.1.json),
                  verifying input SHA256, size, original PE CheckSum, all patch pre-condition &
                  context-guard bytes, and all skipped non-target 0x163F sites.
      - Pattern : Portable 25.10.45.xx pattern discovery that locates AMDGCF verifier, VCE SWIP-12,
                  the VideoUpscale (VSR) APU allowlist jump, and (for OLED) every verified Van Gogh
                  0x163F site across .text / .rdata (0xDEADCAFE TTL rows) / .data (membership +
                  family-0x90 ASIC caps) / PAGEKMDD while strictly skipping .rdata float 1.0f,
                  PAGED3PR, PAGEDCIR, and non-CMP immediates. Fails fast with UNSUPPORTED BRANCH on
                  RDNA 3/4 (26.20+) KMDs lacking Van Gogh family-0x90 TTL rows.
      - Auto    : Uses Recipe mode when -RecipePath is provided and matches the source SHA256;
                  otherwise runs Pattern mode automatically.

    Cleanly strips the trailing stale AMD Authenticode certificate table (zeroes PE Optional
    Header Security DataDirectory[4] and truncates trailing cert bytes), recomputes and verifies
    the PE Optional Header CheckSum (pure C# + imagehlp.dll!CheckSumMappedFile cross-check),
    and writes patch-receipt.json.
.EXAMPLE
    .\src\Patch-VanGoghKmd.ps1 -SourcePath .\work\extracted\Packages\Drivers\Display2\WT6A_INF\B026884\amdkmdag.sys `
        -OutputPath .\work\patched\amdkmdag.sys -RecipePath .\recipes\26.12.1.json -Sku Oled
.EXAMPLE
    .\src\Patch-VanGoghKmd.ps1 -SourcePath .\amdkmdag.sys -OutputPath .\amdkmdag.lcd.sys -Sku Lcd -Mode Pattern -DryRun
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SourcePath,

    [Parameter(Mandatory = $true)]
    [string]$OutputPath,

    [string]$ReceiptPath,

    [string]$RecipePath,

    [ValidateSet('Auto', 'Recipe', 'Pattern')]
    [string]$Mode = 'Auto',

    [ValidateSet('Oled', 'Lcd')]
    [string]$Sku = 'Oled',

    [switch]$EnableExperimentalVsrKmd,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$csharpSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace DeckAmdAdrenalinV2
{
    public sealed class PeSectionInfo
    {
        public string Name;
        public uint VirtualSize;
        public uint VirtualAddress;
        public uint SizeOfRawData;
        public uint PointerToRawData;
        public uint Characteristics;
        public bool IsExecutable { get { return (Characteristics & 0x20000000u) != 0u; } }
    }

    public sealed class PeHeaderInfo
    {
        public int PeOffset;
        public int OptionalHeaderOffset;
        public int ChecksumFieldOffset;
        public int SecurityDirVaOffset;
        public int SecurityDirSizeOffset;
        public ulong ImageBase;
        public uint OriginalChecksum;
        public uint SecurityDirVa;
        public uint SecurityDirSize;
        public int BodyLength;
        public List<PeSectionInfo> Sections = new List<PeSectionInfo>();
    }

    public sealed class PatchEntry
    {
        public int Id;
        public string Name;
        public string Section;
        public int Offset;
        public ulong Va;
        public byte[] Before;
        public byte[] After;
        public int GuardOffset;
        public byte[] GuardBytes;
        public string Purpose;
    }

    public sealed class SkippedEntry
    {
        public int Offset;
        public ulong Va;
        public string Section;
        public string Reason;
    }

    public sealed class PatchResult
    {
        public string ModeUsed;
        public string Sku;
        public bool VsrUnlockEnabled;
        public int SourceSize;
        public string SourceSha256;
        public uint SourceChecksum;
        public uint StrippedCertOffset;
        public uint StrippedCertSize;
        public int OutputSize;
        public string OutputSha256;
        public uint OutputChecksum;
        public bool ChecksumValid;
        public bool SecurityDirectoryZeroed;
        public int CodeAndDataBytesChanged;
        public int PeHeaderBytesChanged;
        public int TotalBodyBytesChanged;
        public int Body163fBefore;
        public int Body163fAfter;
        public int Body1435Before;
        public int Body1435After;
        public List<PatchEntry> Patches = new List<PatchEntry>();
        public List<SkippedEntry> SkippedSites = new List<SkippedEntry>();
        public byte[] OutputBytes;
    }

    public static class KmdPatcher
    {
        [DllImport("imagehlp.dll", SetLastError = true)]
        private static extern IntPtr CheckSumMappedFile(
            IntPtr baseAddress,
            uint fileLength,
            out uint headerSum,
            out uint checkSum);

        public static byte[] ParseHex(string hex)
        {
            if (string.IsNullOrWhiteSpace(hex)) return new byte[0];
            var sb = new StringBuilder(hex.Length);
            for (int i = 0; i < hex.Length; i++)
            {
                char c = hex[i];
                if (!char.IsWhiteSpace(c)) sb.Append(c);
            }
            string clean = sb.ToString();
            if ((clean.Length & 1) != 0)
                throw new ArgumentException("Invalid hex string length: " + hex);
            byte[] res = new byte[clean.Length / 2];
            for (int i = 0; i < res.Length; i++)
            {
                res[i] = Convert.ToByte(clean.Substring(i * 2, 2), 16);
            }
            return res;
        }

        public static string FormatHex(byte[] data)
        {
            if (data == null || data.Length == 0) return string.Empty;
            var sb = new StringBuilder(data.Length * 3 - 1);
            for (int i = 0; i < data.Length; i++)
            {
                if (i > 0) sb.Append(' ');
                sb.Append(data[i].ToString("X2"));
            }
            return sb.ToString();
        }

        public static string ComputeSha256(byte[] data)
        {
            using (var sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(data);
                var sb = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++)
                    sb.Append(hash[i].ToString("X2"));
                return sb.ToString();
            }
        }

        public static uint ReadUInt32(byte[] data, int offset)
        {
            return (uint)(data[offset]
                | (data[offset + 1] << 8)
                | (data[offset + 2] << 16)
                | (data[offset + 3] << 24));
        }

        public static ushort ReadUInt16(byte[] data, int offset)
        {
            return (ushort)(data[offset] | (data[offset + 1] << 8));
        }

        public static ulong ReadUInt64(byte[] data, int offset)
        {
            uint lo = ReadUInt32(data, offset);
            uint hi = ReadUInt32(data, offset + 4);
            return ((ulong)hi << 32) | lo;
        }

        public static void WriteUInt32(byte[] data, int offset, uint val)
        {
            data[offset] = (byte)(val & 0xFFu);
            data[offset + 1] = (byte)((val >> 8) & 0xFFu);
            data[offset + 2] = (byte)((val >> 16) & 0xFFu);
            data[offset + 3] = (byte)((val >> 24) & 0xFFu);
        }

        public static PeHeaderInfo ParsePe64(byte[] data)
        {
            if (data == null || data.Length < 0x100)
                throw new InvalidDataException("Input is too small to be a valid PE64 binary.");
            if (data[0] != (byte)'M' || data[1] != (byte)'Z')
                throw new InvalidDataException("Missing MZ header.");

            int peOff = (int)ReadUInt32(data, 0x3C);
            if (peOff < 0 || peOff + 24 > data.Length)
                throw new InvalidDataException("Invalid e_lfanew PE header offset.");
            if (data[peOff] != (byte)'P' || data[peOff + 1] != (byte)'E' || data[peOff + 2] != 0 || data[peOff + 3] != 0)
                throw new InvalidDataException("Missing PE\\0\\0 signature.");

            ushort machine = ReadUInt16(data, peOff + 4);
            if (machine != 0x8664)
                throw new InvalidDataException(string.Format("Expected x64 PE machine 0x8664, got 0x{0:X4}.", machine));

            ushort numSections = ReadUInt16(data, peOff + 6);
            ushort optSize = ReadUInt16(data, peOff + 20);
            int optOff = peOff + 24;
            if (optOff + optSize > data.Length)
                throw new InvalidDataException("PE optional header extends past EOF.");

            ushort magic = ReadUInt16(data, optOff);
            if (magic != 0x020B)
                throw new InvalidDataException(string.Format("Expected PE32+ magic 0x020B, got 0x{0:X4}.", magic));

            uint numDataDirs = ReadUInt32(data, optOff + 108);
            if (numDataDirs <= 4)
                throw new InvalidDataException("PE optional header does not contain Security DataDirectory[4].");

            var info = new PeHeaderInfo();
            info.PeOffset = peOff;
            info.OptionalHeaderOffset = optOff;
            info.ImageBase = ReadUInt64(data, optOff + 24);
            info.ChecksumFieldOffset = optOff + 64;
            info.OriginalChecksum = ReadUInt32(data, info.ChecksumFieldOffset);
            info.SecurityDirVaOffset = optOff + 112 + (4 * 8);
            info.SecurityDirSizeOffset = info.SecurityDirVaOffset + 4;
            info.SecurityDirVa = ReadUInt32(data, info.SecurityDirVaOffset);
            info.SecurityDirSize = ReadUInt32(data, info.SecurityDirSizeOffset);

            if (info.SecurityDirVa == 0u && info.SecurityDirSize == 0u)
            {
                info.BodyLength = data.Length;
            }
            else
            {
                long endCert = (long)info.SecurityDirVa + (long)info.SecurityDirSize;
                if (info.SecurityDirVa == 0u || info.SecurityDirSize == 0u || endCert != data.Length)
                {
                    throw new InvalidDataException(string.Format(
                        "Unexpected PE Security Directory layout: off=0x{0:X}, size=0x{1:X}, fileLen=0x{2:X}.",
                        info.SecurityDirVa, info.SecurityDirSize, data.Length));
                }
                info.BodyLength = (int)info.SecurityDirVa;
            }

            int secTableOff = optOff + optSize;
            if (secTableOff + numSections * 40 > data.Length)
                throw new InvalidDataException("PE section table extends past EOF.");

            for (int i = 0; i < numSections; i++)
            {
                int sOff = secTableOff + i * 40;
                int nameLen = 0;
                while (nameLen < 8 && data[sOff + nameLen] != 0) nameLen++;
                string secName = Encoding.ASCII.GetString(data, sOff, nameLen);
                var sec = new PeSectionInfo();
                sec.Name = secName;
                sec.VirtualSize = ReadUInt32(data, sOff + 8);
                sec.VirtualAddress = ReadUInt32(data, sOff + 12);
                sec.SizeOfRawData = ReadUInt32(data, sOff + 16);
                sec.PointerToRawData = ReadUInt32(data, sOff + 20);
                sec.Characteristics = ReadUInt32(data, sOff + 36);
                info.Sections.Add(sec);
            }

            return info;
        }

        public static PeSectionInfo FindSection(PeHeaderInfo pe, int fileOffset, out ulong va)
        {
            for (int i = 0; i < pe.Sections.Count; i++)
            {
                PeSectionInfo s = pe.Sections[i];
                if (s.SizeOfRawData == 0u) continue;
                uint start = s.PointerToRawData;
                uint end = start + s.SizeOfRawData;
                if (fileOffset >= (int)start && fileOffset < (int)end)
                {
                    va = pe.ImageBase + s.VirtualAddress + (ulong)(fileOffset - (int)start);
                    return s;
                }
            }
            va = 0UL;
            return null;
        }

        public static uint ComputePeChecksumPure(byte[] data, int checksumFieldOffset)
        {
            ulong sum = 0UL;
            int len = data.Length;
            int i = 0;
            while (i + 1 < len)
            {
                if (i == checksumFieldOffset || i == checksumFieldOffset + 2)
                {
                    i += 2;
                    continue;
                }
                ushort word = (ushort)(data[i] | (data[i + 1] << 8));
                sum += word;
                if (sum > 0xFFFFFFFFUL)
                {
                    sum = (sum & 0xFFFFFFFFUL) + (sum >> 32);
                }
                i += 2;
            }
            if (i < len)
            {
                sum += data[i];
            }
            sum = (sum & 0xFFFFUL) + (sum >> 16);
            sum = (sum & 0xFFFFUL) + (sum >> 16);
            return (uint)((sum + (ulong)len) & 0xFFFFFFFFUL);
        }

        public static uint ComputePeChecksumWithCrossCheck(byte[] data, int checksumFieldOffset)
        {
            uint pureSum = ComputePeChecksumPure(data, checksumFieldOffset);
            GCHandle handle = GCHandle.Alloc(data, GCHandleType.Pinned);
            try
            {
                uint hdrSum;
                uint apiSum;
                IntPtr ptr = CheckSumMappedFile(handle.AddrOfPinnedObject(), (uint)data.Length, out hdrSum, out apiSum);
                if (ptr != IntPtr.Zero && apiSum != pureSum)
                {
                    throw new InvalidOperationException(string.Format(
                        "PE CheckSum mismatch between pure implementation (0x{0:X8}) and imagehlp!CheckSumMappedFile (0x{1:X8}).",
                        pureSum, apiSum));
                }
            }
            finally
            {
                handle.Free();
            }
            return pureSum;
        }

        public static int CountPattern(byte[] haystack, int limit, byte[] needle)
        {
            int count = 0;
            int maxStart = limit - needle.Length;
            if (maxStart < 0 || needle.Length == 0) return 0;
            byte first = needle[0];
            for (int i = 0; i <= maxStart; i++)
            {
                if (haystack[i] != first) continue;
                bool match = true;
                for (int j = 1; j < needle.Length; j++)
                {
                    if (haystack[i + j] != needle[j])
                    {
                        match = false;
                        break;
                    }
                }
                if (match) count++;
            }
            return count;
        }

        private static bool BytesEqualAt(byte[] buf, int offset, byte[] expected)
        {
            if (offset < 0 || offset + expected.Length > buf.Length) return false;
            for (int i = 0; i < expected.Length; i++)
            {
                if (buf[offset + i] != expected[i]) return false;
            }
            return true;
        }

        private static List<int> FindAllInRange(byte[] buf, int start, int end, byte[] needle)
        {
            var hits = new List<int>();
            int maxStart = end - needle.Length;
            if (maxStart < start || needle.Length == 0) return hits;
            byte first = needle[0];
            for (int i = start; i <= maxStart; i++)
            {
                if (buf[i] != first) continue;
                bool ok = true;
                for (int j = 1; j < needle.Length; j++)
                {
                    if (buf[i + j] != needle[j]) { ok = false; break; }
                }
                if (ok) hits.Add(i);
            }
            return hits;
        }

        private static bool IsTextCmpImm32(byte[] buf, int off, int secStart)
        {
            if (off >= secStart + 3 && buf[off - 3] == 0x48 && buf[off - 2] == 0x8D && ((buf[off - 1] & 0xC7) == 0x05))
                return false;

            if (off >= secStart + 6 && buf[off - 6] == 0x81)
            {
                byte modrm = buf[off - 5];
                if ((modrm & 0xF8) == 0xB8 && (modrm & 0x07) != 4)
                    return true;
            }
            if (off >= secStart + 7 && buf[off - 7] == 0x81 && buf[off - 6] == 0xBC)
                return true;

            if (off >= secStart + 3 && buf[off - 3] == 0x81)
            {
                byte modrm = buf[off - 2];
                if ((modrm & 0xF8) == 0x78 && (modrm & 0x07) != 4)
                    return true;
            }
            if (off >= secStart + 4 && buf[off - 4] == 0x81 && buf[off - 3] == 0x7C)
                return true;

            if (off >= secStart + 2 && buf[off - 2] == 0x81)
            {
                byte modrm = buf[off - 1];
                if ((modrm & 0xF8) == 0xF8)
                    return true;
                if ((modrm & 0xF8) == 0x38 && (modrm & 0x07) != 4 && (modrm & 0x07) != 5)
                    return true;
            }

            if (off >= secStart + 1 && buf[off - 1] == 0x3D)
            {
                if (off >= secStart + 2 && (buf[off - 2] == 0x8D || buf[off - 2] == 0x0F))
                    return false;
                return true;
            }

            return false;
        }

        private static bool IsKnownAmdPciId(uint v)
        {
            switch (v)
            {
                case 0x1114u:
                case 0x13C0u:
                case 0x1506u:
                case 0x15BFu:
                case 0x15E7u:
                case 0x1638u:
                case 0x164Cu:
                case 0x164Du:
                case 0x164Eu:
                case 0x1681u:
                    return true;
                default:
                    return false;
            }
        }

        private static bool IsMembershipTableEntry(byte[] buf, int off, int secStart, int secEnd)
        {
            if ((off & 3) != 0) return false;
            int neighbors = 0;
            int[] deltas = new int[] { -16, -12, -8, -4, 4, 8, 12, 16 };
            for (int i = 0; i < deltas.Length; i++)
            {
                int p = off + deltas[i];
                if (p >= secStart && p + 4 <= secEnd)
                {
                    if (IsKnownAmdPciId(ReadUInt32(buf, p)))
                        neighbors++;
                }
            }
            return neighbors >= 2;
        }

        private static bool IsVanGoghTtlRow(byte[] buf, int off, int secStart, int secEnd)
        {
            if (off - 16 < secStart || off + 16 > secEnd) return false;
            if (ReadUInt64(buf, off - 16) != 0x90UL) return false;
            if (ReadUInt64(buf, off - 8) != 1UL) return false;
            if (ReadUInt32(buf, off + 4) != 0u) return false;
            if (ReadUInt32(buf, off + 8) != 0xDEADCAFEu) return false;
            if (ReadUInt32(buf, off + 12) != 0u) return false;
            return true;
        }

        private static bool IsVanGoghAsicCapsRow(byte[] buf, int off, int secStart, int secEnd)
        {
            if (off - 4 < secStart || off + 20 > secEnd) return false;
            if (ReadUInt32(buf, off - 4) != 0x90u) return false;
            if (ReadUInt32(buf, off + 4) != 0u) return false;
            if (ReadUInt32(buf, off + 8) != 1u) return false;
            if (ReadUInt32(buf, off + 12) != 0xFFFFFFFFu) return false;
            if (ReadUInt32(buf, off + 16) != 0u) return false;
            return true;
        }

        private static bool IsPageKmddCrashRecoveryEntry(byte[] buf, int off, int secStart, int secEnd)
        {
            if (off - 8 < secStart || off + 8 > secEnd) return false;
            if (ReadUInt32(buf, off - 8) != 0xFFFFFFFEu) return false;
            if (ReadUInt32(buf, off - 4) != 0x90u) return false;
            if (ReadUInt32(buf, off + 4) != 0xFFFFFFFEu) return false;
            return true;
        }

        public static PatchResult ApplyRecipe(
            byte[] source,
            string sku,
            bool vsrUnlockEnabled,
            string expectedSourceSha256,
            int expectedSourceSize,
            uint expectedSourceChecksum,
            int expected163fBefore,
            PatchEntry[] recipePatches,
            SkippedEntry[] recipeSkipped)
        {
            string srcSha = ComputeSha256(source);
            if (expectedSourceSize > 0 && source.Length != expectedSourceSize)
                throw new InvalidDataException(string.Format("Source size mismatch: expected {0}, got {1}.", expectedSourceSize, source.Length));
            if (!string.IsNullOrEmpty(expectedSourceSha256) && !string.Equals(srcSha, expectedSourceSha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException(string.Format("Source SHA256 mismatch: expected {0}, got {1}.", expectedSourceSha256, srcSha));

            PeHeaderInfo pe = ParsePe64(source);
            if (expectedSourceChecksum != 0u && pe.OriginalChecksum != expectedSourceChecksum)
                throw new InvalidDataException(string.Format("Source PE CheckSum mismatch: expected 0x{0:X8}, got 0x{1:X8}.", expectedSourceChecksum, pe.OriginalChecksum));

            byte[] pat163f = new byte[] { 0x3F, 0x16, 0x00, 0x00 };
            byte[] pat1435 = new byte[] { 0x35, 0x14, 0x00, 0x00 };
            int body163fBefore = CountPattern(source, pe.BodyLength, pat163f);
            int body1435Before = CountPattern(source, pe.BodyLength, pat1435);
            if (expected163fBefore > 0 && body163fBefore != expected163fBefore)
                throw new InvalidDataException(string.Format("Unexpected PE-body 0x163F count: expected {0}, got {1}.", expected163fBefore, body163fBefore));

            var occupied = new List<int[]>();
            var validatedPatches = new List<PatchEntry>();
            for (int i = 0; i < recipePatches.Length; i++)
            {
                PatchEntry p = recipePatches[i];
                if (p.Before.Length != p.After.Length)
                    throw new InvalidDataException("Patch #" + p.Id + " changes byte length.");
                ulong va;
                PeSectionInfo sec = FindSection(pe, p.Offset, out va);
                if (sec == null || !string.Equals(sec.Name, p.Section, StringComparison.Ordinal))
                    throw new InvalidDataException(string.Format("Patch #{0} section mismatch at 0x{1:X8}: expected {2}, got {3}.",
                        p.Id, p.Offset, p.Section, sec == null ? "<none>" : sec.Name));
                if (!BytesEqualAt(source, p.Offset, p.Before))
                    throw new InvalidDataException(string.Format("Patch #{0} ({1}) pre-condition byte mismatch at 0x{2:X8}.",
                        p.Id, p.Name, p.Offset));
                if (p.GuardBytes != null && p.GuardBytes.Length > 0)
                {
                    if (!BytesEqualAt(source, p.GuardOffset, p.GuardBytes))
                        throw new InvalidDataException(string.Format("Patch #{0} ({1}) context guard mismatch at 0x{2:X8}.",
                            p.Id, p.Name, p.GuardOffset));
                    int rel = p.Offset - p.GuardOffset;
                    if (rel < 0 || rel + p.Before.Length > p.GuardBytes.Length)
                        throw new InvalidDataException("Patch #" + p.Id + " context guard does not enclose patch offset.");
                    if (CountPattern(source, pe.BodyLength, p.GuardBytes) != 1)
                        throw new InvalidDataException("Patch #" + p.Id + " context guard is not unique in PE body.");
                }
                int end = p.Offset + p.Before.Length;
                for (int o = 0; o < occupied.Count; o++)
                {
                    if (p.Offset < occupied[o][1] && occupied[o][0] < end)
                        throw new InvalidDataException("Patch #" + p.Id + " overlaps another patch.");
                }
                occupied.Add(new int[] { p.Offset, end });
                p.Va = va;
                validatedPatches.Add(p);
            }

            var validatedSkipped = new List<SkippedEntry>();
            for (int i = 0; i < recipeSkipped.Length; i++)
            {
                SkippedEntry s = recipeSkipped[i];
                ulong va;
                PeSectionInfo sec = FindSection(pe, s.Offset, out va);
                if (sec == null || !string.Equals(sec.Name, s.Section, StringComparison.Ordinal))
                    throw new InvalidDataException(string.Format("Skipped site 0x{0:X8} section mismatch: expected {1}, got {2}.",
                        s.Offset, s.Section, sec == null ? "<none>" : sec.Name));
                if (!BytesEqualAt(source, s.Offset, pat163f))
                    throw new InvalidDataException(string.Format("Skipped site 0x{0:X8} does not contain 0x0000163F.", s.Offset));
                s.Va = va;
                validatedSkipped.Add(s);
            }

            return FinalizePatchedBinary(source, srcSha, pe, "Recipe", sku, vsrUnlockEnabled, validatedPatches, validatedSkipped, body163fBefore, body1435Before);
        }

        public static PatchResult ApplyPatternAuto(byte[] source, string sku, bool vsrUnlockEnabled)
        {
            string srcSha = ComputeSha256(source);
            PeHeaderInfo pe = ParsePe64(source);
            bool isOled = string.Equals(sku, "Oled", StringComparison.OrdinalIgnoreCase);

            byte[] pat163f = new byte[] { 0x3F, 0x16, 0x00, 0x00 };
            byte[] pat1435 = new byte[] { 0x35, 0x14, 0x00, 0x00 };
            int body163fBefore = CountPattern(source, pe.BodyLength, pat163f);
            int body1435Before = CountPattern(source, pe.BodyLength, pat1435);

            var patches = new List<PatchEntry>();
            var skipped = new List<SkippedEntry>();
            int nextId = 1;

            // 1. Scan all 0x163F occurrences across PE body first to validate branch support (required for BOTH Oled and Lcd!)
            var text163f = new List<PatchEntry>();
            var ttlRows = new List<PatchEntry>();
            var membershipRows = new List<PatchEntry>();
            var asicCapsRows = new List<PatchEntry>();
            var pageKmddRows = new List<PatchEntry>();

            List<int> all163f = FindAllInRange(source, 0, pe.BodyLength, pat163f);
            for (int i = 0; i < all163f.Count; i++)
            {
                int off = all163f[i];
                ulong va;
                PeSectionInfo sec = FindSection(pe, off, out va);
                if (sec == null)
                {
                    skipped.Add(new SkippedEntry { Offset = off, Va = 0UL, Section = "<header>", Reason = "Outside mapped PE sections" });
                    continue;
                }
                int secStart = (int)sec.PointerToRawData;
                int secEnd = Math.Min(pe.BodyLength, secStart + (int)sec.SizeOfRawData);

                if (string.Equals(sec.Name, "PAGED3PR", StringComparison.Ordinal))
                {
                    skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "PAGED3PR table (DEV_1435 already natively present)" });
                    continue;
                }
                if (string.Equals(sec.Name, "PAGEDCIR", StringComparison.Ordinal))
                {
                    skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "PAGEDCIR DC register offset array" });
                    continue;
                }
                if (off >= secStart + 4 && off + 8 <= secEnd && ReadUInt32(source, off - 4) == 0u && ReadUInt32(source, off + 4) == 0x1620u)
                {
                    skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "DC register offset array (0/163F/1620)" });
                    continue;
                }
                if (string.Equals(sec.Name, ".rdata", StringComparison.Ordinal)
                    && off >= secStart + 3
                    && source[off - 3] == 0x00 && source[off - 2] == 0x00 && source[off - 1] == 0x80 && source[off] == 0x3F)
                {
                    skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "IEEE-754 float 1.0f (00 00 80 3F) false positive" });
                    continue;
                }

                if (string.Equals(sec.Name, ".text", StringComparison.Ordinal) && sec.IsExecutable)
                {
                    if (IsTextCmpImm32(source, off, secStart))
                    {
                        text163f.Add(new PatchEntry
                        {
                            Name = string.Format(".text CMP 0x163F -> 0x1435 @ 0x{0:X8}", off),
                            Section = sec.Name,
                            Offset = off,
                            Va = va,
                            Before = (byte[])pat163f.Clone(),
                            After = (byte[])pat1435.Clone(),
                            Purpose = "Auto-discovered x64 CMP imm32 Van Gogh device-ID predicate in .text."
                        });
                    }
                    else
                    {
                        skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "Non-CMP immediate/displacement in .text" });
                    }
                }
                else if (string.Equals(sec.Name, ".rdata", StringComparison.Ordinal))
                {
                    if (IsVanGoghTtlRow(source, off, secStart, secEnd))
                    {
                        byte rev = (off + 16 < secEnd) ? source[off + 16] : (byte)0;
                        ttlRows.Add(new PatchEntry
                        {
                            Name = string.Format("TTL backend row REV_{0:X2}", rev),
                            Section = sec.Name,
                            Offset = off,
                            Va = va,
                            Before = (byte[])pat163f.Clone(),
                            After = (byte[])pat1435.Clone(),
                            Purpose = "Bind native Van Gogh TTL backend row (0xDEADCAFE sentinel) to DEV_1435."
                        });
                    }
                    else
                    {
                        skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "Unmatched .rdata constant (not a Van Gogh TTL row)" });
                    }
                }
                else if (string.Equals(sec.Name, ".data", StringComparison.Ordinal))
                {
                    if (IsVanGoghAsicCapsRow(source, off, secStart, secEnd))
                    {
                        asicCapsRows.Add(new PatchEntry
                        {
                            Name = "Family-0x90 Van Gogh ASIC-caps row",
                            Section = sec.Name,
                            Offset = off,
                            Va = va,
                            Before = (byte[])pat163f.Clone(),
                            After = (byte[])pat1435.Clone(),
                            Purpose = "Assign native family-0x90 Van Gogh ASIC identity to DEV_1435."
                        });
                    }
                    else if (IsMembershipTableEntry(source, off, secStart, secEnd))
                    {
                        membershipRows.Add(new PatchEntry
                        {
                            Name = "Supported PCI-device membership table",
                            Section = sec.Name,
                            Offset = off,
                            Va = va,
                            Before = (byte[])pat163f.Clone(),
                            After = (byte[])pat1435.Clone(),
                            Purpose = "Accept DEV_1435 in outer AddDevice supported PCI-device membership array."
                        });
                    }
                    else
                    {
                        skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "Unmatched .data constant" });
                    }
                }
                else if (string.Equals(sec.Name, "PAGEKMDD", StringComparison.Ordinal))
                {
                    if (IsPageKmddCrashRecoveryEntry(source, off, secStart, secEnd))
                    {
                        pageKmddRows.Add(new PatchEntry
                        {
                            Name = "PAGEKMDD ActiveCrashRecoverySupport table",
                            Section = sec.Name,
                            Offset = off,
                            Va = va,
                            Before = (byte[])pat163f.Clone(),
                            After = (byte[])pat1435.Clone(),
                            Purpose = "Include DEV_1435 in KMD_ActiveCrashRecoverySupport device table."
                        });
                    }
                    else
                    {
                        skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "Unmatched PAGEKMDD constant" });
                    }
                }
                else
                {
                    skipped.Add(new SkippedEntry { Offset = off, Va = va, Section = sec.Name, Reason = "Non-target section (" + sec.Name + ")" });
                }
            }

            // Fail fast on RDNA 3/4 (26.20+) or non-Van-Gogh KMD branches (for BOTH Oled and Lcd!)
            if (ttlRows.Count == 0 || asicCapsRows.Count == 0 || membershipRows.Count == 0)
            {
                throw new InvalidOperationException(string.Format(
                    "UNSUPPORTED BRANCH: Van Gogh (family 0x90 / 0x163F) backend rows missing (ttlRows={0}, asicCapsRows={1}, membershipRows={2}). "
                    + "RDNA 3/4 (Display / 26.20+) KMDs removed Van Gogh IP/TTL support; select the RDNA 1/2 (Display2 / 25.10.45.xx) amdkmdag.sys instead.",
                    ttlRows.Count, asicCapsRows.Count, membershipRows.Count));
            }
            if (text163f.Count < 2)
            {
                throw new InvalidOperationException(string.Format(
                    "UNSUPPORTED BRANCH: Expected at least 2 .text 0x163F CMP predicates, found {0}.", text163f.Count));
            }

            PeSectionInfo textSec = null;
            for (int i = 0; i < pe.Sections.Count; i++)
            {
                if (string.Equals(pe.Sections[i].Name, ".text", StringComparison.Ordinal))
                {
                    textSec = pe.Sections[i];
                    break;
                }
            }
            if (textSec == null)
                throw new InvalidOperationException("UNSUPPORTED BRANCH: PE binary has no .text section.");
            int textStart = (int)textSec.PointerToRawData;
            int textEnd = Math.Min(pe.BodyLength, textStart + (int)textSec.SizeOfRawData);

            // 2. AMDGCF internal verifier bypass (Oled & Lcd)
            byte[] amdgcfPrefix = ParseHex("48 89 5C 24 18 48 89 74 24 20 55 57 41 54 41 56 41 57 48 8B EC 48 83 EC 70 48 8B 05");
            byte[] amdgcfBody = ParseHex("48 33 C4 48 89 45 F0 33 C0 C7 45 E0 01 00 00 00");
            List<int> amdgcfCandidates = FindAllInRange(source, textStart, textEnd, amdgcfPrefix);
            var amdgcfHits = new List<int>();
            for (int i = 0; i < amdgcfCandidates.Count; i++)
            {
                int off = amdgcfCandidates[i];
                if (off + amdgcfPrefix.Length + 4 + amdgcfBody.Length <= textEnd
                    && BytesEqualAt(source, off + amdgcfPrefix.Length + 4, amdgcfBody))
                {
                    amdgcfHits.Add(off);
                }
            }
            if (amdgcfHits.Count != 1)
            {
                throw new InvalidOperationException(string.Format(
                    "UNSUPPORTED BRANCH: Expected exactly 1 AMDGCF internal verifier match in .text, found {0}.",
                    amdgcfHits.Count));
            }
            ulong amdgcfVa;
            FindSection(pe, amdgcfHits[0], out amdgcfVa);
            patches.Add(new PatchEntry
            {
                Id = nextId++,
                Name = "AMDGCF internal verifier bypass",
                Section = ".text",
                Offset = amdgcfHits[0],
                Va = amdgcfVa,
                Before = ParseHex("48 89 5C 24 18"),
                After = ParseHex("31 C0 C3 90 90"),
                Purpose = "Return STATUS_SUCCESS from AMD's internal AMDGCF integrity verifier when KMD is modified/test-signed."
            });

            // 3. Van Gogh VCE SWIP-12 skip (Oled & Lcd)
            byte[] vceSig = ParseHex("48 8B 47 30 F7 40 58 00 01 00 00 74 0D BA 0C 00 00 00");
            List<int> vceHits = FindAllInRange(source, textStart, textEnd, vceSig);
            if (vceHits.Count != 1)
            {
                throw new InvalidOperationException(string.Format(
                    "UNSUPPORTED BRANCH: Expected exactly 1 VCE SWIP-12 match in .text, found {0}.",
                    vceHits.Count));
            }
            int vcePatchOff = vceHits[0] + 11;
            ulong vceVa;
            FindSection(pe, vcePatchOff, out vceVa);
            patches.Add(new PatchEntry
            {
                Id = nextId++,
                Name = "Van Gogh VCE SWIP-12 skip",
                Section = ".text",
                Offset = vcePatchOff,
                Va = vceVa,
                Before = ParseHex("74 0D"),
                After = ParseHex("EB 0D"),
                Purpose = "Defensively skip removed legacy VCE SWIP-12 registration; VCN3 SWIP-13 remains intact."
            });

            // 4. For OLED only: substitute all validated 0x163F -> 0x1435 sites; for LCD, preserve all native 0x163F sites
            List<PatchEntry>[] groups = new List<PatchEntry>[] { text163f, ttlRows, membershipRows, asicCapsRows, pageKmddRows };
            if (isOled)
            {
                for (int g = 0; g < groups.Length; g++)
                {
                    for (int i = 0; i < groups[g].Count; i++)
                    {
                        groups[g][i].Id = nextId++;
                        patches.Add(groups[g][i]);
                    }
                }
            }
            else
            {
                for (int g = 0; g < groups.Length; g++)
                {
                    for (int i = 0; i < groups[g].Count; i++)
                    {
                        PatchEntry p = groups[g][i];
                        skipped.Add(new SkippedEntry
                        {
                            Offset = p.Offset,
                            Va = p.Va,
                            Section = p.Section,
                            Reason = "Preserved native DEV_163F for Steam Deck LCD (" + p.Name + ")"
                        });
                    }
                }
            }

            // 5. Patch #14: AMD Video Super Resolution (VideoUpscale) Van Gogh APU unlock (Oled & Lcd, optional)
            if (vsrUnlockEnabled)
            {
                byte[] vsrSig = ParseHex("41 8D 86 00 E7 FF FF 83 F8 01 0F 87");
                List<int> vsrHits = FindAllInRange(source, textStart, textEnd, vsrSig);
                if (vsrHits.Count != 1)
                {
                    throw new InvalidOperationException(string.Format(
                        "VSR unlock pattern mismatch: expected exactly 1 VideoUpscale APU allowlist match in .text, found {0}. Omit -EnableExperimentalVsrKmd if targeting a build without this gate.",
                        vsrHits.Count));
                }
                int vsrPatchOff = vsrHits[0] + 10;
                if (vsrPatchOff + 6 > textEnd)
                    throw new InvalidOperationException("VSR unlock match extends past .text section.");
                byte[] vsrBefore = new byte[6];
                Buffer.BlockCopy(source, vsrPatchOff, vsrBefore, 0, 6);
                ulong vsrVa;
                FindSection(pe, vsrPatchOff, out vsrVa);
                patches.Add(new PatchEntry
                {
                    Id = nextId++,
                    Name = "AMD Video Super Resolution (VideoUpscale) Van Gogh APU unlock",
                    Section = ".text",
                    Offset = vsrPatchOff,
                    Va = vsrVa,
                    Before = vsrBefore,
                    After = ParseHex("90 90 90 90 90 90"),
                    Purpose = "Experimental opt-in: NOP the APU allowlist reject jump (ja rel32) in KMD_VideoUpscaleSupport factory so Van Gogh RDNA 2 instantiates KMD VIDEOUPSCALE object 0xBEBE00E9 (amdxx64.dll UMD still independently masks ADL2_MMD_Features_Caps bit 0 off on Van Gogh)."
                });
            }

            return FinalizePatchedBinary(source, srcSha, pe, "Pattern", sku, vsrUnlockEnabled, patches, skipped, body163fBefore, body1435Before);
        }

        private static PatchResult FinalizePatchedBinary(
            byte[] source,
            string srcSha,
            PeHeaderInfo pe,
            string modeUsed,
            string sku,
            bool vsrUnlockEnabled,
            List<PatchEntry> patches,
            List<SkippedEntry> skipped,
            int body163fBefore,
            int body1435Before)
        {
            byte[] output = new byte[pe.BodyLength];
            Buffer.BlockCopy(source, 0, output, 0, pe.BodyLength);

            var allowedChanged = new HashSet<int>();
            int codeDataBytesChanged = 0;
            for (int i = 0; i < patches.Count; i++)
            {
                PatchEntry p = patches[i];
                for (int b = 0; b < p.After.Length; b++)
                {
                    output[p.Offset + b] = p.After[b];
                    if (source[p.Offset + b] != p.After[b])
                    {
                        allowedChanged.Add(p.Offset + b);
                        codeDataBytesChanged++;
                    }
                }
            }

            byte[] pat163f = new byte[] { 0x3F, 0x16, 0x00, 0x00 };
            byte[] pat1435 = new byte[] { 0x35, 0x14, 0x00, 0x00 };
            for (int i = 0; i < skipped.Count; i++)
            {
                if (!BytesEqualAt(output, skipped[i].Offset, pat163f))
                {
                    throw new InvalidOperationException(string.Format(
                        "Post-patch invariant violated: skipped site 0x{0:X8} was modified.", skipped[i].Offset));
                }
            }

            WriteUInt32(output, pe.SecurityDirVaOffset, 0u);
            WriteUInt32(output, pe.SecurityDirSizeOffset, 0u);
            WriteUInt32(output, pe.ChecksumFieldOffset, 0u);

            uint newChecksum = ComputePeChecksumWithCrossCheck(output, pe.ChecksumFieldOffset);
            WriteUInt32(output, pe.ChecksumFieldOffset, newChecksum);

            uint verifyChecksum = ComputePeChecksumWithCrossCheck(output, pe.ChecksumFieldOffset);
            if (verifyChecksum != newChecksum)
                throw new InvalidOperationException("Post-patch PE CheckSum verification failed.");
            if (ReadUInt32(output, pe.SecurityDirVaOffset) != 0u || ReadUInt32(output, pe.SecurityDirSizeOffset) != 0u)
                throw new InvalidOperationException("Post-patch PE Security Directory is not cleanly zeroed.");

            int[] hdrOffsets = new int[] { pe.ChecksumFieldOffset, pe.SecurityDirVaOffset, pe.SecurityDirSizeOffset };
            int peHeaderBytesChanged = 0;
            for (int h = 0; h < hdrOffsets.Length; h++)
            {
                for (int b = 0; b < 4; b++)
                {
                    int off = hdrOffsets[h] + b;
                    if (source[off] != output[off])
                    {
                        if (allowedChanged.Add(off)) peHeaderBytesChanged++;
                    }
                }
            }

            int totalChanged = 0;
            for (int i = 0; i < pe.BodyLength; i++)
            {
                if (source[i] != output[i])
                {
                    totalChanged++;
                    if (!allowedChanged.Contains(i))
                    {
                        throw new InvalidOperationException(string.Format(
                            "Byte-diff invariant failed: unexpected mutation at offset 0x{0:X8}.", i));
                    }
                }
            }
            if (totalChanged != allowedChanged.Count)
            {
                throw new InvalidOperationException(string.Format(
                    "Byte-diff invariant failed: expected {0} mutated bytes, observed {1}.",
                    allowedChanged.Count, totalChanged));
            }

            var res = new PatchResult();
            res.ModeUsed = modeUsed;
            res.Sku = sku;
            res.VsrUnlockEnabled = vsrUnlockEnabled;
            res.SourceSize = source.Length;
            res.SourceSha256 = srcSha;
            res.SourceChecksum = pe.OriginalChecksum;
            res.StrippedCertOffset = pe.SecurityDirVa;
            res.StrippedCertSize = pe.SecurityDirSize;
            res.OutputSize = output.Length;
            res.OutputSha256 = ComputeSha256(output);
            res.OutputChecksum = newChecksum;
            res.ChecksumValid = true;
            res.SecurityDirectoryZeroed = true;
            res.CodeAndDataBytesChanged = codeDataBytesChanged;
            res.PeHeaderBytesChanged = peHeaderBytesChanged;
            res.TotalBodyBytesChanged = totalChanged;
            res.Body163fBefore = body163fBefore;
            res.Body163fAfter = CountPattern(output, output.Length, pat163f);
            res.Body1435Before = body1435Before;
            res.Body1435After = CountPattern(output, output.Length, pat1435);
            res.Patches = patches;
            res.SkippedSites = skipped;
            res.OutputBytes = output;
            return res;
        }
    }
}
'@

if (-not ('DeckAmdAdrenalinV2.KmdPatcher' -as [type])) {
    Add-Type -TypeDefinition $csharpSource -Language CSharp
}

function ConvertFrom-HexOffset([string]$HexString) {
    $clean = $HexString.Trim()
    if ($clean -match '^0[xX]([0-9A-Fa-f]+)$') {
        return [Convert]::ToInt32($Matches[1], 16)
    }
    return [int]$clean
}

function ConvertFrom-HexUInt32([string]$HexString) {
    if ([string]::IsNullOrWhiteSpace($HexString)) { return [uint32]0 }
    $clean = $HexString.Trim()
    if ($clean -match '^0[xX]([0-9A-Fa-f]+)$') {
        return [Convert]::ToUInt32($Matches[1], 16)
    }
    return [uint32]$clean
}

function Write-AtomicFile([string]$Path, [byte[]]$Bytes) {
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    $tmp = Join-Path $parent ('.' + [IO.Path]::GetFileName($Path) + '.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllBytes($tmp, $Bytes)
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Force
        }
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

$resolvedSource = [IO.Path]::GetFullPath($SourcePath)
$resolvedOutput = [IO.Path]::GetFullPath($OutputPath)
if ([string]::Equals($resolvedSource, $resolvedOutput, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'SourcePath and OutputPath must differ.'
}
if (-not (Test-Path -LiteralPath $resolvedSource -PathType Leaf)) {
    throw "Source KMD file not found: $resolvedSource"
}
if (-not $ReceiptPath) {
    $ReceiptPath = Join-Path (Split-Path -Parent $resolvedOutput) 'patch-receipt.json'
}
$resolvedReceipt = [IO.Path]::GetFullPath($ReceiptPath)

$vsrEnabled = $EnableExperimentalVsrKmd.IsPresent
$sourceBytes = [IO.File]::ReadAllBytes($resolvedSource)
$sourceSha = [DeckAmdAdrenalinV2.KmdPatcher]::ComputeSha256($sourceBytes)

$recipe = $null
$useRecipe = $false
if ($Mode -eq 'Recipe') {
    if (-not $RecipePath) {
        throw 'Recipe mode requires -RecipePath.'
    }
    if (-not (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
        throw "Recipe file not found: $RecipePath"
    }
    $recipe = [IO.File]::ReadAllText($RecipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $useRecipe = $true
} elseif ($Mode -eq 'Auto' -and $RecipePath) {
    if (-not (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
        throw "Recipe file not found: $RecipePath"
    }
    $candidateRecipe = [IO.File]::ReadAllText($RecipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($candidateRecipe.kmd -and [string]::Equals([string]$candidateRecipe.kmd.source_sha256, $sourceSha, [StringComparison]::OrdinalIgnoreCase)) {
        $recipe = $candidateRecipe
        $useRecipe = $true
    }
}

$result = $null
if ($useRecipe) {
    $patchList = [Collections.Generic.List[DeckAmdAdrenalinV2.PatchEntry]]::new()
    foreach ($p in $recipe.patches) {
        $appliesToSku = $true
        if ($p.PSObject.Properties.Name -contains 'skus' -and $null -ne $p.skus) {
            $appliesToSku = (@($p.skus) -contains $Sku)
        } elseif ($Sku -eq 'Lcd') {
            # Legacy recipe without explicit skus tags: only apply AMDGCF (#1) and VCE (#2) for LCD
            $appliesToSku = ([int]$p.id -le 2)
        }
        if (-not $appliesToSku) { continue }

        if ($p.PSObject.Properties.Name -contains 'optional_group' -and [string]$p.optional_group -eq 'vsr' -and -not $vsrEnabled) {
            continue
        }

        $entry = New-Object DeckAmdAdrenalinV2.PatchEntry
        $entry.Id = [int]$p.id
        $entry.Name = [string]$p.name
        $entry.Section = [string]$p.section
        $entry.Offset = ConvertFrom-HexOffset ([string]$p.offset)
        $entry.Before = [DeckAmdAdrenalinV2.KmdPatcher]::ParseHex([string]$p.before)
        $entry.After = [DeckAmdAdrenalinV2.KmdPatcher]::ParseHex([string]$p.after)
        if ($p.guard_offset -and $p.guard_bytes) {
            $entry.GuardOffset = ConvertFrom-HexOffset ([string]$p.guard_offset)
            $entry.GuardBytes = [DeckAmdAdrenalinV2.KmdPatcher]::ParseHex([string]$p.guard_bytes)
        }
        $entry.Purpose = [string]$p.purpose
        $patchList.Add($entry)
    }

    $skipList = [Collections.Generic.List[DeckAmdAdrenalinV2.SkippedEntry]]::new()
    foreach ($s in $recipe.skipped_0x163f_sites) {
        $se = New-Object DeckAmdAdrenalinV2.SkippedEntry
        $se.Offset = ConvertFrom-HexOffset ([string]$s.offset)
        $se.Section = [string]$s.section
        $se.Reason = [string]$s.reason
        $skipList.Add($se)
    }

    $result = [DeckAmdAdrenalinV2.KmdPatcher]::ApplyRecipe(
        $sourceBytes,
        $Sku,
        $vsrEnabled,
        [string]$recipe.kmd.source_sha256,
        [int]$recipe.kmd.source_size,
        (ConvertFrom-HexUInt32 ([string]$recipe.kmd.source_pe_checksum)),
        [int]$recipe.kmd.body_0x163f_before,
        $patchList.ToArray(),
        $skipList.ToArray()
    )

    $variantKey = ('{0}_{1}' -f $Sku.ToLowerInvariant(), $(if ($vsrEnabled) { 'vsr_exp' } else { 'default' }))
    $legacyVariantKey = ('{0}_{1}' -f $Sku.ToLowerInvariant(), $(if ($vsrEnabled) { 'vsr' } else { 'no_vsr' }))
    $expectedSha = $null
    if ($recipe.kmd.PSObject.Properties.Name -contains 'variants' -and $null -ne $recipe.kmd.variants) {
        if ($recipe.kmd.variants.PSObject.Properties.Name -contains $variantKey) {
            $expectedSha = [string]$recipe.kmd.variants.$variantKey.sha256
        } elseif ($recipe.kmd.variants.PSObject.Properties.Name -contains $legacyVariantKey) {
            $expectedSha = [string]$recipe.kmd.variants.$legacyVariantKey.sha256
        }
    } elseif ($Sku -eq 'Oled' -and -not $vsrEnabled -and $recipe.kmd.PSObject.Properties.Name -contains 'expected_unsigned_sha256') {
        $expectedSha = [string]$recipe.kmd.expected_unsigned_sha256
    }
    if ($expectedSha -and -not [string]::Equals($result.OutputSha256, $expectedSha, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Recipe output SHA256 mismatch for variant '$variantKey': expected $expectedSha, got $($result.OutputSha256)."
    }
} else {
    $result = [DeckAmdAdrenalinV2.KmdPatcher]::ApplyPatternAuto($sourceBytes, $Sku, $vsrEnabled)
}

$fileVersion = $null
try {
    $verInfo = (Get-Item -LiteralPath $resolvedSource).VersionInfo
    if ($verInfo -and $verInfo.FileVersion) {
        $fileVersion = [string]$verInfo.FileVersion.Trim()
    }
} catch {
    $fileVersion = $null
}

$patchRecords = @()
foreach ($p in $result.Patches) {
    $patchRecords += [ordered]@{
        id      = $p.Id
        name    = $p.Name
        section = $p.Section
        offset  = ('0x{0:X8}' -f $p.Offset)
        va      = ('0x{0:X}' -f $p.Va)
        length  = $p.Before.Length
        before  = [DeckAmdAdrenalinV2.KmdPatcher]::FormatHex($p.Before)
        after   = [DeckAmdAdrenalinV2.KmdPatcher]::FormatHex($p.After)
        purpose = $p.Purpose
    }
}

$skippedRecords = @()
foreach ($s in $result.SkippedSites) {
    $skippedRecords += [ordered]@{
        offset          = ('0x{0:X8}' -f $s.Offset)
        va              = ('0x{0:X}' -f $s.Va)
        section         = $s.Section
        reason          = $s.Reason
        preserved_bytes = '3F 16 00 00'
    }
}

$targetHwId = if ($Sku -eq 'Lcd') {
    'PCI\VEN_1002&DEV_163F&SUBSYS_01231002&REV_AE'
} else {
    'PCI\VEN_1002&DEV_1435&SUBSYS_01231002&REV_AE'
}

$receipt = [ordered]@{
    schema             = 'deck-amd-adrenalin-kmd-patch-receipt/v1'
    mode_used          = $result.ModeUsed
    sku                = $result.Sku
    vsr_unlock_enabled = [bool]$result.VsrUnlockEnabled
    recipe_path        = if ($useRecipe) { [IO.Path]::GetFullPath($RecipePath) } else { $null }
    driver_version     = $fileVersion
    target_hardware_id = $targetHwId
    source             = [ordered]@{
        path                         = $resolvedSource
        size                         = $result.SourceSize
        sha256                       = $result.SourceSha256
        pe_checksum                  = ('0x{0:X8}' -f $result.SourceChecksum)
        stripped_authenticode_offset = ('0x{0:X8}' -f $result.StrippedCertOffset)
        stripped_authenticode_size   = [int]$result.StrippedCertSize
    }
    output             = [ordered]@{
        path                      = $resolvedOutput
        size                      = $result.OutputSize
        sha256                    = $result.OutputSha256
        pe_checksum               = ('0x{0:X8}' -f $result.OutputChecksum)
        pe_checksum_valid         = [bool]$result.ChecksumValid
        security_directory_zeroed = [bool]$result.SecurityDirectoryZeroed
        state                     = 'unsigned-clean-pe-ready-for-testsig'
    }
    diff_summary       = [ordered]@{
        patch_site_count             = $result.Patches.Count
        code_and_data_bytes_changed  = $result.CodeAndDataBytesChanged
        pe_header_bytes_changed      = $result.PeHeaderBytesChanged
        total_body_bytes_changed     = $result.TotalBodyBytesChanged
        trailing_cert_bytes_stripped = [int]$result.StrippedCertSize
        body_0x163f_before           = $result.Body163fBefore
        body_0x163f_after            = $result.Body163fAfter
        body_0x1435_before           = $result.Body1435Before
        body_0x1435_after            = $result.Body1435After
    }
    patches            = $patchRecords
    skipped_0x163f_sites_verified_untouched = $skippedRecords
    written            = (-not $DryRun.IsPresent)
}

if (-not $DryRun) {
    Write-AtomicFile -Path $resolvedOutput -Bytes $result.OutputBytes
    $writtenSha = (Get-FileHash -LiteralPath $resolvedOutput -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($writtenSha -ne $result.OutputSha256) {
        throw "Post-write SHA256 verification failed on $resolvedOutput."
    }
    $receiptJson = ($receipt | ConvertTo-Json -Depth 8) + "`n"
    Write-AtomicFile -Path $resolvedReceipt -Bytes ([Text.UTF8Encoding]::new($false).GetBytes($receiptJson))
}

$global:LASTEXITCODE = 0
[PSCustomObject]$receipt
