#Requires -Version 5.1
<#
.SYNOPSIS
    Pure PowerShell 5.1 + inline C# P/Invoke probe for AMD Display Library (atiadlxx.dll),
    OpenCL (OpenCL.dll), AMD HIP 6 (amdhip64_6.dll), Video Super Resolution (ADL2_MMD_Features_Caps),
    and WHQL sidecar PnP bindings.
.DESCRIPTION
    Zero external dependencies (no Python required). Queries:
      - Live ADL2 adapter info, graphics versions, platform type, display caps (FreeSync, RSR),
        Adrenalin feature gates (FSR 4.1 MLSR, Enhanced Sync / TurboSync, AFMF 2.1, RSR,
        ReLive DVR, Anti-Lag, RIS, Chill, Boost, Overdrive Caps, Smart Access Memory, ProVSR),
        and ADL2_MMD_Features_Caps (VideoUpScale / SuperResolution consumer VSR support bits).
      - Live OpenCL platform & GPU device probe via OpenCL.dll (gracefully handles missing DLL
        or CL_PLATFORM_NOT_FOUND_KHR -1001 without throwing).
      - Live AMD HIP 6 GPU device probe via amdhip64_6.dll (hipGetDeviceCount + device name +
        gcnArchName; gracefully handles missing DLL or hipErrorNoDevice 100 without throwing).
      - Active Display class registry VideoUpscale (VSR) and Vari-Bright policy snapshot.
      - Live PnP software component binding snapshot for WHQL sidecars (SWC\AMDOCL*,
        SWC\AMDFDANS*, SWC\AMDWIN*, SWC\AMDFENDR*, SWC\AMDXE*).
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

namespace DeckAmdAdrenalinV2
{
    public static class OpenClNative
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibrary(string lpFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool FreeLibrary(IntPtr hModule);

        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        private delegate int FnClGetPlatformIDs(uint numEntries, IntPtr[] platforms, out uint numPlatforms);

        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        private delegate int FnClGetPlatformInfo(IntPtr platform, uint paramName, UIntPtr paramValueSize, IntPtr paramValue, out UIntPtr paramValueSizeRet);

        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        private delegate int FnClGetDeviceIDs(IntPtr platform, ulong deviceType, uint numEntries, IntPtr[] devices, out uint numDevices);

        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        private delegate int FnClGetDeviceInfo(IntPtr device, uint paramName, UIntPtr paramValueSize, IntPtr paramValue, out UIntPtr paramValueSizeRet);

        private static T GetProc<T>(IntPtr hMod, string name) where T : class
        {
            IntPtr p = GetProcAddress(hMod, name);
            if (p == IntPtr.Zero) return null;
            return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
        }

        private static string QueryString(FnClGetPlatformInfo fn, IntPtr handle, uint paramId)
        {
            UIntPtr needed;
            if (fn(handle, paramId, UIntPtr.Zero, IntPtr.Zero, out needed) != 0) return string.Empty;
            int sz = (int)needed.ToUInt64();
            if (sz <= 0 || sz > 4096) return string.Empty;
            IntPtr mem = Marshal.AllocHGlobal(sz);
            try
            {
                if (fn(handle, paramId, new UIntPtr((uint)sz), mem, out needed) != 0) return string.Empty;
                byte[] raw = new byte[sz];
                Marshal.Copy(mem, raw, 0, sz);
                int len = 0;
                while (len < raw.Length && raw[len] != 0) len++;
                return Encoding.UTF8.GetString(raw, 0, len).Trim();
            }
            finally
            {
                Marshal.FreeHGlobal(mem);
            }
        }

        private static string QueryDeviceString(FnClGetDeviceInfo fn, IntPtr handle, uint paramId)
        {
            UIntPtr needed;
            if (fn(handle, paramId, UIntPtr.Zero, IntPtr.Zero, out needed) != 0) return string.Empty;
            int sz = (int)needed.ToUInt64();
            if (sz <= 0 || sz > 4096) return string.Empty;
            IntPtr mem = Marshal.AllocHGlobal(sz);
            try
            {
                if (fn(handle, paramId, new UIntPtr((uint)sz), mem, out needed) != 0) return string.Empty;
                byte[] raw = new byte[sz];
                Marshal.Copy(mem, raw, 0, sz);
                int len = 0;
                while (len < raw.Length && raw[len] != 0) len++;
                return Encoding.UTF8.GetString(raw, 0, len).Trim();
            }
            finally
            {
                Marshal.FreeHGlobal(mem);
            }
        }

        private static uint QueryDeviceUInt32(FnClGetDeviceInfo fn, IntPtr handle, uint paramId)
        {
            IntPtr mem = Marshal.AllocHGlobal(4);
            try
            {
                UIntPtr needed;
                if (fn(handle, paramId, new UIntPtr(4u), mem, out needed) != 0) return 0u;
                return (uint)Marshal.ReadInt32(mem);
            }
            finally
            {
                Marshal.FreeHGlobal(mem);
            }
        }

        public static Dictionary<string, object> ProbeOpenCl()
        {
            var res = new Dictionary<string, object>();
            res["available"] = false;
            res["error_code"] = 0;
            res["platform_count"] = 0;
            res["platform_name"] = string.Empty;
            res["platform_version"] = string.Empty;
            res["device_name"] = string.Empty;
            res["driver_version"] = string.Empty;
            res["compute_units"] = 0;

            string dllPath = Environment.ExpandEnvironmentVariables(@"%SystemRoot%\System32\OpenCL.dll");
            IntPtr hMod = LoadLibrary(dllPath);
            if (hMod == IntPtr.Zero) hMod = LoadLibrary("OpenCL.dll");
            if (hMod == IntPtr.Zero)
            {
                res["error_code"] = -1;
                res["error"] = "OpenCL.dll not found";
                return res;
            }

            try
            {
                var fnGetPlatIds = GetProc<FnClGetPlatformIDs>(hMod, "clGetPlatformIDs");
                var fnGetPlatInfo = GetProc<FnClGetPlatformInfo>(hMod, "clGetPlatformInfo");
                var fnGetDevIds = GetProc<FnClGetDeviceIDs>(hMod, "clGetDeviceIDs");
                var fnGetDevInfo = GetProc<FnClGetDeviceInfo>(hMod, "clGetDeviceInfo");
                if (fnGetPlatIds == null || fnGetPlatInfo == null || fnGetDevIds == null || fnGetDevInfo == null)
                {
                    res["error_code"] = -2;
                    res["error"] = "Required OpenCL exports missing";
                    return res;
                }

                uint numPlatforms = 0u;
                int rc = fnGetPlatIds(0u, null, out numPlatforms);
                res["error_code"] = rc;
                res["platform_count"] = (int)numPlatforms;
                if (rc != 0 || numPlatforms == 0u)
                {
                    return res;
                }

                IntPtr[] platforms = new IntPtr[numPlatforms];
                rc = fnGetPlatIds(numPlatforms, platforms, out numPlatforms);
                res["error_code"] = rc;
                if (rc != 0) return res;

                // Prefer AMD platform if multiple ICDs exist
                IntPtr selectedPlat = platforms[0];
                string selectedPlatName = QueryString(fnGetPlatInfo, platforms[0], 0x0902u); // CL_PLATFORM_NAME
                string selectedPlatVer = QueryString(fnGetPlatInfo, platforms[0], 0x0901u);  // CL_PLATFORM_VERSION
                for (int i = 0; i < (int)numPlatforms; i++)
                {
                    string pn = QueryString(fnGetPlatInfo, platforms[i], 0x0902u);
                    if (pn.IndexOf("AMD", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        selectedPlat = platforms[i];
                        selectedPlatName = pn;
                        selectedPlatVer = QueryString(fnGetPlatInfo, platforms[i], 0x0901u);
                        break;
                    }
                }
                res["platform_name"] = selectedPlatName;
                res["platform_version"] = selectedPlatVer;

                uint numDevs = 0u;
                // CL_DEVICE_TYPE_GPU = 4
                int drc = fnGetDevIds(selectedPlat, 4UL, 0u, null, out numDevs);
                if (drc != 0 || numDevs == 0u)
                {
                    // Fallback CL_DEVICE_TYPE_ALL = 0xFFFFFFFF
                    drc = fnGetDevIds(selectedPlat, 0xFFFFFFFFUL, 0u, null, out numDevs);
                }
                res["error_code"] = drc;
                if (drc != 0 || numDevs == 0u)
                {
                    return res;
                }

                IntPtr[] devs = new IntPtr[numDevs];
                drc = fnGetDevIds(selectedPlat, 4UL, numDevs, devs, out numDevs);
                if (drc != 0 || numDevs == 0u)
                {
                    drc = fnGetDevIds(selectedPlat, 0xFFFFFFFFUL, numDevs, devs, out numDevs);
                }
                res["error_code"] = drc;
                if (drc != 0 || numDevs == 0u) return res;

                IntPtr dev = devs[0];
                res["device_name"] = QueryDeviceString(fnGetDevInfo, dev, 0x102Bu);    // CL_DEVICE_NAME
                res["driver_version"] = QueryDeviceString(fnGetDevInfo, dev, 0x102Du); // CL_DRIVER_VERSION
                res["compute_units"] = (int)QueryDeviceUInt32(fnGetDevInfo, dev, 0x1002u); // CL_DEVICE_MAX_COMPUTE_UNITS
                res["available"] = true;
            }
            catch (Exception ex)
            {
                res["error_code"] = -99;
                res["error"] = ex.Message;
            }
            finally
            {
                FreeLibrary(hMod);
            }

            return res;
        }
    }

    public static class HipNative
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibrary(string lpFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        private static extern IntPtr GetProcAddress(IntPtr hModule, string procName);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool FreeLibrary(IntPtr hModule);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnHipGetDeviceCount(out int count);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnHipDeviceGetName(IntPtr nameBuf, int len, int device);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnHipGetDeviceProperties(IntPtr propBuf, int device);

        private static T GetProc<T>(IntPtr hMod, string name) where T : class
        {
            IntPtr p = GetProcAddress(hMod, name);
            if (p == IntPtr.Zero) return null;
            return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
        }

        private static string DecodeNullTerminatedAscii(byte[] buf, int offset, int maxLen)
        {
            if (buf == null || offset >= buf.Length) return string.Empty;
            int end = Math.Min(buf.Length, offset + maxLen);
            int len = 0;
            while (offset + len < end && buf[offset + len] != 0) len++;
            return Encoding.ASCII.GetString(buf, offset, len).Trim();
        }

        private static string FindGcnArchName(byte[] propBuf)
        {
            if (propBuf == null || propBuf.Length < 8) return string.Empty;
            for (int i = 0; i <= propBuf.Length - 6; i++)
            {
                if (propBuf[i] == (byte)'g' && propBuf[i + 1] == (byte)'f' && propBuf[i + 2] == (byte)'x'
                    && propBuf[i + 3] >= (byte)'0' && propBuf[i + 3] <= (byte)'9')
                {
                    if (i > 0 && propBuf[i - 1] != 0) continue;
                    string cand = DecodeNullTerminatedAscii(propBuf, i, 64);
                    if (cand.Length >= 6 && cand.Length <= 32)
                    {
                        bool ok = true;
                        for (int c = 0; c < cand.Length; c++)
                        {
                            char ch = cand[c];
                            if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == ':' || ch == '-' || ch == '+' || ch == '_'))
                            {
                                ok = false;
                                break;
                            }
                        }
                        if (ok) return cand;
                    }
                }
            }
            return string.Empty;
        }

        public static Dictionary<string, object> ProbeHip()
        {
            var res = new Dictionary<string, object>();
            res["available"] = false;
            res["dll_loaded"] = false;
            res["error_code"] = 0;
            res["device_count"] = 0;
            res["device_name"] = string.Empty;
            res["gcn_arch_name"] = string.Empty;

            string dllPath = Environment.ExpandEnvironmentVariables(@"%SystemRoot%\System32\amdhip64_6.dll");
            IntPtr hMod = LoadLibrary(dllPath);
            if (hMod == IntPtr.Zero) hMod = LoadLibrary("amdhip64_6.dll");
            if (hMod == IntPtr.Zero)
            {
                res["error_code"] = -1;
                res["error"] = "amdhip64_6.dll not found";
                return res;
            }
            res["dll_loaded"] = true;

            try
            {
                var fnCount = GetProc<FnHipGetDeviceCount>(hMod, "hipGetDeviceCount");
                if (fnCount == null)
                {
                    res["error_code"] = -2;
                    res["error"] = "hipGetDeviceCount export missing";
                    return res;
                }

                int devCount = 0;
                int rc = fnCount(out devCount);
                res["error_code"] = rc;
                res["device_count"] = devCount;
                if (rc != 0 || devCount <= 0)
                {
                    return res;
                }

                var fnName = GetProc<FnHipDeviceGetName>(hMod, "hipDeviceGetName");
                if (fnName != null)
                {
                    IntPtr nameBuf = Marshal.AllocHGlobal(256);
                    try
                    {
                        byte[] zeros = new byte[256];
                        Marshal.Copy(zeros, 0, nameBuf, 256);
                        if (fnName(nameBuf, 256, 0) == 0)
                        {
                            byte[] raw = new byte[256];
                            Marshal.Copy(nameBuf, raw, 0, 256);
                            res["device_name"] = DecodeNullTerminatedAscii(raw, 0, 256);
                        }
                    }
                    finally
                    {
                        Marshal.FreeHGlobal(nameBuf);
                    }
                }

                var fnProp = GetProc<FnHipGetDeviceProperties>(hMod, "hipGetDevicePropertiesR0600");
                if (fnProp == null) fnProp = GetProc<FnHipGetDeviceProperties>(hMod, "hipGetDeviceProperties");
                if (fnProp != null)
                {
                    IntPtr propBuf = Marshal.AllocHGlobal(4096);
                    try
                    {
                        byte[] zeros = new byte[4096];
                        Marshal.Copy(zeros, 0, propBuf, 4096);
                        if (fnProp(propBuf, 0) == 0)
                        {
                            byte[] raw = new byte[4096];
                            Marshal.Copy(propBuf, raw, 0, 4096);
                            if (string.IsNullOrEmpty((string)res["device_name"]))
                            {
                                res["device_name"] = DecodeNullTerminatedAscii(raw, 0, 256);
                            }
                            res["gcn_arch_name"] = FindGcnArchName(raw);
                        }
                    }
                    finally
                    {
                        Marshal.FreeHGlobal(propBuf);
                    }
                }

                res["available"] = true;
            }
            catch (Exception ex)
            {
                res["error_code"] = -99;
                res["error"] = ex.Message;
            }
            finally
            {
                FreeLibrary(hMod);
            }

            return res;
        }
    }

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

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        private delegate int FnMmdFeaturesCaps(IntPtr context, int adapterIndex, out IntPtr pCaps, out int numCaps);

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
            result["opencl"] = OpenClNative.ProbeOpenCl();
            result["hip"] = HipNative.ProbeHip();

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

                    int mmdRc = -1;
                    int videoUpscaleVsr = -1;
                    int superResMmd = -1;
                    var mmdFeatures = new List<Dictionary<string, object>>();
                    var fnMmdCaps = GetProc<FnMmdFeaturesCaps>(hMod, "ADL2_MMD_Features_Caps");
                    if (fnMmdCaps != null)
                    {
                        IntPtr mmdPtr = IntPtr.Zero;
                        int mmdCount = 0;
                        mmdRc = fnMmdCaps(ctx, idx, out mmdPtr, out mmdCount);
                        if (mmdRc == 0 && mmdPtr != IntPtr.Zero && mmdCount > 0 && mmdCount <= 256)
                        {
                            const int MmdStride = 0x5C;
                            byte[] mmdRaw = new byte[mmdCount * MmdStride];
                            Marshal.Copy(mmdPtr, mmdRaw, 0, mmdRaw.Length);
                            for (int m = 0; m < mmdCount; m++)
                            {
                                int baseOff = m * MmdStride;
                                string fname = DecodeNullTerminatedAscii(mmdRaw, baseOff, 32);
                                uint capFlags = BitConverter.ToUInt32(mmdRaw, baseOff + 32);
                                int supBit = (int)(capFlags & 1u);
                                var mrec = new Dictionary<string, object>();
                                mrec["name"] = fname;
                                mrec["cap_flags"] = string.Format("0x{0:x}", capFlags);
                                mrec["supported"] = supBit;
                                mmdFeatures.Add(mrec);
                                if (string.Equals(fname, "VideoUpScale", StringComparison.OrdinalIgnoreCase))
                                {
                                    videoUpscaleVsr = supBit;
                                }
                                else if (string.Equals(fname, "SuperResolution", StringComparison.OrdinalIgnoreCase))
                                {
                                    superResMmd = supBit;
                                }
                            }
                        }
                    }
                    result["mmd_features_rc"] = mmdRc;
                    result["mmd_features"] = mmdFeatures;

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
                    features["VideoUpScale_VSR"] = videoUpscaleVsr;
                    features["SuperResolution_MMD"] = superResMmd;

                    var summary = new Dictionary<string, object>();
                    summary["MLSR_FSR4"] = mlsr;
                    summary["TurboSync_EnhancedSync"] = turbo;
                    summary["AFMF"] = afmf;
                    summary["RSR"] = rsr;
                    summary["DVR_ReLive"] = dvr;
                    summary["VideoUpScale_VSR"] = videoUpscaleVsr;
                    summary["SuperResolution_MMD"] = superResMmd;
                    summary["MmdFeaturesRc"] = mmdRc;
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
                    summary["ProVsrRc"] = ReadRc(features, "ADL2_PROVSR_Settings_Get");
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

if (-not ('DeckAmdAdrenalinV2.Adl2Native' -as [type])) {
    Add-Type -TypeDefinition $adlCSharp -Language CSharp
}

function Get-DisplayVsrRegistrySnapshot {
    $snap = [ordered]@{
        DriverKey                          = $null
        KMD_VideoUpscaleSupport            = $null
        videoupscale_runtime_component_na  = $null
        PP_VariBrightFeatureEnable         = $null
        DALRULE_DISABLEVARIBRIGHTBYDEFAULT = $null
    }
    try {
        $dev = Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" -ErrorAction SilentlyContinue |
            Where-Object { $_.PNPDeviceID -like 'PCI\VEN_1002&DEV_1435*' -or $_.PNPDeviceID -like 'PCI\VEN_1002&DEV_163F*' } |
            Select-Object -First 1
        if (-not $dev) { return $snap }
        $drvKey = [string](Get-PnpDeviceProperty -InstanceId ([string]$dev.PNPDeviceID) -KeyName 'DEVPKEY_Device_Driver' -ErrorAction SilentlyContinue).Data
        if (-not $drvKey) { return $snap }
        $snap.DriverKey = $drvKey
        $regPath = "SYSTEM\CurrentControlSet\Control\Class\$drvKey"
        $rk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($regPath)
        if ($rk) {
            try {
                foreach ($name in @('KMD_VideoUpscaleSupport', 'videoupscale_runtime_component_na', 'PP_VariBrightFeatureEnable', 'DALRULE_DISABLEVARIBRIGHTBYDEFAULT')) {
                    $snap[$name] = $rk.GetValue($name)
                }
            } finally {
                $rk.Close()
            }
        }
    } catch {
        $snap['Error'] = $_.Exception.Message
    }
    return $snap
}

function Get-AmdSidecarBindings {
    $bindings = [ordered]@{}
    $targets = @('AMDOCL', 'AMDFDANS', 'AMDWIN', 'AMDFENDR', 'AMDXE')
    try {
        $swDevs = @(Get-CimInstance Win32_PnPEntity -Filter "PNPDeviceID LIKE 'SWD\\DRIVERENUM\\AMD%'" -ErrorAction SilentlyContinue)
        foreach ($t in $targets) {
            $match = $swDevs | Where-Object { $_.PNPDeviceID -match ("\\$t(&|$)") } | Select-Object -First 1
            if (-not $match) {
                $bindings[$t] = [ordered]@{
                    Present        = $false
                    InstanceId     = $null
                    Status         = $null
                    ProblemCode    = $null
                    PublishedInf   = $null
                    DriverVersion  = $null
                    IsInboxGeneric = $null
                }
                continue
            }
            $inst = [string]$match.PNPDeviceID
            $inf = [string](Get-PnpDeviceProperty -InstanceId $inst -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction SilentlyContinue).Data
            $ver = [string](Get-PnpDeviceProperty -InstanceId $inst -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction SilentlyContinue).Data
            $prob = (Get-PnpDeviceProperty -InstanceId $inst -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction SilentlyContinue).Data
            $bindings[$t] = [ordered]@{
                Present        = $true
                InstanceId     = $inst
                Status         = [string]$match.Status
                ProblemCode    = if ($null -ne $prob) { [int]$prob } else { $null }
                PublishedInf   = $inf
                DriverVersion  = $ver
                IsInboxGeneric = ($inf -ieq 'c_swcomponent.inf')
            }
        }
    } catch {
        $bindings['Error'] = $_.Exception.Message
    }
    return $bindings
}

$rawResult = [DeckAmdAdrenalinV2.Adl2Native]::RunProbe()
$rawResult['vsr_registry'] = Get-DisplayVsrRegistrySnapshot
$rawResult['sidecars'] = Get-AmdSidecarBindings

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
