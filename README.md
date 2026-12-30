# SDM845 / Adreno 630 Windows 11 ARM64 GPU 完整修复包

针对高通 **骁龙 845 / 850（Adreno 630）** 在 Windows 11 ARM64 下保留稳定 `23.18.9280.0` 内核驱动（`qcdxkm850.sys`）的同时，解决 x64 与 ARM64 图形硬件加速问题的开箱即用补丁包。

> 📌 **自主打包、不依赖上游跑路**：除完整致谢上游方法与 MIT 脚本外，本仓库在 **GitHub Releases** 直接附带已通过 `umd/SHA256SUMS.txt` 校验的 `sdm845-woa-gpu-fix-umd-27.20.1680.0.zip`，即使上游仓库日后下线或删库，仍可一键完整复现。

---

## 解决了什么问题

| 问题 | 修复措施 | 效果 |
|---|---|---|
| Win11 ARM64 的 `sysmain.sdb` 将 Adreno 630 列入 x64 WARP 黑名单，且系统维护任务会定时重置 `SdbUpdates` | 生成无损副本 `C:\Windows\AppPatch\sysmain_nowarp.sdb` 移除拦截，注册 `\SDM845-X64-GPU-Fix\KeepSdbOverride` 定时守护任务 | x64 游戏/应用稳定走 Adreno 630 硬件渲染（D3D11 / D3D12），不再退化成纯 CPU 软件 WARP |
| 保留 `23.18` 稳定内核同时只替换旧 UMD 或只改 x64，容易造成版本混用，且重着色器触发 Win 默认 2 秒 TDR 重置 | 默认同步统一 ARM64 与 x64 UMD 至 **`27.20.1680.0` ARM64X**（编译器 `DX15.03.13`），并设置 `GraphicsDrivers\TdrDelay = 8` | DWM、ARM64 与 x64 进程共用统一 `27.20.1680.0` 用户态驱动，复杂着色器不再 2 秒 TDR 黑屏重启 |

---

## 安装步骤

1. 从本仓库 **Releases** 下载 `sdm845-woa-gpu-fix-umd-27.20.1680.0.zip`，解压后将 4 个 DLL 放入本仓库 `umd\` 目录：
   - `qcdx11arm64xum850.dll` (`27.20.1680.0000`)
   - `qcdx12arm64xum850.dll` (`27.20.1680.0000`)
   - `qcdxarm64xcompiler850.DLL` (`DX15.03.13`)
   - `qcdxsdarm64x.dll` (`27.20.1680.0000`)
2. 在手机 **管理员 PowerShell** 进入仓库目录执行：
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
   ```
   *(可选参数：`-KeepLegacyArm64Umd` 仅修改 x64 路径；`-SkipTdrDelay` 不改 `TdrDelay`；`-SkipKeepTask` 不创建守护任务。)*
3. **重启手机**，使 `dxgkrnl` 重新加载统一用户态驱动。

---

## 验证与回滚

```powershell
# 验证 UMD 绑定、DWM 实际加载版本、SdbUpdates 与 KeepSdbOverride 状态（可加 -PythonX64 跑实机 D3D11/D3D12 测试）
powershell -ExecutionPolicy Bypass -File .\scripts\verify.ps1

# 完整一键回滚（从安装前自动保存的 baseline-manifest.json 还原全部注册表与 SDB，并移除守护任务）
powershell -ExecutionPolicy Bypass -File .\scripts\uninstall.ps1
```

---

## Adreno 630 实机常用引擎启动参数速查

Adreno 630（DX12 特性支持有限，部分老游戏 D3D12 / Vulkan 易崩溃）实机验证有效的启动参数：

| 引擎 / 游戏场景 | 推荐参数或后端 | 说明 |
|---|---|---|
| Godot 4 /《杀戮尖塔 2》 | `--rendering-driver d3d12` 或兼容模式 `--rendering-driver opengl3` | 优先 `--rendering-driver d3d12`；遇到驱动特性报错可退回 `opengl3` |
| Unity 游戏（如《纪念碑谷 3》） | `-force-d3d11` | 部分 Unity 新版默认 D3D12 无法创建 Adreno 630 管线，强制 D3D11 可稳定进游戏 |
| 通用 Flash / Ruffle 网页或本地 SWF | 优先尝试 Ruffle 桌面版或 `--graphics dx11` / `--graphics gl` | 避开浏览器嵌套兼容层，硬件帧率明显更高 |

---

## 致谢与许可

- 本仓库安装逻辑、WARP 黑名单绕过方案及 `tools/test_x64_gpu.py` 源自并致谢 **[MingShi350/SDM845-WoA-x64-GPU-Fix](https://github.com/MingShi350/SDM845-WoA-x64-GPU-Fix)**（MIT License）。
- `27.20.1680.0` ARM64X UMD 二进制来源于 **[edk2-porting/WOA-Drivers](https://github.com/edk2-porting/WOA-Drivers/releases/tag/2210.1-fix)**（`qcdx850`），其著作权归 Qualcomm Incorporated 所有（详见 `LICENSE` 中的 Third-Party Binary Notice）。
