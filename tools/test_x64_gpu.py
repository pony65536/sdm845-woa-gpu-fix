#!/usr/bin/env python3
"""
Live end-to-end verification of x64 GPU hardware acceleration on Windows 11 ARM64
(Qualcomm SDM845 / SDM850 Adreno 630).

Requires an x64 (AMD64) Python 3 interpreter on Windows (standard library only, no pip packages).
Tests:
  1. D3DKMTQueryAdapterInfo(KMTQAITYPE_UMDRIVERNAME) UMD paths returned by dxgkrnl
  2. DXGI adapter enumeration (CreateDXGIFactory1 -> EnumAdapters1)
  3. D3D11 hardware device + HLSL vs_5_0 / ps_5_0 shader compilation + triangle draw + pixel readback
  4. D3D12 hardware device + CommandQueue + Fence GPU signal verification
  5. Loaded process modules check (confirms ARM64X qcdx UMDs loaded and d3d10warp.dll absent)
"""

import ctypes
import platform
import struct
import sys
import time
import uuid
from ctypes import POINTER, Structure, WINFUNCTYPE, byref, c_float, c_int, c_size_t, c_ubyte, c_uint, c_ulonglong, c_ushort, c_void_p, sizeof, wintypes


class GUID(Structure):
    _fields_ = [
        ("Data1", c_uint),
        ("Data2", c_ushort),
        ("Data3", c_ushort),
        ("Data4", c_ubyte * 8),
    ]


def make_guid(s: str) -> GUID:
    u = uuid.UUID(s)
    g = GUID()
    g.Data1 = u.time_low
    g.Data2 = u.time_mid
    g.Data3 = u.time_hi_version
    for i, b in enumerate(u.bytes[8:]):
        g.Data4[i] = b
    return g


def vcall(obj, idx, restype, *argtypes):
    vt = ctypes.cast(obj, POINTER(POINTER(c_void_p)))[0]
    proto = WINFUNCTYPE(restype, c_void_p, *argtypes)
    return proto(vt[idx])


def check_process_arch():
    with open(sys.executable, "rb") as f:
        data = f.read(4096)
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    machine = struct.unpack_from("<H", data, pe + 4)[0]
    arch_map = {0x014C: "x86 (32-bit)", 0x8664: "x64 (AMD64)", 0xAA64: "ARM64"}
    arch = arch_map.get(machine, f"0x{machine:04X}")
    print(f"[Process] Python={sys.executable} | PE Machine={arch} | platform={platform.machine()}")
    if machine != 0x8664:
        print("  [WARN] Current Python is NOT x64 (AMD64). Run this script with an x64 Python to test x64 emulation!")
    return machine == 0x8664


def test_d3dkmt_umd():
    print("\n[1/5] D3DKMTQueryAdapterInfo (KMTQAITYPE_UMDRIVERNAME)")
    gdi = ctypes.WinDLL("gdi32")

    class LUID(Structure):
        _fields_ = [("LowPart", c_uint), ("HighPart", ctypes.c_long)]

    class D3DKMT_ADAPTERINFO(Structure):
        _fields_ = [
            ("hAdapter", c_uint),
            ("AdapterLuid", LUID),
            ("NumOfSources", c_uint),
            ("bPresentMoveRegionsPreferred", c_uint),
        ]

    class D3DKMT_ENUMADAPTERS3(Structure):
        _fields_ = [
            ("Filter", c_ulonglong),
            ("NumAdapters", c_uint),
            ("pAdapters", POINTER(D3DKMT_ADAPTERINFO)),
        ]

    class D3DKMT_QUERYADAPTERINFO(Structure):
        _fields_ = [
            ("hAdapter", c_uint),
            ("Type", c_uint),
            ("pPrivateDriverData", c_void_p),
            ("PrivateDriverDataSize", c_uint),
        ]

    class D3DKMT_UMDFILENAMEINFO(Structure):
        _fields_ = [("Version", c_uint), ("UmdFileName", wintypes.WCHAR * 260)]

    e3 = D3DKMT_ENUMADAPTERS3()
    gdi.D3DKMTEnumAdapters3(byref(e3))
    arr = (D3DKMT_ADAPTERINFO * max(1, e3.NumAdapters))()
    e3.pAdapters = arr
    gdi.D3DKMTEnumAdapters3(byref(e3))

    for i in range(e3.NumAdapters):
        h = arr[i].hAdapter
        print(f"  Adapter[{i}] h=0x{h:X} LUID=({arr[i].AdapterLuid.HighPart}, {arr[i].AdapterLuid.LowPart})")
        for label, ver in (("DX10", 1), ("DX11", 2), ("DX12", 3)):
            info = D3DKMT_UMDFILENAMEINFO()
            info.Version = ver
            q = D3DKMT_QUERYADAPTERINFO(h, 1, ctypes.addressof(info), sizeof(info))
            st = gdi.D3DKMTQueryAdapterInfo(byref(q))
            print(f"    {label}: status=0x{st & 0xFFFFFFFF:08X} umd={info.UmdFileName!r}")


def test_dxgi_and_d3d():
    print("\n[2/5] DXGI Adapter Enumeration")

    class DXGI_ADAPTER_DESC1(Structure):
        _fields_ = [
            ("Description", wintypes.WCHAR * 128),
            ("VendorId", c_uint),
            ("DeviceId", c_uint),
            ("SubSysId", c_uint),
            ("Revision", c_uint),
            ("DedicatedVideoMemory", c_size_t),
            ("DedicatedSystemMemory", c_size_t),
            ("SharedSystemMemory", c_size_t),
            ("AdapterLuid", ctypes.c_longlong),
            ("Flags", c_uint),
        ]

    dxgi = ctypes.WinDLL("dxgi")
    factory = c_void_p()
    iid_fac1 = make_guid("770aae78-f26f-4dba-a829-253c83d1b387")
    hr = dxgi.CreateDXGIFactory1(byref(iid_fac1), byref(factory))
    if hr != 0:
        print(f"  [FAIL] CreateDXGIFactory1 hr=0x{hr & 0xFFFFFFFF:08X}")
        return False

    enum_adapters1 = vcall(factory, 12, ctypes.c_long, c_uint, POINTER(c_void_p))
    hw_adapter = None
    idx = 0
    while True:
        ad = c_void_p()
        if enum_adapters1(factory, idx, byref(ad)) != 0:
            break
        desc = DXGI_ADAPTER_DESC1()
        vcall(ad, 10, ctypes.c_long, POINTER(DXGI_ADAPTER_DESC1))(ad, byref(desc))
        kind = "SOFTWARE/WARP" if (desc.Flags & 2) else "HARDWARE"
        print(
            f"  Adapter {idx}: {desc.Description} | Vendor=0x{desc.VendorId:04X} "
            f"Dev=0x{desc.DeviceId:04X} SharedMem={desc.SharedSystemMemory // 1048576}MB [{kind}]"
        )
        if not (desc.Flags & 2) and hw_adapter is None:
            hw_adapter = ad
        idx += 1

    if hw_adapter is None:
        print("  [FAIL] No hardware GPU adapter enumerated by DXGI (WARP fallback active)!")
        return False

    # 3. D3D11 + HLSL VS/PS Shader Draw + Readback
    print("\n[3/5] D3D11 Hardware Device + HLSL VS/PS Shader Render & Readback")
    d3d11 = ctypes.WinDLL("d3d11")
    dev = c_void_p()
    ctx = c_void_p()
    fl = c_int()
    hr = d3d11.D3D11CreateDevice(hw_adapter, 0, None, 0, None, 0, 7, byref(dev), byref(fl), byref(ctx))
    print(f"  D3D11CreateDevice(hw_adapter) hr=0x{hr & 0xFFFFFFFF:08X} featureLevel=0x{fl.value:X}")
    if hr != 0:
        print("  [FAIL] D3D11CreateDevice failed!")
        return False

    d3dc = ctypes.WinDLL("d3dcompiler_47")
    hlsl = b"""
    float4 vs(uint id : SV_VertexID) : SV_Position {
        float2 p = float2((id << 1) & 2, id & 2);
        return float4(p * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    }
    float4 ps(float4 pos : SV_Position) : SV_Target {
        return float4(0.125, 0.75, 0.375, 1.0);
    }
    """

    def compile_shader(entry: bytes, target: bytes):
        blob = c_void_p()
        err = c_void_p()
        c_hr = d3dc.D3DCompile(hlsl, len(hlsl), None, None, None, entry, target, 0, 0, byref(blob), byref(err))
        if c_hr != 0:
            raise RuntimeError(f"D3DCompile({entry!r}) failed: 0x{c_hr & 0xFFFFFFFF:08X}")
        ptr = vcall(blob, 3, c_void_p)(blob)
        sz = vcall(blob, 4, c_size_t)(blob)
        return blob, ptr, sz

    vs_blob, vs_ptr, vs_sz = compile_shader(b"vs", b"vs_5_0")
    ps_blob, ps_ptr, ps_sz = compile_shader(b"ps", b"ps_5_0")
    vs = c_void_p()
    ps = c_void_p()
    hr_vs = vcall(dev, 12, ctypes.c_long, c_void_p, c_size_t, c_void_p, POINTER(c_void_p))(dev, vs_ptr, vs_sz, None, byref(vs))
    hr_ps = vcall(dev, 15, ctypes.c_long, c_void_p, c_size_t, c_void_p, POINTER(c_void_p))(dev, ps_ptr, ps_sz, None, byref(ps))
    print(f"  CreateVertexShader=0x{hr_vs & 0xFFFFFFFF:08X} | CreatePixelShader=0x{hr_ps & 0xFFFFFFFF:08X}")
    if hr_vs != 0 or hr_ps != 0:
        return False

    class D3D11_TEXTURE2D_DESC(Structure):
        _fields_ = [
            ("Width", c_uint), ("Height", c_uint), ("MipLevels", c_uint), ("ArraySize", c_uint),
            ("Format", c_uint), ("SampleCount", c_uint), ("SampleQuality", c_uint),
            ("Usage", c_uint), ("BindFlags", c_uint), ("CPUAccessFlags", c_uint), ("MiscFlags", c_uint),
        ]

    class D3D11_MAPPED_SUBRESOURCE(Structure):
        _fields_ = [("pData", c_void_p), ("RowPitch", c_uint), ("DepthPitch", c_uint)]

    class D3D11_VIEWPORT(Structure):
        _fields_ = [
            ("TopLeftX", c_float), ("TopLeftY", c_float), ("Width", c_float),
            ("Height", c_float), ("MinDepth", c_float), ("MaxDepth", c_float),
        ]

    tex_rt = c_void_p()
    tex_st = c_void_p()
    rtv = c_void_p()
    vcall(dev, 5, ctypes.c_long, POINTER(D3D11_TEXTURE2D_DESC), c_void_p, POINTER(c_void_p))(
        dev, byref(D3D11_TEXTURE2D_DESC(64, 64, 1, 1, 28, 1, 0, 0, 0x20, 0, 0)), None, byref(tex_rt)
    )
    vcall(dev, 5, ctypes.c_long, POINTER(D3D11_TEXTURE2D_DESC), c_void_p, POINTER(c_void_p))(
        dev, byref(D3D11_TEXTURE2D_DESC(64, 64, 1, 1, 28, 1, 0, 3, 0, 0x20000, 0)), None, byref(tex_st)
    )
    vcall(dev, 9, ctypes.c_long, c_void_p, c_void_p, POINTER(c_void_p))(dev, tex_rt, None, byref(rtv))

    vcall(ctx, 50, None, c_void_p, POINTER(c_float))(ctx, rtv, (c_float * 4)(0.0, 0.0, 0.0, 1.0))
    vcall(ctx, 33, None, c_uint, POINTER(c_void_p), c_void_p)(ctx, 1, (c_void_p * 1)(rtv), None)
    vcall(ctx, 44, None, c_uint, POINTER(D3D11_VIEWPORT))(ctx, 1, byref(D3D11_VIEWPORT(0, 0, 64, 64, 0, 1)))
    vcall(ctx, 24, None, c_uint)(ctx, 4)
    vcall(ctx, 11, None, c_void_p, c_void_p, c_uint)(ctx, vs, None, 0)
    vcall(ctx, 9, None, c_void_p, c_void_p, c_uint)(ctx, ps, None, 0)
    vcall(ctx, 13, None, c_uint, c_uint)(ctx, 3, 0)
    vcall(ctx, 47, None, c_void_p, c_void_p)(ctx, tex_st, tex_rt)

    mapped = D3D11_MAPPED_SUBRESOURCE()
    hmap = vcall(ctx, 14, ctypes.c_long, c_void_p, c_uint, c_uint, c_uint, POINTER(D3D11_MAPPED_SUBRESOURCE))(
        ctx, tex_st, 0, 1, 0, byref(mapped)
    )
    if hmap != 0 or not mapped.pData:
        print(f"  [FAIL] Map staging texture hr=0x{hmap & 0xFFFFFFFF:08X}")
        return False
    px = tuple((c_ubyte * 4).from_address(mapped.pData))
    vcall(ctx, 15, None, c_void_p, c_uint)(ctx, tex_st, 0)
    ok_px = all(abs(a - b) <= 1 for a, b in zip(px, (32, 191, 96, 255)))
    print(f"  [ {'PASS' if ok_px else 'FAIL'} ] HLSL Triangle Draw Readback RGBA={px} (expected ~(32, 191, 96, 255))")

    # 4. D3D12 Hardware Device + CommandQueue + Fence
    print("\n[4/5] D3D12 Hardware Device + CommandQueue + Fence Execution")
    d3d12 = ctypes.WinDLL("d3d12")
    d12dev = c_void_p()
    iid_d12dev = make_guid("189819f1-1db6-4b57-be54-1821339b85f7")
    hr12 = d3d12.D3D12CreateDevice(hw_adapter, 0xB000, byref(iid_d12dev), byref(d12dev))
    print(f"  D3D12CreateDevice(hw_adapter) hr=0x{hr12 & 0xFFFFFFFF:08X}")
    ok_d12 = False
    if hr12 == 0 and d12dev.value:
        class D3D12_COMMAND_QUEUE_DESC(Structure):
            _fields_ = [("Type", c_uint), ("Priority", c_int), ("Flags", c_uint), ("NodeMask", c_uint)]

        queue = c_void_p()
        fence = c_void_p()
        iid_q = make_guid("0ec870a6-5d7e-4c22-8cfc-5baae07616ed")
        iid_f = make_guid("0a753dcf-c4d8-4b91-adf6-be5a60d95a76")
        hrq = vcall(d12dev, 8, ctypes.c_long, POINTER(D3D12_COMMAND_QUEUE_DESC), POINTER(GUID), POINTER(c_void_p))(
            d12dev, byref(D3D12_COMMAND_QUEUE_DESC(0, 0, 0, 0)), byref(iid_q), byref(queue)
        )
        hrf = vcall(d12dev, 36, ctypes.c_long, c_ulonglong, c_uint, POINTER(GUID), POINTER(c_void_p))(
            d12dev, 0, 0, byref(iid_f), byref(fence)
        )
        if hrq == 0 and hrf == 0:
            vcall(queue, 14, ctypes.c_long, c_void_p, c_ulonglong)(queue, fence, 42)
            time.sleep(0.1)
            done = vcall(fence, 8, c_ulonglong)(fence)
            ok_d12 = (done == 42)
            print(f"  [ {'PASS' if ok_d12 else 'FAIL'} ] CommandQueue Signal(42) -> Fence CompletedValue={done}")

    # 5. Loaded GPU Modules Check
    print("\n[5/5] Loaded Graphics Modules in Current Process")
    psapi = ctypes.WinDLL("psapi")
    k32 = ctypes.WinDLL("kernel32")
    k32.GetCurrentProcess.restype = wintypes.HANDLE
    psapi.EnumProcessModules.argtypes = [wintypes.HANDLE, POINTER(wintypes.HMODULE), wintypes.DWORD, POINTER(wintypes.DWORD)]
    psapi.GetModuleFileNameExW.argtypes = [wintypes.HANDLE, wintypes.HMODULE, wintypes.LPWSTR, wintypes.DWORD]
    hproc = k32.GetCurrentProcess()
    mods = (wintypes.HMODULE * 512)()
    cb = wintypes.DWORD()
    psapi.EnumProcessModules(hproc, mods, sizeof(mods), byref(cb))
    buf = ctypes.create_unicode_buffer(512)
    loaded = []
    for j in range(cb.value // sizeof(wintypes.HMODULE)):
        if psapi.GetModuleFileNameExW(hproc, mods[j], buf, 512):
            p = buf.value
            if any(k in p.lower() for k in ("qcdx", "d3d10warp", "d3d11", "d3d12", "dxgi")):
                loaded.append(p)
                print(f"  {p}")

    has_qcdx = any("qcdx11arm64xum850" in p.lower() for p in loaded)
    has_warp = any("d3d10warp" in p.lower() for p in loaded)
    ok_all = ok_px and ok_d12 and has_qcdx and not has_warp
    print(f"\n=== OVERALL RESULT: {'PASS (x64 Hardware GPU Active!)' if ok_all else 'FAIL'} ===")
    return ok_all


if __name__ == "__main__":
    check_process_arch()
    test_d3dkmt_umd()
    ok = test_dxgi_and_d3d()
    sys.exit(0 if ok else 1)
