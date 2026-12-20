#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only VCN3 / AMF hardware encode + D3D11 DXVA video decode + Media Foundation MFT probe.
#>
[CmdletBinding()]
param(
    [string]$OutPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$cs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public sealed class DeckVideoCapsReport {
    public string D3D11DeviceHR;
    public string VideoDeviceQIHR;
    public int DecoderProfileCount;
    public string[] DecoderProfiles;
    public string[] MftHardwareEncoders;
    public string[] MftHardwareDecoders;
    public string AmfVersion;
    public int AmfInitDX11RC;
    public bool AvcEncodeInitOk;
    public bool HevcEncodeInitOk;
    public string[] AmfComponentTests;
    public string Exception;
}

public static class DeckVideoProbe {
    [DllImport("d3d11.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern int D3D11CreateDevice(IntPtr adp, int drvType, IntPtr sw, uint flags, uint[] fls, uint nfls, uint sdk, out IntPtr dev, out uint fl, out IntPtr ctx);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int QIFn(IntPtr s, ref Guid iid, out IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate uint GetProfileCountFn(IntPtr s);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetProfileFn(IntPtr s, uint idx, out Guid guid);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CheckFmtFn(IntPtr s, ref Guid profile, int fmt, out int supported);

    [DllImport("mfplat.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern int MFStartup(uint version, uint flags);
    [DllImport("mfplat.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern int MFShutdown();
    [DllImport("mfplat.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern int MFTEnumEx(Guid category, uint flags, IntPtr inputType, IntPtr outputType, out IntPtr ppActivate, out uint count);
    [DllImport("ole32.dll")]
    private static extern void CoTaskMemFree(IntPtr pv);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetStringLenFn(IntPtr s, ref Guid key, out uint len);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetStringFn(IntPtr s, ref Guid key, [MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder buf, uint bufSize, out uint len);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetGuidFn(IntPtr s, ref Guid key, out Guid val);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr LoadLibraryW(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi)] private static extern IntPtr GetProcAddress(IntPtr mod, string name);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int AMFQueryVersionFn(out ulong ver);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int AMFInitFn(ulong ver, out IntPtr factory);
    [UnmanagedFunctionPointer(CallingConvention.ThisCall)] private delegate int AmfCreateContextFn(IntPtr fac, out IntPtr ctx);
    [UnmanagedFunctionPointer(CallingConvention.ThisCall)] private delegate int AmfCreateComponentFn(IntPtr fac, IntPtr ctx, [MarshalAs(UnmanagedType.LPWStr)] string id, out IntPtr comp);
    [UnmanagedFunctionPointer(CallingConvention.ThisCall)] private delegate int AmfInitDX11Fn(IntPtr ctx, IntPtr dx11Dev, int dxVer);
    [UnmanagedFunctionPointer(CallingConvention.ThisCall)] private delegate int AmfCompInitFn(IntPtr comp, int fmt, int w, int h);
    [UnmanagedFunctionPointer(CallingConvention.ThisCall)] private delegate int AmfTerminateFn(IntPtr obj);
    [UnmanagedFunctionPointer(CallingConvention.ThisCall)] private delegate long AmfReleaseFn(IntPtr obj);

    private static IntPtr V(IntPtr o, int i) { return Marshal.ReadIntPtr(Marshal.ReadIntPtr(o), i * IntPtr.Size); }
    private static string H(int v) { return "0x" + unchecked((uint)v).ToString("X8"); }

    private static readonly Dictionary<Guid, string> KnownProfiles = new Dictionary<Guid, string> {
        { new Guid("1b81be68-a0c7-11d3-b984-00c04f2e73c5"), "H264_VLD_NoFGT" },
        { new Guid("5b11d51b-2f4c-4452-bcc3-09f2a1160cc0"), "HEVC_VLD_Main" },
        { new Guid("107af0e0-ef1a-4d19-aba8-67a163073d13"), "HEVC_VLD_Main10" },
        { new Guid("463707f8-a1d0-4585-876d-83aa6d60b89e"), "VP9_VLD_Profile0" },
        { new Guid("a4c749ef-6ecf-48aa-8448-50a7a1165ff7"), "VP9_VLD_10bit_Profile2" },
        { new Guid("b8be4ccb-cf53-46ba-8d59-d6b8a6da5d2a"), "AV1_VLD_Profile0" },
        { new Guid("ee27417f-5e28-4e65-beea-1d26b508adc9"), "MPEG2and1_VLD" },
        { new Guid("1b81bea3-a0c7-11d3-b984-00c04f2e73c5"), "VC1_VLD" },
        { new Guid("84ad67f6-4c21-419a-9f0b-24f0578906c1"), "MJPEG_VLD_AMD" }
    };

    private static string GetAttrStr(IntPtr act, Guid key) {
        uint len = 0;
        var getLen = (GetStringLenFn)Marshal.GetDelegateForFunctionPointer(V(act, 11), typeof(GetStringLenFn));
        if (getLen(act, ref key, out len) < 0 || len == 0) return "";
        var sb = new System.Text.StringBuilder((int)len + 2);
        var getStr = (GetStringFn)Marshal.GetDelegateForFunctionPointer(V(act, 12), typeof(GetStringFn));
        if (getStr(act, ref key, sb, len + 2, out len) < 0) return "";
        return sb.ToString();
    }

    private static string[] EnumHardwareMfts(Guid category) {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var list = new List<string>();
        IntPtr ppAct = IntPtr.Zero;
        uint count = 0;
        int hr = MFTEnumEx(category, 0x4 | 0x40, IntPtr.Zero, IntPtr.Zero, out ppAct, out count);
        if (hr < 0) return list.ToArray();
        Guid keyFriendly = new Guid("314ffbae-5b41-4c95-9c19-4e7d586face3");
        Guid keyClsid = new Guid("6821c42b-65a4-4e82-99bc-9a88205ecd0c");
        try {
            for (uint i = 0; i < count; i++) {
                IntPtr act = Marshal.ReadIntPtr(ppAct, (int)(i * IntPtr.Size));
                if (act == IntPtr.Zero) continue;
                try {
                    string name = GetAttrStr(act, keyFriendly);
                    Guid clsid = Guid.Empty;
                    ((GetGuidFn)Marshal.GetDelegateForFunctionPointer(V(act, 10), typeof(GetGuidFn)))(act, ref keyClsid, out clsid);
                    string entry = name + " (" + clsid + ")";
                    if (seen.Add(entry)) list.Add(entry);
                } finally {
                    Marshal.Release(act);
                }
            }
        } finally {
            if (ppAct != IntPtr.Zero) CoTaskMemFree(ppAct);
        }
        return list.ToArray();
    }

    public static DeckVideoCapsReport Run() {
        var r = new DeckVideoCapsReport { AmfInitDX11RC = -1 };
        IntPtr dev = IntPtr.Zero, ctx = IntPtr.Zero, vdev = IntPtr.Zero;
        try {
            uint fl;
            int dhr = D3D11CreateDevice(IntPtr.Zero, 1, IntPtr.Zero, 0x20, new uint[] { 0xB100, 0xB000 }, 2, 7, out dev, out fl, out ctx);
            r.D3D11DeviceHR = H(dhr);
            if (dhr >= 0 && dev != IntPtr.Zero) {
                Guid iidVdev = new Guid("10EC4D5B-975A-4689-B9E4-D0AAC30FE333");
                var qi = (QIFn)Marshal.GetDelegateForFunctionPointer(V(dev, 0), typeof(QIFn));
                int qhr = qi(dev, ref iidVdev, out vdev);
                r.VideoDeviceQIHR = H(qhr);
                if (qhr >= 0 && vdev != IntPtr.Zero) {
                    uint pcnt = ((GetProfileCountFn)Marshal.GetDelegateForFunctionPointer(V(vdev, 11), typeof(GetProfileCountFn)))(vdev);
                    r.DecoderProfileCount = (int)pcnt;
                    var profs = new List<string>();
                    var getP = (GetProfileFn)Marshal.GetDelegateForFunctionPointer(V(vdev, 12), typeof(GetProfileFn));
                    var chkF = (CheckFmtFn)Marshal.GetDelegateForFunctionPointer(V(vdev, 13), typeof(CheckFmtFn));
                    for (uint i = 0; i < pcnt; i++) {
                        Guid g;
                        if (getP(vdev, i, out g) >= 0) {
                            string label = KnownProfiles.ContainsKey(g) ? KnownProfiles[g] : g.ToString();
                            int nv12 = 0, p010 = 0;
                            chkF(vdev, ref g, 103, out nv12);
                            chkF(vdev, ref g, 104, out p010);
                            profs.Add(string.Format("{0} [NV12={1},P010={2}]", label, nv12, p010));
                        }
                    }
                    r.DecoderProfiles = profs.ToArray();
                }
            }

            MFStartup(0x00020070, 0);
            try {
                r.MftHardwareEncoders = EnumHardwareMfts(new Guid("f79eac7d-e545-4387-bdee-d647d7bde42a"));
                r.MftHardwareDecoders = EnumHardwareMfts(new Guid("d6c02d4b-6833-45b4-971a-05a4b04bab91"));
            } finally {
                MFShutdown();
            }

            IntPtr amf = LoadLibraryW("amfrt64.dll");
            if (amf != IntPtr.Zero) {
                var qv = (AMFQueryVersionFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(amf, "AMFQueryVersion"), typeof(AMFQueryVersionFn));
                var init = (AMFInitFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(amf, "AMFInit"), typeof(AMFInitFn));
                ulong ver = 0; qv(out ver);
                r.AmfVersion = string.Format("{0}.{1}.{2}.{3}", (ver >> 48) & 0xFFFF, (ver >> 32) & 0xFFFF, (ver >> 16) & 0xFFFF, ver & 0xFFFF);
                IntPtr fac = IntPtr.Zero;
                if (init(ver, out fac) == 0 && fac != IntPtr.Zero) {
                    IntPtr amfCtx = IntPtr.Zero;
                    if (((AmfCreateContextFn)Marshal.GetDelegateForFunctionPointer(V(fac, 0), typeof(AmfCreateContextFn)))(fac, out amfCtx) == 0 && amfCtx != IntPtr.Zero) {
                        r.AmfInitDX11RC = ((AmfInitDX11Fn)Marshal.GetDelegateForFunctionPointer(V(amfCtx, 18), typeof(AmfInitDX11Fn)))(amfCtx, IntPtr.Zero, 1);
                        var createComp = (AmfCreateComponentFn)Marshal.GetDelegateForFunctionPointer(V(fac, 1), typeof(AmfCreateComponentFn));
                        var tests = new List<string>();
                        foreach (string id in new[] {
                            "AMFVideoEncoderVCE_AVC",
                            "AMFVideoEncoderHW_HEVC",
                            "AMFVideoEncoderHW_AV1",
                            "AMFVideoDecoderUVD_H264_AVC",
                            "AMFVideoDecoderHW_H265_HEVC",
                            "AMFVideoDecoderHW_VP9",
                            "AMFVideoDecoderHW_AV1"
                        }) {
                            IntPtr comp = IntPtr.Zero;
                            int crc = createComp(fac, amfCtx, id, out comp);
                            if (crc == 0 && comp != IntPtr.Zero) {
                                int irc = -1;
                                if (id.IndexOf("Encoder", StringComparison.OrdinalIgnoreCase) >= 0) {
                                    irc = ((AmfCompInitFn)Marshal.GetDelegateForFunctionPointer(V(comp, 17), typeof(AmfCompInitFn)))(comp, 1, 1920, 1080);
                                    if (irc == 0) ((AmfTerminateFn)Marshal.GetDelegateForFunctionPointer(V(comp, 19), typeof(AmfTerminateFn)))(comp);
                                    if (id == "AMFVideoEncoderVCE_AVC") r.AvcEncodeInitOk = (irc == 0);
                                    if (id == "AMFVideoEncoderHW_HEVC") r.HevcEncodeInitOk = (irc == 0);
                                }
                                tests.Add(string.Format("{0}: Create=0{1}", id, irc >= 0 ? (" Init1080p=" + irc) : ""));
                                ((AmfReleaseFn)Marshal.GetDelegateForFunctionPointer(V(comp, 1), typeof(AmfReleaseFn)))(comp);
                            } else {
                                tests.Add(string.Format("{0}: Create={1}", id, crc));
                            }
                        }
                        r.AmfComponentTests = tests.ToArray();
                        ((AmfTerminateFn)Marshal.GetDelegateForFunctionPointer(V(amfCtx, 13), typeof(AmfTerminateFn)))(amfCtx);
                        ((AmfReleaseFn)Marshal.GetDelegateForFunctionPointer(V(amfCtx, 1), typeof(AmfReleaseFn)))(amfCtx);
                    }
                }
            }
        } catch (Exception ex) {
            r.Exception = ex.ToString();
        } finally {
            if (vdev != IntPtr.Zero) Marshal.Release(vdev);
            if (ctx != IntPtr.Zero) Marshal.Release(ctx);
            if (dev != IntPtr.Zero) Marshal.Release(dev);
        }
        return r;
    }
}
'@

Add-Type -TypeDefinition $cs
$rep = [DeckVideoProbe]::Run()
$json = $rep | ConvertTo-Json -Depth 6
if (-not [string]::IsNullOrWhiteSpace($OutPath)) {
    $parent = Split-Path -Parent $OutPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    [IO.File]::WriteAllText($OutPath, $json, [Text.UTF8Encoding]::new($false))
}
$json
