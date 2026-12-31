<#
.SYNOPSIS
    Verify SDM845 / Adreno 630 unified GPU acceleration configuration, KeepSdbOverride task,
    TdrDelay, and optionally run live x64 D3D11/D3D12 tests.

.PARAMETER PythonX64
    Optional path to an x64 python.exe to run tools\test_x64_gpu.py automatically.
#>
[CmdletBinding()]
param(
    [string]$PythonX64 = ''
)

$ErrorActionPreference = 'Continue'

function Test-Arm64XBinary {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $false }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $pe = [BitConverter]::ToInt32($bytes, 0x3C)
    $machine = [BitConverter]::ToUInt16($bytes, $pe + 4)
    $nsec = [BitConverter]::ToUInt16($bytes, $pe + 6)
    $optSz = [BitConverter]::ToUInt16($bytes, $pe + 20)
    $magic = [BitConverter]::ToUInt16($bytes, $pe + 24)
    if ($machine -ne 0xAA64 -or $magic -ne 0x020B) { return $false }
    $lcRva = [BitConverter]::ToUInt32($bytes, $pe + 24 + 112 + 10 * 8)
    if ($lcRva -eq 0) { return $false }
    $secOff = $pe + 24 + $optSz
    for ($i = 0; $i -lt $nsec; $i++) {
        $s = $secOff + $i * 40
        $vs = [BitConverter]::ToUInt32($bytes, $s + 8)
        $vr = [BitConverter]::ToUInt32($bytes, $s + 12)
        $rs = [BitConverter]::ToUInt32($bytes, $s + 16)
        $ro = [BitConverter]::ToUInt32($bytes, $s + 20)
        if ($lcRva -ge $vr -and $lcRva -lt ($vr + [Math]::Max($vs, $rs))) {
            $lcOff = $ro + ($lcRva - $vr)
            $lcSz = [BitConverter]::ToUInt32($bytes, $lcOff)
            if ($lcSz -ge 0xD0) {
                return ([BitConverter]::ToUInt64($bytes, $lcOff + 0xC8) -ne 0)
            }
        }
    }
    return $false
}

Write-Host '=== 1. Display Adapter Status ===' -ForegroundColor Cyan
Get-CimInstance Win32_VideoController |
    Select-Object Name, DriverVersion, Status, PNPDeviceID |
    Format-List

Write-Host '=== 2. ARM64X UMD Binaries in C:\Windows\System32 ===' -ForegroundColor Cyan
$sys32 = Join-Path $env:SystemRoot 'System32'
foreach ($dll in @('qcdx11arm64xum850.dll','qcdx12arm64xum850.dll','qcdxarm64xcompiler850.DLL','qcdxsdarm64x.dll')) {
    $p = Join-Path $sys32 $dll
    if (Test-Path $p) {
        $fi = Get-Item $p
        $isX = Test-Arm64XBinary -Path $p
        Write-Host ("  [OK]   {0,-28} Ver={1,-16} ARM64X={2}" -f $dll, $fi.VersionInfo.FileVersion, $isX)
    } else {
        Write-Host "  [MISS] $p" -ForegroundColor Red
    }
}

Write-Host "`n=== 3. Display Class Registry Bindings & TdrDelay ===" -ForegroundColor Cyan
$displayClassRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
$targetKey = Get-ChildItem $displayClassRoot -ErrorAction SilentlyContinue |
    Where-Object { $_.PSChildName -match '^\d{4}$' } |
    Where-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DriverDesc -match 'Adreno.*630' } |
    Select-Object -First 1

if ($targetKey) {
    $rk = Get-Item $targetKey.PSPath
    foreach ($name in @('UserModeDriverName', 'UserModeDriverNameX64', 'InstalledDisplayDrivers', 'GpuStatisticsDriverName')) {
        if ($rk.GetValueNames() -contains $name) {
            $kind = $rk.GetValueKind($name)
            $val = ($rk.GetValue($name) -join ' | ')
            Write-Host "  $name [$kind] = $val"
        } else {
            Write-Host "  $name = <MISSING>" -ForegroundColor Red
        }
    }
} else {
    Write-Host '  [FAIL] Adreno 630 registry key not found.' -ForegroundColor Red
}

$tdr = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name 'TdrDelay' -ErrorAction SilentlyContinue).TdrDelay
Write-Host ("  GraphicsDrivers\TdrDelay    = {0}" -f $(if ($null -ne $tdr) { $tdr } else { '<default 2s>' }))

Write-Host "`n=== 4. Live DWM Loaded Qualcomm UMD Modules ===" -ForegroundColor Cyan
try {
    $dwm = Get-Process dwm -ErrorAction Stop | Select-Object -First 1
    $mods = $dwm.Modules | Where-Object { $_.ModuleName -like 'qcdx*' }
    if ($mods) {
        foreach ($m in $mods) {
            Write-Host ("  [OK]   {0,-28} Ver={1}" -f $m.ModuleName, $m.FileVersionInfo.FileVersion)
        }
    } else {
        Write-Host '  [INFO] No qcdx* module visible in dwm.exe (run elevated or check driver status).' -ForegroundColor Yellow
    }
} catch {
    Write-Host '  [INFO] Inspecting dwm.exe modules requires an elevated PowerShell prompt.' -ForegroundColor Yellow
}

Write-Host "`n=== 5. AppCompat SdbUpdates, sysmain.sdb (26H2+) & Persistence Task ===" -ForegroundColor Cyan
$sdbUpdatesKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\SdbUpdates'
$override = (Get-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -ErrorAction SilentlyContinue).'sysmain.sdb'
if ($override -eq 'sysmain_nowarp.sdb') {
    Write-Host "  [OK]   SdbUpdates\sysmain.sdb = '$override'"
} else {
    Write-Host "  [WARN] SdbUpdates\sysmain.sdb = '$override' (expected 'sysmain_nowarp.sdb')" -ForegroundColor Yellow
}

$keepTask = Get-ScheduledTask -TaskPath '\SDM845-X64-GPU-Fix\' -TaskName 'KeepSdbOverride' -ErrorAction SilentlyContinue
if ($keepTask) {
    $keepInfo = $keepTask | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
    Write-Host "  [OK]   KeepSdbOverride Task   = $($keepTask.State) (LastResult=$($keepInfo.LastTaskResult))"
} else {
    Write-Host '  [WARN] KeepSdbOverride Task   = <NOT INSTALLED>' -ForegroundColor Yellow
}

foreach ($sdbInfo in @(
    @{ Label = 'Patched sysmain_nowarp       '; Path = (Join-Path $env:SystemRoot 'AppPatch\sysmain_nowarp.sdb'); Required = $true },
    @{ Label = 'Active AppPatch\sysmain.sdb  '; Path = (Join-Path $env:SystemRoot 'AppPatch\sysmain.sdb'); Required = $true }
)) {
    if (Test-Path $sdbInfo.Path) {
        $raw = [System.IO.File]::ReadAllBytes($sdbInfo.Path)
        $str = [System.Text.Encoding]::Unicode.GetString($raw)
        $stillBlocked = $str.IndexOf('DXG:PCI_VEN_4D4F4351&DEV_45373230', [System.StringComparison]::Ordinal) -ge 0
        if ($stillBlocked) {
            Write-Host ("  [FAIL] {0} = Present ({1} bytes) -> STILL CONTAINS Adreno 630 WARP block!" -f $sdbInfo.Label, $raw.Length) -ForegroundColor Red
        } else {
            Write-Host ("  [OK]   {0} = Present ({1} bytes) -> CLEAN (Adreno 630 unblocked)" -f $sdbInfo.Label, $raw.Length)
        }
    } else {
        Write-Host ("  [MISS] {0} = MISSING" -f $sdbInfo.Label) -ForegroundColor Red
    }
}

# 6. Optionally run x64 live GPU verification test
$testPy = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\test_x64_gpu.py'
if (-not $PythonX64) {
    $cand = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source
    if ($cand -and (Test-Path $cand)) {
        $b = [System.IO.File]::ReadAllBytes($cand)
        $m = [BitConverter]::ToUInt16($b, [BitConverter]::ToInt32($b, 0x3C) + 4)
        if ($m -eq 0x8664) { $PythonX64 = $cand }
    }
}

if ($PythonX64 -and (Test-Path $PythonX64) -and (Test-Path $testPy)) {
    Write-Host "`n=== 6. Live x64 DXGI / D3D11 / D3D12 Hardware Test ===" -ForegroundColor Cyan
    & $PythonX64 $testPy
    exit $LASTEXITCODE
} else {
    Write-Host "`n[Tip] To run live x64 D3D11/D3D12 verification, pass an x64 python.exe:" -ForegroundColor Yellow
    Write-Host "      .\scripts\verify.ps1 -PythonX64 C:\path\to\x64\python.exe"
}
