#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only hardware graphics API probe for x64 or x86 (D3D9, D3D11, D3D12, Vulkan, OpenGL).
    Detects hardware adapter VID/DID, feature levels, presentation health, and WARP/GDI software fallbacks.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('D3D9', 'D3D11', 'D3D12', 'Vulkan', 'OpenGL')]
    [string]$Api,
    [string]$OutPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$cs = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;

public sealed class DeckGfxProbeResult {
    public string Api, Architecture, AdapterName, VendorId, DeviceId, VersionInfo, FeatureLevel, DeviceHResult, Detail, Exception;
    public bool IsSoftwareFallback, PresentationSuccess, Success;
    public uint NodeCount;
    public string[] Modules;
}

public static class DeckGfxProbe {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryW(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    private static extern IntPtr GetProcAddress(IntPtr hMod, string name);
    [DllImport("user32.dll")]
    private static extern IntPtr GetDesktopWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowExW(uint ex, string cls, string title, uint style, int x, int y, int w, int h, IntPtr p, IntPtr m, IntPtr i, IntPtr z);
    [DllImport("user32.dll")]
    private static extern bool DestroyWindow(IntPtr w);
    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [StructLayout(LayoutKind.Sequential)]
    private struct PIXELFORMATDESCRIPTOR {
        public ushort nSize, nVersion;
        public uint dwFlags;
        public byte iPixelType, cColorBits, cRedBits, cRedShift, cGreenBits, cGreenShift, cBlueBits, cBlueShift;
        public byte cAlphaBits, cAlphaShift, cAccumBits, cAccumRedBits, cAccumGreenBits, cAccumBlueBits, cAccumAlphaBits;
        public byte cDepthBits, cStencilBits, cAuxBuffers, iLayerType, bReserved;
        public uint dwLayerMask, dwVisibleMask, dwDamageMask;
    }
    [DllImport("gdi32.dll")]
    private static extern int ChoosePixelFormat(IntPtr hdc, ref PIXELFORMATDESCRIPTOR ppfd);
    [DllImport("gdi32.dll")]
    private static extern bool SetPixelFormat(IntPtr hdc, int iPixelFormat, ref PIXELFORMATDESCRIPTOR ppfd);
    [DllImport("opengl32.dll")]
    private static extern IntPtr wglCreateContext(IntPtr hdc);
    [DllImport("opengl32.dll")]
    private static extern bool wglMakeCurrent(IntPtr hdc, IntPtr hglrc);
    [DllImport("opengl32.dll")]
    private static extern bool wglDeleteContext(IntPtr hglrc);
    [DllImport("opengl32.dll")]
    private static extern IntPtr glGetString(uint name);

    [DllImport("d3d9.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern IntPtr Direct3DCreate9(uint sdk);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    private struct D3DADAPTER_IDENTIFIER9 {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 512)] public string Driver;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 512)] public string Description;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        public long DriverVersion;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public Guid DeviceIdentifier;
        public uint WHQLLevel;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct D3D9PP {
        public uint BackBufferWidth, BackBufferHeight;
        public int BackBufferFormat;
        public uint BackBufferCount;
        public int MultiSampleType;
        public uint MultiSampleQuality;
        public int SwapEffect;
        public IntPtr DeviceWindow;
        public int Windowed, EnableAutoDepthStencil, AutoDepthStencilFormat;
        public uint Flags, FullScreenRefreshRateInHz, PresentationInterval;
    }
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int D3D9GetAdapterIdFn(IntPtr s, uint adapter, uint flags, out D3DADAPTER_IDENTIFIER9 id);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int D3D9CreateDeviceFn(IntPtr s, uint a, int t, IntPtr w, uint f, ref D3D9PP p, out IntPtr d);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int D3D9CreateTextureFn(IntPtr s, uint w, uint h, uint l, uint u, int f, int p, out IntPtr o, IntPtr sh);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int D3D9PresentFn(IntPtr s, IntPtr src, IntPtr dst, IntPtr window, IntPtr dirty);

    [StructLayout(LayoutKind.Sequential)] private struct Rational { public uint Numerator, Denominator; }
    [StructLayout(LayoutKind.Sequential)] private struct ModeDesc { public uint Width, Height; public Rational RefreshRate; public uint Format, ScanlineOrdering, Scaling; }
    [StructLayout(LayoutKind.Sequential)] private struct SampleDesc { public uint Count, Quality; }
    [StructLayout(LayoutKind.Sequential)] private struct SwapDesc { public ModeDesc BufferDesc; public SampleDesc SampleDesc; public uint BufferUsage, BufferCount; public IntPtr OutputWindow; public int Windowed; public uint SwapEffect, Flags; }
    [StructLayout(LayoutKind.Sequential)] private struct D3D11BufferDesc { public uint ByteWidth, Usage, BindFlags, CPUAccessFlags, MiscFlags, StructureByteStride; }
    [StructLayout(LayoutKind.Sequential)] private struct D3D11Texture2DDesc { public uint Width, Height, MipLevels, ArraySize, Format, SampleCount, SampleQuality, Usage, BindFlags, CPUAccessFlags, MiscFlags; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DXGI_ADAPTER_DESC1 {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        public uint LuidLow;
        public int LuidHigh;
        public uint Flags;
    }
    [DllImport("d3d11.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern int D3D11CreateDeviceAndSwapChain(IntPtr a, int t, IntPtr s, uint f, uint[] fl, uint n, uint sdk, ref SwapDesc sd, out IntPtr sc, out IntPtr d, out uint selected, out IntPtr c);
    [DllImport("dxgi.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr factory);
    [DllImport("d3d12.dll", CallingConvention = CallingConvention.StdCall)]
    private static extern int D3D12CreateDevice(IntPtr a, int fl, ref Guid iid, out IntPtr d);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int QIFn(IntPtr s, ref Guid iid, out IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int DXGIDevGetAdapterFn(IntPtr s, out IntPtr adapter);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int DXGIFactoryEnum1Fn(IntPtr s, uint idx, out IntPtr adapter);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int DXGIAdapterGetDesc1Fn(IntPtr s, out DXGI_ADAPTER_DESC1 desc);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int D3D11CreateBufferFn(IntPtr s, ref D3D11BufferDesc d, IntPtr i, out IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int D3D11CreateTexture2DFn(IntPtr s, ref D3D11Texture2DDesc d, IntPtr i, out IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int GetBufferFn(IntPtr s, uint b, ref Guid iid, out IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int CreateRTVFn(IntPtr s, IntPtr r, IntPtr d, out IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void ClearRTVFn(IntPtr s, IntPtr r, [In] float[] c);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int PresentFn(IntPtr s, uint i, uint f);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int RemovedFn(IntPtr s);

    [StructLayout(LayoutKind.Sequential)] private struct QueueDesc { public int Type, Priority, Flags; public uint NodeMask; }
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate uint NodeCountFn(IntPtr s);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int QueueFn(IntPtr s, ref QueueDesc d, ref Guid iid, out IntPtr o);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int AllocatorFn(IntPtr s, int t, ref Guid iid, out IntPtr o);

    [StructLayout(LayoutKind.Sequential)]
    private struct VkApplicationInfo {
        public uint sType; public IntPtr pNext; public IntPtr pApplicationName; public uint applicationVersion;
        public IntPtr pEngineName; public uint engineVersion; public uint apiVersion;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct VkInstanceCreateInfo {
        public uint sType; public IntPtr pNext; public uint flags; public IntPtr pApplicationInfo;
        public uint enabledLayerCount; public IntPtr ppEnabledLayerNames;
        public uint enabledExtensionCount; public IntPtr ppEnabledExtensionNames;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct VkDeviceQueueCreateInfo {
        public uint sType; public IntPtr pNext; public uint flags; public uint queueFamilyIndex;
        public uint queueCount; public IntPtr pQueuePriorities;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct VkDeviceCreateInfo {
        public uint sType; public IntPtr pNext; public uint flags; public uint queueCreateInfoCount;
        public IntPtr pQueueCreateInfos; public uint enabledLayerCount; public IntPtr ppEnabledLayerNames;
        public uint enabledExtensionCount; public IntPtr ppEnabledExtensionNames; public IntPtr pEnabledFeatures;
    }
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int VkCreateInstanceFn(ref VkInstanceCreateInfo ci, IntPtr alloc, out IntPtr inst);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void VkDestroyInstanceFn(IntPtr inst, IntPtr alloc);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int VkEnumPhysFn(IntPtr inst, ref uint count, [Out] IntPtr[] devs);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void VkGetPhysPropsFn(IntPtr dev, IntPtr propsBuf);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate int VkCreateDeviceFn(IntPtr phys, ref VkDeviceCreateInfo ci, IntPtr alloc, out IntPtr dev);
    [UnmanagedFunctionPointer(CallingConvention.StdCall)] private delegate void VkDestroyDeviceFn(IntPtr dev, IntPtr alloc);

    private static IntPtr V(IntPtr o, int i) { return Marshal.ReadIntPtr(Marshal.ReadIntPtr(o), i * IntPtr.Size); }
    private static string H(int v) { return "0x" + unchecked((uint)v).ToString("X8"); }
    private static string[] Mods() {
        var r = new List<string>();
        foreach (ProcessModule m in Process.GetCurrentProcess().Modules) {
            if (m.ModuleName.StartsWith("amd", StringComparison.OrdinalIgnoreCase) ||
                m.ModuleName.StartsWith("ati", StringComparison.OrdinalIgnoreCase) ||
                m.ModuleName.StartsWith("vulkan", StringComparison.OrdinalIgnoreCase) ||
                m.ModuleName.StartsWith("opengl", StringComparison.OrdinalIgnoreCase) ||
                m.ModuleName.IndexOf("warp", StringComparison.OrdinalIgnoreCase) >= 0) {
                r.Add(m.ModuleName + "|" + m.FileName + "|" + m.FileVersionInfo.FileVersion);
            }
        }
        return r.ToArray();
    }

    public static DeckGfxProbeResult Run(string api) {
        var r = new DeckGfxProbeResult { Api = api, Architecture = IntPtr.Size == 8 ? "x64" : "x86" };
        try {
            if (api == "D3D9") RunD3D9(r);
            else if (api == "D3D11") RunD3D11(r);
            else if (api == "D3D12") RunD3D12(r);
            else if (api == "Vulkan") RunVulkan(r);
            else if (api == "OpenGL") RunOpenGL(r);
        } catch (Exception ex) {
            r.Exception = ex.ToString();
            r.Success = false;
            try { r.Modules = Mods(); } catch {}
        }
        return r;
    }

    private static void RunD3D9(DeckGfxProbeResult r) {
        IntPtr root = IntPtr.Zero, d = IntPtr.Zero, tex = IntPtr.Zero;
        try {
            root = Direct3DCreate9(32);
            if (root == IntPtr.Zero) { r.DeviceHResult = "NULL"; return; }
            var getId = (D3D9GetAdapterIdFn)Marshal.GetDelegateForFunctionPointer(V(root, 5), typeof(D3D9GetAdapterIdFn));
            D3DADAPTER_IDENTIFIER9 id;
            if (getId(root, 0, 0, out id) >= 0) {
                r.AdapterName = id.Description;
                r.VendorId = "0x" + id.VendorId.ToString("X4");
                r.DeviceId = "0x" + id.DeviceId.ToString("X4");
                r.VersionInfo = id.Driver;
                r.IsSoftwareFallback = (id.VendorId != 0x1002);
            }
            var pp = new D3D9PP { SwapEffect = 1, DeviceWindow = GetDesktopWindow(), Windowed = 1 };
            var createDev = (D3D9CreateDeviceFn)Marshal.GetDelegateForFunctionPointer(V(root, 16), typeof(D3D9CreateDeviceFn));
            int dh = createDev(root, 0, 1, pp.DeviceWindow, 0x40, ref pp, out d);
            if (dh < 0) dh = createDev(root, 0, 1, pp.DeviceWindow, 0x20, ref pp, out d);
            r.DeviceHResult = H(dh);
            if (dh >= 0 && d != IntPtr.Zero) {
                var createTex = (D3D9CreateTextureFn)Marshal.GetDelegateForFunctionPointer(V(d, 23), typeof(D3D9CreateTextureFn));
                int th = createTex(d, 64, 64, 1, 0, 21, 0, out tex, IntPtr.Zero);
                var pres = (D3D9PresentFn)Marshal.GetDelegateForFunctionPointer(V(d, 17), typeof(D3D9PresentFn));
                bool ok = true;
                for (int i = 0; i < 5; i++) if (pres(d, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero) < 0) ok = false;
                r.PresentationSuccess = ok;
                r.Detail = "TexHR=" + H(th);
                r.Success = (th >= 0 && ok && !r.IsSoftwareFallback);
                r.Modules = Mods();
            }
        } finally {
            if (tex != IntPtr.Zero) Marshal.Release(tex);
            if (d != IntPtr.Zero) Marshal.Release(d);
            if (root != IntPtr.Zero) Marshal.Release(root);
        }
    }

    private static void RunD3D11(DeckGfxProbeResult r) {
        IntPtr w = IntPtr.Zero, sc = IntPtr.Zero, d = IntPtr.Zero, c = IntPtr.Zero, o1 = IntPtr.Zero, o2 = IntPtr.Zero, bb = IntPtr.Zero, rt = IntPtr.Zero, dxgiDev = IntPtr.Zero, adp = IntPtr.Zero, adp1 = IntPtr.Zero;
        try {
            w = CreateWindowExW(0x80, "STATIC", "DeckProbe11", 0x80000000, -32000, -32000, 64, 64, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
            var sd = new SwapDesc();
            sd.BufferDesc.Width = 64; sd.BufferDesc.Height = 64;
            sd.BufferDesc.RefreshRate.Numerator = 60; sd.BufferDesc.RefreshRate.Denominator = 1;
            sd.BufferDesc.Format = 28; sd.SampleDesc.Count = 1; sd.BufferUsage = 0x20; sd.BufferCount = 1; sd.OutputWindow = w; sd.Windowed = 1;
            uint fl;
            int dh = D3D11CreateDeviceAndSwapChain(IntPtr.Zero, 1, IntPtr.Zero, 0x20, new uint[] { 0xB100, 0xB000, 0xA100, 0xA000 }, 4, 7, ref sd, out sc, out d, out fl, out c);
            r.DeviceHResult = H(dh);
            r.FeatureLevel = "0x" + fl.ToString("X4");
            if (dh >= 0 && d != IntPtr.Zero) {
                var qi = (QIFn)Marshal.GetDelegateForFunctionPointer(V(d, 0), typeof(QIFn));
                Guid iidDxgiDev = new Guid("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
                if (qi(d, ref iidDxgiDev, out dxgiDev) >= 0) {
                    var getAdp = (DXGIDevGetAdapterFn)Marshal.GetDelegateForFunctionPointer(V(dxgiDev, 7), typeof(DXGIDevGetAdapterFn));
                    if (getAdp(dxgiDev, out adp) >= 0) {
                        var qiAdp = (QIFn)Marshal.GetDelegateForFunctionPointer(V(adp, 0), typeof(QIFn));
                        Guid iidAdp1 = new Guid("29038f61-3839-4626-91fd-086879011a05");
                        if (qiAdp(adp, ref iidAdp1, out adp1) >= 0) {
                            var getDesc1 = (DXGIAdapterGetDesc1Fn)Marshal.GetDelegateForFunctionPointer(V(adp1, 10), typeof(DXGIAdapterGetDesc1Fn));
                            DXGI_ADAPTER_DESC1 desc;
                            if (getDesc1(adp1, out desc) >= 0) {
                                r.AdapterName = desc.Description;
                                r.VendorId = "0x" + desc.VendorId.ToString("X4");
                                r.DeviceId = "0x" + desc.DeviceId.ToString("X4");
                                r.IsSoftwareFallback = ((desc.Flags & 2) != 0) || (desc.VendorId != 0x1002);
                            }
                        }
                    }
                }
                var bd = new D3D11BufferDesc { ByteWidth = 4096, BindFlags = 1 };
                int bh = ((D3D11CreateBufferFn)Marshal.GetDelegateForFunctionPointer(V(d, 3), typeof(D3D11CreateBufferFn)))(d, ref bd, IntPtr.Zero, out o1);
                var td = new D3D11Texture2DDesc { Width = 64, Height = 64, MipLevels = 1, ArraySize = 1, Format = 28, SampleCount = 1, BindFlags = 0x28 };
                int th = ((D3D11CreateTexture2DFn)Marshal.GetDelegateForFunctionPointer(V(d, 5), typeof(D3D11CreateTexture2DFn)))(d, ref td, IntPtr.Zero, out o2);
                Guid ti = new Guid("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
                int gb = ((GetBufferFn)Marshal.GetDelegateForFunctionPointer(V(sc, 9), typeof(GetBufferFn)))(sc, 0, ref ti, out bb);
                int rr = -1;
                if (gb >= 0) rr = ((CreateRTVFn)Marshal.GetDelegateForFunctionPointer(V(d, 9), typeof(CreateRTVFn)))(d, bb, IntPtr.Zero, out rt);
                bool ok = true;
                if (rr >= 0) {
                    var clear = (ClearRTVFn)Marshal.GetDelegateForFunctionPointer(V(c, 50), typeof(ClearRTVFn));
                    var present = (PresentFn)Marshal.GetDelegateForFunctionPointer(V(sc, 8), typeof(PresentFn));
                    for (int i = 0; i < 5; i++) {
                        clear(c, rt, new float[] { 0.1f * i, 0.2f, 0.5f, 1.0f });
                        if (present(sc, 0, 0) < 0) ok = false;
                    }
                } else ok = false;
                int rem = ((RemovedFn)Marshal.GetDelegateForFunctionPointer(V(d, 39), typeof(RemovedFn)))(d);
                r.PresentationSuccess = ok && rem == 0;
                r.Detail = "Buf=" + H(bh) + " Tex=" + H(th) + " RTV=" + H(rr) + " Rem=" + H(rem);
                r.Success = (bh >= 0 && th >= 0 && rr >= 0 && r.PresentationSuccess && !r.IsSoftwareFallback);
                r.Modules = Mods();
            }
        } finally {
            if (adp1 != IntPtr.Zero) Marshal.Release(adp1);
            if (adp != IntPtr.Zero) Marshal.Release(adp);
            if (dxgiDev != IntPtr.Zero) Marshal.Release(dxgiDev);
            if (rt != IntPtr.Zero) Marshal.Release(rt);
            if (bb != IntPtr.Zero) Marshal.Release(bb);
            if (o2 != IntPtr.Zero) Marshal.Release(o2);
            if (o1 != IntPtr.Zero) Marshal.Release(o1);
            if (sc != IntPtr.Zero) Marshal.Release(sc);
            if (c != IntPtr.Zero) Marshal.Release(c);
            if (d != IntPtr.Zero) Marshal.Release(d);
            if (w != IntPtr.Zero) DestroyWindow(w);
        }
    }

    private static void RunD3D12(DeckGfxProbeResult r) {
        IntPtr fac = IntPtr.Zero, adp = IntPtr.Zero, d = IntPtr.Zero, o1 = IntPtr.Zero, o2 = IntPtr.Zero;
        try {
            Guid iidFac = new Guid("770aae78-f26f-4dba-a829-253c83d1b387");
            int fh = CreateDXGIFactory1(ref iidFac, out fac);
            if (fh >= 0 && fac != IntPtr.Zero) {
                var enum1 = (DXGIFactoryEnum1Fn)Marshal.GetDelegateForFunctionPointer(V(fac, 12), typeof(DXGIFactoryEnum1Fn));
                if (enum1(fac, 0, out adp) >= 0 && adp != IntPtr.Zero) {
                    var getDesc1 = (DXGIAdapterGetDesc1Fn)Marshal.GetDelegateForFunctionPointer(V(adp, 10), typeof(DXGIAdapterGetDesc1Fn));
                    DXGI_ADAPTER_DESC1 desc;
                    if (getDesc1(adp, out desc) >= 0) {
                        r.AdapterName = desc.Description;
                        r.VendorId = "0x" + desc.VendorId.ToString("X4");
                        r.DeviceId = "0x" + desc.DeviceId.ToString("X4");
                        r.IsSoftwareFallback = ((desc.Flags & 2) != 0) || (desc.VendorId != 0x1002);
                    }
                }
            }
            Guid di = new Guid("189819f1-1db6-4b57-be54-1821339b85f7");
            int[] fls = new int[] { 0xC200, 0xC100, 0xC000, 0xB100, 0xB000 };
            int dh = -1, chosenFl = 0;
            foreach (int fl in fls) {
                dh = D3D12CreateDevice(adp, fl, ref di, out d);
                if (dh >= 0 && d != IntPtr.Zero) { chosenFl = fl; break; }
            }
            r.DeviceHResult = H(dh);
            r.FeatureLevel = "0x" + chosenFl.ToString("X4");
            if (dh >= 0 && d != IntPtr.Zero) {
                r.NodeCount = ((NodeCountFn)Marshal.GetDelegateForFunctionPointer(V(d, 7), typeof(NodeCountFn)))(d);
                var qd = new QueueDesc();
                Guid qi = new Guid("0ec870a6-5d7e-4c22-8cfc-5baae07616ed");
                int qh = ((QueueFn)Marshal.GetDelegateForFunctionPointer(V(d, 8), typeof(QueueFn)))(d, ref qd, ref qi, out o1);
                Guid ai = new Guid("6102dee4-af59-4b09-b999-b44d73f09b24");
                int ah = ((AllocatorFn)Marshal.GetDelegateForFunctionPointer(V(d, 9), typeof(AllocatorFn)))(d, 0, ref ai, out o2);
                r.Detail = "Queue=" + H(qh) + " Alloc=" + H(ah);
                r.Success = (qh >= 0 && ah >= 0 && r.NodeCount > 0 && !r.IsSoftwareFallback);
                r.Modules = Mods();
            }
        } finally {
            if (o2 != IntPtr.Zero) Marshal.Release(o2);
            if (o1 != IntPtr.Zero) Marshal.Release(o1);
            if (d != IntPtr.Zero) Marshal.Release(d);
            if (adp != IntPtr.Zero) Marshal.Release(adp);
            if (fac != IntPtr.Zero) Marshal.Release(fac);
        }
    }

    private static void RunVulkan(DeckGfxProbeResult r) {
        IntPtr vk = LoadLibraryW("vulkan-1.dll");
        if (vk == IntPtr.Zero) { r.Detail = "LoadLibrary(vulkan-1.dll) failed"; return; }
        var vkCreateInstance = (VkCreateInstanceFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(vk, "vkCreateInstance"), typeof(VkCreateInstanceFn));
        var vkDestroyInstance = (VkDestroyInstanceFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(vk, "vkDestroyInstance"), typeof(VkDestroyInstanceFn));
        var vkEnumPhys = (VkEnumPhysFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(vk, "vkEnumeratePhysicalDevices"), typeof(VkEnumPhysFn));
        var vkGetProps = (VkGetPhysPropsFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(vk, "vkGetPhysicalDeviceProperties"), typeof(VkGetPhysPropsFn));
        var vkCreateDev = (VkCreateDeviceFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(vk, "vkCreateDevice"), typeof(VkCreateDeviceFn));
        var vkDestroyDev = (VkDestroyDeviceFn)Marshal.GetDelegateForFunctionPointer(GetProcAddress(vk, "vkDestroyDevice"), typeof(VkDestroyDeviceFn));

        var app = new VkApplicationInfo { sType = 0, apiVersion = (1u << 22) | (3u << 12) };
        IntPtr pApp = Marshal.AllocHGlobal(Marshal.SizeOf(app));
        IntPtr inst = IntPtr.Zero, dev = IntPtr.Zero, props = IntPtr.Zero, pPrio = IntPtr.Zero, pQci = IntPtr.Zero;
        try {
            Marshal.StructureToPtr(app, pApp, false);
            var ici = new VkInstanceCreateInfo { sType = 1, pApplicationInfo = pApp };
            int res = vkCreateInstance(ref ici, IntPtr.Zero, out inst);
            r.DeviceHResult = "VkResult=" + res;
            if (res != 0 || inst == IntPtr.Zero) return;
            uint count = 0;
            vkEnumPhys(inst, ref count, null);
            if (count == 0) { r.Detail = "0 physical devices"; return; }
            var devs = new IntPtr[count];
            vkEnumPhys(inst, ref count, devs);
            props = Marshal.AllocHGlobal(1024);
            vkGetProps(devs[0], props);
            uint apiVer = (uint)Marshal.ReadInt32(props, 0);
            uint drvVer = (uint)Marshal.ReadInt32(props, 4);
            uint vid = (uint)Marshal.ReadInt32(props, 8);
            uint did = (uint)Marshal.ReadInt32(props, 12);
            uint devType = (uint)Marshal.ReadInt32(props, 16);
            string devName = Marshal.PtrToStringAnsi(IntPtr.Add(props, 20));
            r.AdapterName = devName;
            r.VendorId = "0x" + vid.ToString("X4");
            r.DeviceId = "0x" + did.ToString("X4");
            r.VersionInfo = string.Format("API {0}.{1}.{2} / Drv 0x{3:X8} / Type {4}", (apiVer >> 22) & 0x7F, (apiVer >> 12) & 0x3FF, apiVer & 0xFFF, drvVer, devType);
            r.IsSoftwareFallback = (devType == 4 || vid != 0x1002);

            pPrio = Marshal.AllocHGlobal(4);
            Marshal.Copy(new float[] { 1.0f }, 0, pPrio, 1);
            var qci = new VkDeviceQueueCreateInfo { sType = 2, queueFamilyIndex = 0, queueCount = 1, pQueuePriorities = pPrio };
            pQci = Marshal.AllocHGlobal(Marshal.SizeOf(qci));
            Marshal.StructureToPtr(qci, pQci, false);
            var dci = new VkDeviceCreateInfo { sType = 3, queueCreateInfoCount = 1, pQueueCreateInfos = pQci };
            int dres = vkCreateDev(devs[0], ref dci, IntPtr.Zero, out dev);
            r.Detail = "PhysCount=" + count + " CreateDevice=" + dres;
            r.Success = (dres == 0 && dev != IntPtr.Zero && !r.IsSoftwareFallback);
            r.Modules = Mods();
        } finally {
            if (dev != IntPtr.Zero) vkDestroyDev(dev, IntPtr.Zero);
            if (inst != IntPtr.Zero) vkDestroyInstance(inst, IntPtr.Zero);
            if (pQci != IntPtr.Zero) Marshal.FreeHGlobal(pQci);
            if (pPrio != IntPtr.Zero) Marshal.FreeHGlobal(pPrio);
            if (props != IntPtr.Zero) Marshal.FreeHGlobal(props);
            Marshal.FreeHGlobal(pApp);
        }
    }

    private static void RunOpenGL(DeckGfxProbeResult r) {
        IntPtr w = IntPtr.Zero, hdc = IntPtr.Zero, hglrc = IntPtr.Zero;
        try {
            w = CreateWindowExW(0x80, "STATIC", "DeckProbeGL", 0x80000000, -32000, -32000, 64, 64, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
            hdc = GetDC(w);
            var pfd = new PIXELFORMATDESCRIPTOR {
                nSize = (ushort)Marshal.SizeOf(typeof(PIXELFORMATDESCRIPTOR)),
                nVersion = 1,
                dwFlags = 0x25,
                iPixelType = 0,
                cColorBits = 32,
                cDepthBits = 24
            };
            int pf = ChoosePixelFormat(hdc, ref pfd);
            if (pf == 0 || !SetPixelFormat(hdc, pf, ref pfd)) { r.Detail = "SetPixelFormat failed"; return; }
            hglrc = wglCreateContext(hdc);
            if (hglrc == IntPtr.Zero || !wglMakeCurrent(hdc, hglrc)) { r.Detail = "wglCreateContext/MakeCurrent failed"; return; }
            string vendor = Marshal.PtrToStringAnsi(glGetString(0x1F00));
            string renderer = Marshal.PtrToStringAnsi(glGetString(0x1F01));
            string version = Marshal.PtrToStringAnsi(glGetString(0x1F02));
            r.AdapterName = renderer;
            r.VendorId = vendor;
            r.VersionInfo = version;
            r.DeviceHResult = "0x00000000";
            r.IsSoftwareFallback = (vendor != null && vendor.IndexOf("Microsoft", StringComparison.OrdinalIgnoreCase) >= 0) ||
                                   (renderer != null && renderer.IndexOf("GDI Generic", StringComparison.OrdinalIgnoreCase) >= 0);
            r.Detail = "PF=" + pf;
            r.Success = (!string.IsNullOrEmpty(renderer) && !r.IsSoftwareFallback);
            r.Modules = Mods();
        } finally {
            if (hglrc != IntPtr.Zero) { wglMakeCurrent(IntPtr.Zero, IntPtr.Zero); wglDeleteContext(hglrc); }
            if (hdc != IntPtr.Zero && w != IntPtr.Zero) ReleaseDC(w, hdc);
            if (w != IntPtr.Zero) DestroyWindow(w);
        }
    }
}
'@

Add-Type -TypeDefinition $cs
$res = [DeckGfxProbe]::Run($Api)
$json = $res | ConvertTo-Json -Depth 6
if (-not [string]::IsNullOrWhiteSpace($OutPath)) {
    $parent = Split-Path -Parent $OutPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    [IO.File]::WriteAllText($OutPath, $json, [Text.UTF8Encoding]::new($false))
}
$json
if (-not $res.Success) { exit 1 }
