#Requires -Version 5.1
<#
.SYNOPSIS
    Pure PowerShell 5.1 + inline C# P/Invoke probe for AMD Display Library (atiadlxx.dll).
.DESCRIPTION
    Zero external dependencies (no Python required). Queries live ADL2 adapter info,
    graphics driver versions, platform type, display capabilities (FreeSync, RSR sharpening),
    and Adrenalin feature gates (FSR 4.1 MLSR, Enhanced Sync / TurboSync, AFMF 2.1, RSR,
    ReLive DVR, Anti-Lag, RIS, Chill, Boost, Overdrive Caps, Smart Access Memory).
.PARAMETER OutPath
    Optional file path to write the UTF-8 JSON report.
.PARAMETER AsJson
    Emit JSON string to stdout instead of a PSCustomObject.
.EXAMPLE
    .\src\probes\Probe-Adl2.ps1 -OutPath .\adl2-report.json
#>
[CmdletBinding()]
param(
    [string]$OutPath,
    [switch]$AsJson
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$adlCSharp = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace DeckAmdAdrenalin
{
    public static class Adl2Native
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibrary(string lpFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool FreeLibrary(IntPtr hModule);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate IntPtr AdlMallocDelegate(int size);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnMainControlCreate(AdlMallocDelegate callback, int enumConnectedAdapters, out IntPtr context);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnMainControlDestroy(IntPtr context);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnCtxOutInt(IntPtr context, out int val);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnAdapterInfoGet(IntPtr context, IntPtr buf, int bufSize);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnAdapterActiveGet(IntPtr context, int adapterIndex, out int active);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnCtxPtr(IntPtr context, IntPtr buf);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnCtxIntPtr(IntPtr context, int adapterIndex, IntPtr buf);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnCtxIntIntPtr(IntPtr context, int adapterIndex, int displayIndex, IntPtr buf);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnCtxIntOut2(IntPtr context, int adapterIndex, out int a, out int b);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnCtxIntOut3(IntPtr context, int adapterIndex, out int a, out int b, out int c);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnCtxIntIntOut2(IntPtr context, int adapterIndex, int displayIndex, out int a, out int b);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnDisplayInfoGet(IntPtr context, int adapterIndex, out int numDisplays, out IntPtr displayInfoArray, int forceDetect);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
        private struct AdapterInfo
        {
            public int iSize;
            public int iAdapterIndex;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strUDID;
            public int iBusNumber;
            public int iDeviceNumber;
            public int iFunctionNumber;
            public int iVendorID;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strAdapterName;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strDisplayName;
            public int iPresent;
            public int iExist;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strDriverPath;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strDriverPathExt;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strPNPString;
            public int iOSDisplayIndex;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ADLDisplayID
        {
            public int iDisplayLogicalIndex;
            public int iDisplayPhysicalIndex;
            public int iDisplayLogicalAdapterIndex;
            public int iDisplayPhysicalAdapterIndex;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
        private struct ADLDisplayInfo
        {
            public ADLDisplayID displayID;
            public int iDisplayControllerIndex;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strDisplayName;
            [MarshalAs(UnmanagedType.ByValArray, SizeConst = 256)]
            public byte[] strDisplayManufacturerName;
            public int iDisplayType;
            public int iDisplayOutputType;
            public int iDisplayConnector;
            public int iDisplayInfoMask;
            public int iDisplayInfoValue;
        }

        // Keep callback delegate rooted across native calls
        private static readonly List<IntPtr> s_allocs = new List<IntPtr>();
        private static readonly AdlMallocDelegate s_mallocCb = new AdlMallocDelegate(AdlMallocImpl);

        private static IntPtr AdlMallocImpl(int size)
        {
            int allocSize = size > 0 ? size : 1;
            IntPtr p = Marshal.AllocHGlobal(allocSize);
            lock (s_allocs)
            {
                s_allocs.Add(p);
            }
            return p;
        }

        private static void FreeTrackedAllocs()
        {
            lock (s_allocs)
            {
                for (int i = 0; i < s_allocs.Count; i++)
                {
                    if (s_allocs[i] != IntPtr.Zero)
                    {
                        Marshal.FreeHGlobal(s_allocs[i]);
                    }
                }
                s_allocs.Clear();
            }
        }

        private static string DecodeNullTerminatedAscii(byte[] buf, int offset, int maxLen)
        {
            if (buf == null || offset >= buf.Length) return string.Empty;
            int end = Math.Min(buf.Length, offset + maxLen);
            int len = 0;
            while (offset + len < end && buf[offset + len] != 0) len++;
            return Encoding.ASCII.GetString(buf, offset, len);
        }

        private static string DecodeNullTerminatedAscii(byte[] buf)
        {
            return DecodeNullTerminatedAscii(buf, 0, buf == null ? 0 : buf.Length);
        }

        private static T GetProc<T>(IntPtr hMod, string name) where T : class
        {
            IntPtr p = GetProcAddress(hMod, name);
            if (p == IntPtr.Zero) return null;
            return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
        }

        private static int[] ExtractTrimmedInts(byte[] raw, int nInts)
        {
            var list = new List<int>(nInts);
            for (int i = 0; i < nInts && (i * 4 + 4) <= raw.Length; i++)
            {
                list.Add(BitConverter.ToInt32(raw, i * 4));
            }
            while (list.Count > 4 && list[list.Count - 1] == 0)
            {
                list.RemoveAt(list.Count - 1);
            }
            return list.ToArray();
        }

        private static Dictionary<string, object> CallBuf3(IntPtr hMod, string name, IntPtr ctx, int idx, int bufSize, int nInts)
        {
            var res = new Dictionary<string, object>();
            var fn = GetProc<FnCtxIntPtr>(hMod, name);
            if (fn == null)
            {
                res["error"] = "export not found";
                return res;
            }
            IntPtr mem = Marshal.AllocHGlobal(bufSize);
            try
            {
                byte[] zeros = new byte[bufSize];
                Marshal.Copy(zeros, 0, mem, bufSize);
                int rc = fn(ctx, idx, mem);
                byte[] raw = new byte[bufSize];
                Marshal.Copy(mem, raw, 0, bufSize);
                res["rc"] = rc;
                res["raw_i32"] = ExtractTrimmedInts(raw, nInts);
            }
            catch (Exception ex)
            {
                res["error"] = ex.Message;
            }
            finally
            {
                Marshal.FreeHGlobal(mem);
            }
            return res;
        }

        private static Dictionary<string, object> CallBuf2(IntPtr hMod, string name, IntPtr ctx, int bufSize, int nInts, out byte[] rawOut)
        {
            rawOut = null;
            var res = new Dictionary<string, object>();
            var fn = GetProc<FnCtxPtr>(hMod, name);
            if (fn == null)
            {
                res["error"] = "export not found";
                return res;
            }
            IntPtr mem = Marshal.AllocHGlobal(bufSize);
            try
            {
                byte[] zeros = new byte[bufSize];
                Marshal.Copy(zeros, 0, mem, bufSize);
                int rc = fn(ctx, mem);
                byte[] raw = new byte[bufSize];
                Marshal.Copy(mem, raw, 0, bufSize);
                rawOut = raw;
                res["rc"] = rc;
                res["raw_i32"] = ExtractTrimmedInts(raw, nInts);
            }
            catch (Exception ex)
            {
                res["error"] = ex.Message;
            }
            finally
            {
                Marshal.FreeHGlobal(mem);
            }
            return res;
        }

        private static Dictionary<string, object> CallBuf4(IntPtr hMod, string name, IntPtr ctx, int idx, int dispIdx, int bufSize, int nInts)
        {
            var res = new Dictionary<string, object>();
            var fn = GetProc<FnCtxIntIntPtr>(hMod, name);
            if (fn == null)
            {
                res["error"] = "export not found";
                return res;
            }
            IntPtr mem = Marshal.AllocHGlobal(bufSize);
            try
            {
                byte[] zeros = new byte[bufSize];
                Marshal.Copy(zeros, 0, mem, bufSize);
                int rc = fn(ctx, idx, dispIdx, mem);
                byte[] raw = new byte[bufSize];
                Marshal.Copy(mem, raw, 0, bufSize);
                res["rc"] = rc;
                res["raw_i32"] = ExtractTrimmedInts(raw, nInts);
            }
            catch (Exception ex)
            {
                res["error"] = ex.Message;
            }
            finally
            {
                Marshal.FreeHGlobal(mem);
            }
            return res;
        }

        private static int ReadFirstInt(Dictionary<string, object> features, string key)
        {
            object obj;
            if (!features.TryGetValue(key, out obj) || obj == null) return -1;
            var dict = obj as Dictionary<string, object>;
            if (dict == null) return -1;
            object arrObj;
            if (!dict.TryGetValue("raw_i32", out arrObj)) return -1;
            var arr = arrObj as int[];
            if (arr == null || arr.Length == 0) return -1;
            return arr[0];
        }

        private static int ReadRc(Dictionary<string, object> features, string key)
        {
            object obj;
            if (!features.TryGetValue(key, out obj) || obj == null) return -999;
            var dict = obj as Dictionary<string, object>;
            if (dict == null) return -999;
            object rcObj;
            if (!dict.TryGetValue("rc", out rcObj) || rcObj == null) return -999;
            return Convert.ToInt32(rcObj);
        }

        public static Dictionary<string, object> RunProbe()
        {
            var result = new Dictionary<string, object>();
            var adapters = new List<Dictionary<string, object>>();
            var displays = new List<Dictionary<string, object>>();
            var features = new Dictionary<string, object>();
            result["adapters"] = adapters;
            result["displays"] = displays;
            result["features"] = features;

            string dllPath = Environment.ExpandEnvironmentVariables(@"%SystemRoot%\System32\atiadlxx.dll");
            IntPtr hMod = LoadLibrary(dllPath);
            if (hMod == IntPtr.Zero)
            {
                hMod = LoadLibrary("atiadlxx.dll");
            }
            if (hMod == IntPtr.Zero)
            {
                result["init_rc"] = -1;
                result["error"] = "Failed to load atiadlxx.dll (Win32=" + Marshal.GetLastWin32Error() + ").";
                return result;
            }

            IntPtr ctx = IntPtr.Zero;
            try
            {
                var fnCreate = GetProc<FnMainControlCreate>(hMod, "ADL2_Main_Control_Create");
                var fnDestroy = GetProc<FnMainControlDestroy>(hMod, "ADL2_Main_Control_Destroy");
                if (fnCreate == null || fnDestroy == null)
                {
                    result["init_rc"] = -1;
                    result["error"] = "Required ADL2_Main_Control_* exports not found in atiadlxx.dll.";
                    return result;
                }

                int initRc = fnCreate(s_mallocCb, 1, out ctx);
                result["init_rc"] = initRc;
                if (initRc != 0)
                {
                    return result;
                }

                try
                {
                    int numAdapters = 0;
                    var fnNum = GetProc<FnCtxOutInt>(hMod, "ADL2_Adapter_NumberOfAdapters_Get");
                    if (fnNum != null) fnNum(ctx, out numAdapters);
                    result["num_adapters"] = numAdapters;

                    int primaryIdx = 0;
                    bool foundActive = false;
                    var fnInfo = GetProc<FnAdapterInfoGet>(hMod, "ADL2_Adapter_AdapterInfo_Get");
                    var fnActive = GetProc<FnAdapterActiveGet>(hMod, "ADL2_Adapter_Active_Get");
                    if (fnInfo != null && numAdapters > 0)
                    {
                        int structSize = Marshal.SizeOf(typeof(AdapterInfo));
                        int totalSize = structSize * numAdapters;
                        IntPtr infoBuf = Marshal.AllocHGlobal(totalSize);
                        try
                        {
                            byte[] zeros = new byte[totalSize];
                            Marshal.Copy(zeros, 0, infoBuf, totalSize);
                            fnInfo(ctx, infoBuf, totalSize);
                            for (int i = 0; i < numAdapters; i++)
                            {
                                IntPtr itemPtr = new IntPtr(infoBuf.ToInt64() + (long)i * structSize);
                                AdapterInfo inf = (AdapterInfo)Marshal.PtrToStructure(itemPtr, typeof(AdapterInfo));
                                int active = -1;
                                if (fnActive != null) fnActive(ctx, inf.iAdapterIndex, out active);
                                var rec = new Dictionary<string, object>();
                                rec["index"] = inf.iAdapterIndex;
                                rec["name"] = DecodeNullTerminatedAscii(inf.strAdapterName);
                                rec["display"] = DecodeNullTerminatedAscii(inf.strDisplayName);
                                rec["udid"] = DecodeNullTerminatedAscii(inf.strUDID);
                                rec["pnp"] = DecodeNullTerminatedAscii(inf.strPNPString);
                                rec["bdf"] = string.Format("{0}:{1}.{2}", inf.iBusNumber, inf.iDeviceNumber, inf.iFunctionNumber);
                                rec["vendor_id"] = string.Format("0x{0:x}", inf.iVendorID);
                                rec["present"] = inf.iPresent;
                                rec["exist"] = inf.iExist;
                                rec["active"] = active;
                                adapters.Add(rec);
                                if (active == 1 && !foundActive)
                                {
                                    primaryIdx = inf.iAdapterIndex;
                                    foundActive = true;
                                }
                            }
                        }
                        finally
                        {
                            Marshal.FreeHGlobal(infoBuf);
                        }
                    }

                    byte[] verRaw;
                    result["graphics_versions_x2"] = CallBuf2(hMod, "ADL2_Graphics_VersionsX2_Get", ctx, 1024, 12, out verRaw);
                    var verStrings = new string[4];
                    for (int s = 0; s < 4; s++)
                    {
                        verStrings[s] = verRaw != null ? DecodeNullTerminatedAscii(verRaw, s * 256, 256) : string.Empty;
                    }
                    result["graphics_versions_strings"] = verStrings;

                    int platVal = -1;
                    int platRc = -1;
                    var fnPlat = GetProc<FnCtxOutInt>(hMod, "ADL2_Graphics_Platform_Get");
                    if (fnPlat != null) platRc = fnPlat(ctx, out platVal);
                    var platDict = new Dictionary<string, object>();
                    platDict["rc"] = platRc;
                    platDict["value"] = platVal;
                    result["graphics_platform"] = platDict;

                    int idx = primaryIdx;
                    result["probed_adapter_index"] = idx;

                    string[] threeArgFns = new string[]
                    {
                        "ADL2_DriverFrameGenerationSupport_Get",
                        "ADL2_DriverFrameGeneration_Settings_Get",
                        "ADL2_DriverMLSRSupport_Get",
                        "ADL2_DriverUpscaleSupport_Get",
                        "ADL2_DriverUpscale_Settings_Get",
                        "ADL2_TurboSyncSupport_Get",
                        "ADL2_DELAG_Settings_Get",
                        "ADL2_DELAG_SettingsX2_Get",
                        "ADL2_DELAG_SettingsX4_Get",
                        "ADL2_RIS_Settings_Get",
                        "ADL2_RIS_SettingsX2_Get",
                        "ADL2_CHILL_SettingsX2_Get",
                        "ADL2_Chill_Settings_Get",
                        "ADL2_BOOST_Settings_Get",
                        "ADL2_BOOST_Settings_GetX2",
                        "ADL2_BOOST_SettingsX3_Get",
                        "ADL2_BOOST_SettingsX4_Get",
                        "ADL2_RTBOOST_Settings_Get",
                        "ADL2_SmartAccessMemory_Mode_Get",
                        "ADL2_DVRSupport_Get",
                        "ADL2_Adapter_PMLog_Support_Get",
                        "ADL2_OverdriveN_CapabilitiesX2_Get",
                        "ADL2_OneClickOverclocking_Caps_Get",
                        "ADL2_PROVSR_Settings_Get"
                    };

                    for (int i = 0; i < threeArgFns.Length; i++)
                    {
                        features[threeArgFns[i]] = CallBuf3(hMod, threeArgFns[i], ctx, idx, 1024, 16);
                    }

                    byte[] savRaw;
                    features["ADL2_SmartAccessVideo_Available_Get"] = CallBuf2(hMod, "ADL2_SmartAccessVideo_Available_Get", ctx, 64, 4, out savRaw);

                    int cmin = -1, cmax = -1, crc = -1;
                    var fnChillCaps = GetProc<FnCtxIntOut2>(hMod, "ADL2_Chill_Caps_Get");
                    if (fnChillCaps != null) crc = fnChillCaps(ctx, idx, out cmin, out cmax);
                    var chillCapsDict = new Dictionary<string, object>();
                    chillCapsDict["rc"] = crc;
                    chillCapsDict["min_fps"] = cmin;
                    chillCapsDict["max_fps"] = cmax;
                    features["ADL2_Chill_Caps_Get"] = chillCapsDict;

                    int odSup = -1, odEn = -1, odVer = -1, orc = -1;
                    var fnOdCaps = GetProc<FnCtxIntOut3>(hMod, "ADL2_Overdrive_Caps");
                    if (fnOdCaps != null) orc = fnOdCaps(ctx, idx, out odSup, out odEn, out odVer);
                    var odCapsDict = new Dictionary<string, object>();
                    odCapsDict["rc"] = orc;
                    odCapsDict["supported"] = odSup;
                    odCapsDict["enabled"] = odEn;
                    odCapsDict["version"] = odVer;
                    features["ADL2_Overdrive_Caps"] = odCapsDict;

                    // Display enumeration
                    int numDisp = 0;
                    IntPtr dispPtr = IntPtr.Zero;
                    int drc = -1;
                    var fnDispInfo = GetProc<FnDisplayInfoGet>(hMod, "ADL2_Display_DisplayInfo_Get");
                    var fnFsState = GetProc<FnCtxIntIntOut2>(hMod, "ADL2_Display_FreeSyncState_Get");
                    if (fnDispInfo != null)
                    {
                        drc = fnDispInfo(ctx, idx, out numDisp, out dispPtr, 0);
                    }
                    result["display_enum_rc"] = drc;
                    result["num_displays"] = numDisp;
                    if (drc == 0 && dispPtr != IntPtr.Zero && numDisp > 0)
                    {
                        int dSize = Marshal.SizeOf(typeof(ADLDisplayInfo));
                        for (int d = 0; d < numDisp; d++)
                        {
                            IntPtr dp = new IntPtr(dispPtr.ToInt64() + (long)d * dSize);
                            ADLDisplayInfo di = (ADLDisplayInfo)Marshal.PtrToStructure(dp, typeof(ADLDisplayInfo));
                            bool connected = (di.iDisplayInfoValue & 1) != 0;
                            bool mapped = (di.iDisplayInfoValue & 2) != 0;
                            var drec = new Dictionary<string, object>();
                            drec["logical_idx"] = di.displayID.iDisplayLogicalIndex;
                            drec["physical_idx"] = di.displayID.iDisplayPhysicalIndex;
                            drec["name"] = DecodeNullTerminatedAscii(di.strDisplayName);
                            drec["mfg"] = DecodeNullTerminatedAscii(di.strDisplayManufacturerName);
                            drec["connector"] = di.iDisplayConnector;
                            drec["connected"] = connected;
                            drec["mapped"] = mapped;
                            drec["info_value"] = string.Format("0x{0:x}", di.iDisplayInfoValue);
                            if (connected || mapped)
                            {
                                drec["FreeSync_Cap"] = CallBuf4(hMod, "ADL2_Display_FreeSync_Cap", ctx, idx, di.displayID.iDisplayLogicalIndex, 256, 8);
                                int fsCur = -1, fsDef = -1, fsrc = -1;
                                if (fnFsState != null) fsrc = fnFsState(ctx, idx, di.displayID.iDisplayLogicalIndex, out fsCur, out fsDef);
                                var fsStateDict = new Dictionary<string, object>();
                                fsStateDict["rc"] = fsrc;
                                fsStateDict["current"] = fsCur;
                                fsStateDict["default"] = fsDef;
                                drec["FreeSyncState_Get"] = fsStateDict;
                                drec["RSR_Sharpening_Control_Get"] = CallBuf4(hMod, "ADL2_Display_RSR_Sharpening_Control_Get", ctx, idx, di.displayID.iDisplayLogicalIndex, 256, 8);
                            }
                            displays.Add(drec);
                        }
                    }

                    // Concise normalized summary (and mirror core gates in features for downstream verifiers)
                    int mlsr = ReadFirstInt(features, "ADL2_DriverMLSRSupport_Get");
                    int turbo = ReadFirstInt(features, "ADL2_TurboSyncSupport_Get");
                    int afmf = ReadFirstInt(features, "ADL2_DriverFrameGenerationSupport_Get");
                    int rsr = ReadFirstInt(features, "ADL2_DriverUpscaleSupport_Get");
                    int dvr = ReadFirstInt(features, "ADL2_DVRSupport_Get");
                    features["MLSR_FSR4"] = mlsr;
                    features["TurboSync_EnhancedSync"] = turbo;
                    features["AFMF"] = afmf;
                    features["RSR"] = rsr;
                    features["DVR_ReLive"] = dvr;

                    var summary = new Dictionary<string, object>();
                    summary["MLSR_FSR4"] = mlsr;
                    summary["TurboSync_EnhancedSync"] = turbo;
                    summary["AFMF"] = afmf;
                    summary["RSR"] = rsr;
                    summary["DVR_ReLive"] = dvr;
                    summary["AntiLagRc"] = ReadRc(features, "ADL2_DELAG_Settings_Get");
                    summary["RisRc"] = ReadRc(features, "ADL2_RIS_Settings_Get");
                    summary["ChillRc"] = ReadRc(features, "ADL2_CHILL_SettingsX2_Get");
                    summary["ChillMinFps"] = cmin;
                    summary["ChillMaxFps"] = cmax;
                    summary["BoostRc"] = ReadRc(features, "ADL2_BOOST_Settings_Get");
                    summary["OverdriveRc"] = orc;
                    summary["OverdriveSupported"] = odSup;
                    summary["OverdriveEnabled"] = odEn;
                    summary["OverdriveVersion"] = odVer;
                    summary["SamRc"] = ReadRc(features, "ADL2_SmartAccessMemory_Mode_Get");
                    summary["SamMode"] = ReadFirstInt(features, "ADL2_SmartAccessMemory_Mode_Get");
                    result["summary"] = summary;
                }
                finally
                {
                    if (ctx != IntPtr.Zero)
                    {
                        fnDestroy(ctx);
                    }
                    FreeTrackedAllocs();
                }
            }
            finally
            {
                FreeLibrary(hMod);
            }

            return result;
        }
    }
}
'@

if (-not ('DeckAmdAdrenalin.Adl2Native' -as [type])) {
    Add-Type -TypeDefinition $adlCSharp -Language CSharp
}

$rawResult = [DeckAmdAdrenalin.Adl2Native]::RunProbe()
$jsonText = ($rawResult | ConvertTo-Json -Depth 8)

if ($OutPath) {
    $resolvedOut = [IO.Path]::GetFullPath($OutPath)
    $parent = Split-Path -Parent $resolvedOut
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    [IO.File]::WriteAllText($resolvedOut, $jsonText + "`n", [Text.UTF8Encoding]::new($false))
}

if ($AsJson) {
    Write-Output $jsonText
} else {
    $jsonText | ConvertFrom-Json
}
