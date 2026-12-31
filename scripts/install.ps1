#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Enable hardware GPU acceleration (DXGI / D3D11 / D3D12) for x64 and ARM64 applications
    on Qualcomm Snapdragon 845 / 850 (Adreno 630) Windows 11 ARM64 devices.

.DESCRIPTION
    Preserves the stable 23.18.9280.0 kernel driver (qcdxkm850.sys) while applying:
      1. Deploys ARM64X User-Mode Drivers (27.20.1680.0 / compiler DX15.03.13) to System32.
      2. Binds UserModeDriverNameX64 and (by default) ARM64 UserModeDriverName,
         InstalledDisplayDrivers, and GpuStatisticsDriverName to the unified ARM64X UMDs.
      3. Creates sysmain_nowarp.sdb in C:\Windows\AppPatch (removing Adreno 630 from
         Microsoft's x64-on-ARM64 System WARP blocklist), points SdbUpdates\sysmain.sdb
         at it, and (for Win11 26H2+ where dxgi.dll reads sysmain.sdb directly) unlinks
         the AppPatch\sysmain.sdb hardlink and writes a patched copy while keeping the
         WinSxS file and TrustedInstaller ACL intact.
      4. Registers scheduled task \SDM845-X64-GPU-Fix\KeepSdbOverride so Windows
         maintenance or cumulative updates never silently revert x64 rendering to WARP.
      5. Sets GraphicsDrivers\TdrDelay = 8 (DWord) to prevent premature 2s TDR GPU resets.

.PARAMETER UmdDir
    Directory containing the 4 ARM64X UMD DLLs (defaults to ..\umd relative to this script).

.PARAMETER SkipUmdCopy
    Skip copying UMD DLLs if they are already present in C:\Windows\System32.

.PARAMETER KeepLegacyArm64Umd
    Only configure UserModeDriverNameX64; leave ARM64 UserModeDriverName / DWM untouched.

.PARAMETER SkipTdrDelay
    Do not set HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\TdrDelay = 8.

.PARAMETER SkipKeepTask
    Do not register the \SDM845-X64-GPU-Fix\KeepSdbOverride persistence scheduled task.
#>
[CmdletBinding()]
param(
    [string]$UmdDir = '',
    [switch]$SkipUmdCopy,
    [switch]$KeepLegacyArm64Umd,
    [switch]$SkipTdrDelay,
    [switch]$SkipKeepTask
)

$ErrorActionPreference = 'Stop'
if (-not $UmdDir) {
    $UmdDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'umd'
}

function Test-Arm64XBinary {
    param([Parameter(Mandatory)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 0x100) { return $false }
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
                $chpePtr = [BitConverter]::ToUInt64($bytes, $lcOff + 0xC8)
                return ($chpePtr -ne 0)
            }
        }
    }
    return $false
}

function Invoke-PatchAdrenoWarpBlock {
    param([byte[]]$Bytes)
    $str = [System.Text.Encoding]::Unicode.GetString($Bytes)
    $needleStr = 'DXG:PCI_VEN_4D4F4351&DEV_45373230'
    $replBytes = [System.Text.Encoding]::Unicode.GetBytes('DXG:PCI_VEN_4D4F4351&DEV_45373239')
    $count = 0
    $searchFrom = 0
    while ($searchFrom -le ($str.Length - $needleStr.Length)) {
        $charIdx = $str.IndexOf($needleStr, $searchFrom, [System.StringComparison]::Ordinal)
        if ($charIdx -lt 0) { break }
        [Array]::Copy($replBytes, 0, $Bytes, $charIdx * 2, $replBytes.Length)
        $count++
        $searchFrom = $charIdx + $needleStr.Length
    }
    return $count
}

function Write-UnlinkedSystemSdb {
    param(
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][byte[]]$PatchedBytes,
        [string]$OrigSddl
    )
    if (-not $OrigSddl) {
        $OrigSddl = (Get-Acl -Path $TargetPath).Sddl
    }
    & takeown.exe /F $TargetPath /A | Out-Null
    & icacls.exe $TargetPath /grant 'Administrators:F' | Out-Null
    # Unlink before writing so the WinSxS hardlink target remains untouched for SFC/CBS.
    Remove-Item -Path $TargetPath -Force
    [System.IO.File]::WriteAllBytes($TargetPath, $PatchedBytes)
    if ($OrigSddl) {
        $acl = Get-Acl -Path $TargetPath
        $acl.SetSecurityDescriptorSddlForm($OrigSddl)
        Set-Acl -Path $TargetPath -AclObject $acl
    }
}

function Get-RegSnapshot {
    param($RegKey, [string]$Name)
    $exists = $RegKey.GetValueNames() -contains $Name
    [ordered]@{
        Exists = $exists
        Kind   = if ($exists) { $RegKey.GetValueKind($Name).ToString() } else { $null }
        Value  = if ($exists) { $RegKey.GetValue($Name) } else { $null }
    }
}

Write-Host '=== SDM845 / Adreno 630 Unified GPU Acceleration Installer ===' -ForegroundColor Cyan

if ($env:PROCESSOR_ARCHITECTURE -ne 'ARM64') {
    Write-Warning "Detected architecture '$env:PROCESSOR_ARCHITECTURE' (expected ARM64). Continuing anyway..."
}

# 1. Locate Adreno 630 display adapter registry key
$displayClassRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
$targetKey = Get-ChildItem $displayClassRoot -ErrorAction Stop |
    Where-Object { $_.PSChildName -match '^\d{4}$' } |
    Where-Object {
        $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        ($p.DriverDesc -match 'Adreno.*630') -or
        ($p.MatchingDeviceId -match '027E') -or
        (($p.UserModeDriverName -join ' ') -match 'qcdx.*850')
    } | Select-Object -First 1

if (-not $targetKey) {
    throw "Could not find Qualcomm Adreno 630 display adapter registry key under $displayClassRoot"
}

$regPath = $targetKey.PSPath
$rawClassPath = "HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\$($targetKey.PSChildName)"
$props = Get-ItemProperty $regPath
Write-Host "[1/6] Found Display Adapter key: $($targetKey.PSChildName) ($($props.DriverDesc), DriverVer=$($props.DriverVersion))"

# 2. Backup original registry keys & state (preserve first baseline for clean uninstall)
$stateRoot = 'C:\ProgramData\SDM845-X64-GPU-Fix'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupDir = Join-Path $stateRoot "backup-$stamp"
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

& reg.exe export $rawClassPath (Join-Path $backupDir 'display_class.reg') /y | Out-Null
$rawSdbUpdates = 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\SdbUpdates'
if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\SdbUpdates') {
    & reg.exe export $rawSdbUpdates (Join-Path $backupDir 'sdb_updates.reg') /y | Out-Null
}

$rk = Get-Item $regPath
$snapX64 = Get-RegSnapshot -RegKey $rk -Name 'UserModeDriverNameX64'
$snapArm64 = Get-RegSnapshot -RegKey $rk -Name 'UserModeDriverName'
$snapInst = Get-RegSnapshot -RegKey $rk -Name 'InstalledDisplayDrivers'
$snapStats = Get-RegSnapshot -RegKey $rk -Name 'GpuStatisticsDriverName'

$gfxKeyPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'
$gfxKey = Get-Item $gfxKeyPath
$snapTdr = Get-RegSnapshot -RegKey $gfxKey -Name 'TdrDelay'

$sdbUpdatesKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\SdbUpdates'
$origSdbVal = if (Test-Path $sdbUpdatesKey) {
    (Get-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -ErrorAction SilentlyContinue).'sysmain.sdb'
} else { $null }
$mergeTask = Get-ScheduledTask -TaskPath '\Microsoft\Windows\Application Experience\' -TaskName 'SdbinstMergeDbTask' -ErrorAction SilentlyContinue
$origMergeTaskState = if ($mergeTask) { $mergeTask.State.ToString() } else { $null }

$appPatchSysmain = Join-Path $env:SystemRoot 'AppPatch\sysmain.sdb'
$origSysmainSddl = if (Test-Path $appPatchSysmain) { (Get-Acl -Path $appPatchSysmain).Sddl } else { $null }

$manifest = [ordered]@{
    Timestamp            = $stamp
    DisplaySubKey        = $targetKey.PSChildName
    DriverDesc           = $props.DriverDesc
    DriverVersion        = $props.DriverVersion
    OriginalX64Exists    = $snapX64.Exists
    OriginalX64Kind      = $snapX64.Kind
    OriginalX64Value     = $snapX64.Value
    OriginalArm64        = $snapArm64
    OriginalInstalled    = $snapInst
    OriginalGpuStats     = $snapStats
    OriginalTdrDelay     = $snapTdr
    OriginalSdbValue     = $origSdbVal
    OriginalMergeTask    = $origMergeTaskState
    OriginalSysmainSddl  = $origSysmainSddl
    SdbPatchedFile       = 'C:\Windows\AppPatch\sysmain_nowarp.sdb'
}
$manifestJson = $manifest | ConvertTo-Json -Depth 5
Set-Content -Path (Join-Path $backupDir 'manifest.json') -Value $manifestJson -Encoding UTF8
Set-Content -Path (Join-Path $stateRoot 'latest-manifest.json') -Value $manifestJson -Encoding UTF8
$baselinePath = Join-Path $stateRoot 'baseline-manifest.json'
if (-not (Test-Path $baselinePath)) {
    Set-Content -Path $baselinePath -Value $manifestJson -Encoding UTF8
}
Write-Host "[2/6] Backup saved to: $backupDir"

# 3. Verify & copy the 4 ARM64X UMD binaries (27.20.1680.0 / DX15.03.13)
$expectedHashes = @{
    'qcdx11arm64xum850.dll'    = '24e036063cae3c0923ec1823fd86e0dbd6aca6ae209fcb4c8df7c13aa77057ed'
    'qcdx12arm64xum850.dll'    = 'f5f348c7252792003560a0e9756f688e0e8dd9341ebd7d809b85ea928d377fbd'
    'qcdxarm64xcompiler850.DLL'= '5d683c0cdd060ed999eae2258daa58b73f938c33e54d061219b5b8205d6db7c7'
    'qcdxsdarm64x.dll'         = '16e3a12e4565c818e5098f7ab87d2f371740ad0e1dde98e236a529461f6d8a63'
}
$requiredDlls = @(
    'qcdx11arm64xum850.dll',
    'qcdx12arm64xum850.dll',
    'qcdxarm64xcompiler850.DLL',
    'qcdxsdarm64x.dll'
)

$sys32 = Join-Path $env:SystemRoot 'System32'
if (-not $SkipUmdCopy) {
    if (-not (Test-Path $UmdDir)) {
        throw "UMD directory not found: $UmdDir. Download the UMD archive from GitHub Releases and extract into umd\, or pass -UmdDir / -SkipUmdCopy."
    }
    foreach ($dll in $requiredDlls) {
        $src = Join-Path $UmdDir $dll
        $dst = Join-Path $sys32 $dll
        if (-not (Test-Path $src)) {
            throw "Missing required ARM64X DLL: $src (extract release zip into $UmdDir)"
        }
        $hSrc = (Get-FileHash $src -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hSrc -ne $expectedHashes[$dll]) {
            throw "SHA256 mismatch for ${dll}: got $hSrc, expected $($expectedHashes[$dll])"
        }
        if (-not (Test-Arm64XBinary -Path $src)) {
            throw "File '$src' does not appear to be a valid ARM64X PE binary!"
        }
        $needCopy = $true
        if (Test-Path $dst) {
            $hDst = (Get-FileHash $dst -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($hSrc -eq $hDst) { $needCopy = $false }
        }
        if ($needCopy) {
            Copy-Item -Path $src -Destination $dst -Force
            Write-Host "  Copied $dll -> $dst"
        } else {
            Write-Host "  Already up-to-date: $dst"
        }
    }
} else {
    foreach ($dll in $requiredDlls) {
        $dst = Join-Path $sys32 $dll
        if (-not (Test-Path $dst)) {
            throw "-SkipUmdCopy was specified, but $dst does not exist."
        }
        if (-not (Test-Arm64XBinary -Path $dst)) {
            throw "Existing file '$dst' is not a valid ARM64X binary!"
        }
    }
}
Write-Host '[3/6] ARM64X UMD binaries verified in C:\Windows\System32'

# 4. Bind UserModeDriverNameX64 and (by default) ARM64 UMD keys
$umdArrayValue = [string[]]@(
    '<>',
    "$sys32\qcdx11arm64xum850.dll",
    "$sys32\qcdx11arm64xum850.dll",
    "$sys32\qcdx12arm64xum850.dll"
)
Remove-ItemProperty -Path $regPath -Name 'UserModeDriverNameX64' -ErrorAction SilentlyContinue
New-ItemProperty -Path $regPath -Name 'UserModeDriverNameX64' -PropertyType MultiString -Value $umdArrayValue -Force | Out-Null

if (-not $KeepLegacyArm64Umd) {
    Remove-ItemProperty -Path $regPath -Name 'UserModeDriverName' -ErrorAction SilentlyContinue
    New-ItemProperty -Path $regPath -Name 'UserModeDriverName' -PropertyType MultiString -Value $umdArrayValue -Force | Out-Null

    $installedDrivers = [string[]]@(
        'qcdx11arm64xum850',
        'qcdx11arm64xum850',
        'qcdx11arm64xum850',
        'qcdx12arm64xum850'
    )
    Remove-ItemProperty -Path $regPath -Name 'InstalledDisplayDrivers' -ErrorAction SilentlyContinue
    New-ItemProperty -Path $regPath -Name 'InstalledDisplayDrivers' -PropertyType MultiString -Value $installedDrivers -Force | Out-Null

    New-ItemProperty -Path $regPath -Name 'GpuStatisticsDriverName' -PropertyType String -Value "$sys32\qcdxsdarm64x.dll" -Force | Out-Null
    Write-Host '[4/6] Bound BOTH x64 and ARM64 display UMD keys to 27.20.1680.0 ARM64X'
} else {
    Write-Host '[4/6] Bound UserModeDriverNameX64 only (ARM64/DWM UMD keys left untouched)'
}

# 5. Configure TdrDelay & generate non-destructive sysmain_nowarp.sdb
if (-not $SkipTdrDelay) {
    New-ItemProperty -Path $gfxKeyPath -Name 'TdrDelay' -PropertyType DWord -Value 8 -Force | Out-Null
    Write-Host '  Set GraphicsDrivers\TdrDelay = 8'
}

$appPatchDir = Join-Path $env:SystemRoot 'AppPatch'
$srcSdb = Join-Path $appPatchDir 'sysmain.sdb'
if ($origSdbVal -and ($origSdbVal -ne 'sysmain_nowarp.sdb')) {
    $mergedCandidate = Join-Path $appPatchDir $origSdbVal
    if (Test-Path $mergedCandidate) {
        $srcSdb = $mergedCandidate
        Write-Host "  Using active merged SDB as base: $srcSdb"
    }
}
$dstSdb = Join-Path $appPatchDir 'sysmain_nowarp.sdb'
if (-not (Test-Path $srcSdb)) {
    throw "System compatibility database not found: $srcSdb"
}

$sdbBytes = [System.IO.File]::ReadAllBytes($srcSdb)
$hitCount = Invoke-PatchAdrenoWarpBlock -Bytes $sdbBytes

if ($hitCount -eq 0) {
    Write-Host '[5/6] Adreno 630 WARP blocklist entry is already absent from sysmain.sdb.'
} else {
    [System.IO.File]::WriteAllBytes($dstSdb, $sdbBytes)

    if (-not (Test-Path $sdbUpdatesKey)) {
        New-Item -Path $sdbUpdatesKey -Force | Out-Null
    }
    New-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -PropertyType String -Value 'sysmain_nowarp.sdb' -Force | Out-Null
    $mergeVer = (Get-ItemProperty -Path $sdbUpdatesKey -Name 'MergeVer' -ErrorAction SilentlyContinue).MergeVer
    if ($null -ne $mergeVer) {
        New-ItemProperty -Path $sdbUpdatesKey -Name 'MergeVer_sysmain.sdb' -PropertyType DWord -Value ([int]$mergeVer) -Force | Out-Null
    }

    if ($mergeTask -and $mergeTask.State -ne 'Disabled') {
        try {
            Disable-ScheduledTask -TaskPath '\Microsoft\Windows\Application Experience\' -TaskName 'SdbinstMergeDbTask' -ErrorAction Stop | Out-Null
            Write-Host '  Disabled scheduled task SdbinstMergeDbTask'
        } catch {
            Write-Host '  Note: SdbinstMergeDbTask is SYSTEM-protected (KeepSdbOverride task will guard SdbUpdates\sysmain.sdb).'
        }
    }
    Write-Host "[5/6] Patched $hitCount Adreno 630 WARP blocklist entry -> $dstSdb"
}

# Also patch C:\Windows\AppPatch\sysmain.sdb directly (Win11 26H2+ dxgi.dll reads sysmain.sdb
# without honoring SdbUpdates\sysmain.sdb). Unlink hardlink first to preserve WinSxS integrity.
if (Test-Path $appPatchSysmain) {
    $liveBytes = [System.IO.File]::ReadAllBytes($appPatchSysmain)
    $liveHits = Invoke-PatchAdrenoWarpBlock -Bytes $liveBytes
    if ($liveHits -gt 0) {
        $origSysmainBak = Join-Path $stateRoot 'sysmain.orig.sdb'
        if (-not (Test-Path $origSysmainBak)) {
            Copy-Item -Path $appPatchSysmain -Destination $origSysmainBak -Force
        }
        Copy-Item -Path $appPatchSysmain -Destination (Join-Path $stateRoot 'sysmain.latest.orig.sdb') -Force
        Write-UnlinkedSystemSdb -TargetPath $appPatchSysmain -PatchedBytes $liveBytes -OrigSddl $origSysmainSddl
        Write-Host "      Unlinked & patched $appPatchSysmain ($liveHits entry; WinSxS hardlink untouched)"
    } else {
        Write-Host "      $appPatchSysmain already clean (no Adreno 630 WARP blocklist entry)"
    }
}

# 6. Register scheduled task \SDM845-X64-GPU-Fix\KeepSdbOverride
if (-not $SkipKeepTask) {
    $keepSrc = Join-Path $PSScriptRoot 'keep_sdb_override.ps1'
    $keepDst = Join-Path $stateRoot 'keep_sdb_override.ps1'
    Copy-Item -Path $keepSrc -Destination $keepDst -Force

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$keepDst`""
    $trigBoot = New-ScheduledTaskTrigger -AtStartup
    $trigBoot.Delay = 'PT20S'
    $trigLogon = New-ScheduledTaskTrigger -AtLogOn
    $trigRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 2)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -Hidden -ExecutionTimeLimit (New-TimeSpan -Minutes 1)

    Register-ScheduledTask -TaskName 'KeepSdbOverride' -TaskPath '\SDM845-X64-GPU-Fix\' `
        -Action $action -Trigger @($trigBoot, $trigLogon, $trigRepeat) `
        -Principal $principal -Settings $settings -Force | Out-Null
    Write-Host '[6/6] Registered scheduled task \SDM845-X64-GPU-Fix\KeepSdbOverride'
} else {
    Write-Host '[6/6] Skipped KeepSdbOverride scheduled task (-SkipKeepTask)'
}

Write-Host "`nDone! Please REBOOT the device so dxgkrnl reloads the unified UMDs." -ForegroundColor Green
Write-Host "After reboot, run .\scripts\verify.ps1 to confirm x64 & ARM64 GPU acceleration." -ForegroundColor Yellow
