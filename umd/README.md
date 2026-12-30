# ARM64X User-Mode Driver (UMD) Binaries

本目录存放 x64 进程调用 Adreno 630 所需的 4 个高通 ARM64X 用户态图形驱动文件（来自 `edk2-porting/WOA-Drivers` `2210.1-fix` / Qualcomm Snapdragon 850-8cx BSP `27.20.1680.0000`）：

| 文件名 | 版本 | 大小 (Bytes) | 架构 | 用途 |
|---|---|---|---|---|
| `qcdx11arm64xum850.dll` | `27.20.1680.0000` | `6,621,528` | ARM64X (`0xAA64` + CHPE/ARM64EC) | Direct3D 10/11 用户态驱动 |
| `qcdx12arm64xum850.dll` | `27.20.1680.0000` | `14,686,152` | ARM64X (`0xAA64` + CHPE/ARM64EC) | Direct3D 12 用户态驱动 |
| `qcdxarm64xcompiler850.DLL` | `DX15.03.13` | `24,445,424` | ARM64X (`0xAA64` + CHPE/ARM64EC) | Adreno 着色器编译器 |
| `qcdxsdarm64x.dll` | `27.20.1680.0000` | `5,326,640` | ARM64X (`0xAA64` + CHPE/ARM64EC) | GPU 统计支持库 |

## 校验方式

在 PowerShell 中核对 `SHA256SUMS.txt`：

```powershell
Get-Content .\SHA256SUMS.txt | ForEach-Object {
    $expected, $file = $_ -split '\s+', 2
    $actual = (Get-FileHash $file -Algorithm SHA256).Hash.ToLower()
    "{0}  {1}" -f $(if ($actual -eq $expected) { "[OK]  " } else { "[FAIL]" }), $file
}
```

## 自行提取方式（若未随仓库打包二进制）

如果发布到 GitHub 时选择通过 `.gitignore` 排除 `umd/*.dll`（或改放到 GitHub Releases 附件中），用户也可自行从 [`edk2-porting/WOA-Drivers` Release `2210.1-fix`](https://github.com/edk2-porting/WOA-Drivers/releases/tag/2210.1-fix) 的 `qcdx850` 驱动包中提取上述 4 个文件并放入本目录，再用 `SHA256SUMS.txt` 校验。
