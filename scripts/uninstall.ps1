#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Revert all SDM845 / Adreno 630 GPU changes back to the pre-install baseline.

.PARAMETER RemoveUmdFiles
    Also delete the 4 ARM64X UMD DLLs from C:\Windows\System32.
    By default this is off in case another driver package references them.

.PARAMETER KeepSdbOnly
    Only remove the KeepSdbOverride scheduled task and SdbUpdates\sysmain.sdb override,
    leaving Display registry UMD bindings and TdrDelay intact.
#>
[CmdletBinding()]
param(
    [switch]$RemoveUmdFiles,
    [switch]$KeepSdbOnly
)

$ErrorActionPreference = 'Stop'

function Restore-RegSnapshot {
    param(
        [string]$RegPath,
        [string]$Name,
        $Snap
    )
    Remove-ItemProperty -Path $RegPath -Name $Name -ErrorAction SilentlyContinue
    if ($Snap -and $Snap.Exists) {
        $kind = if ($Snap.Kind) { $Snap.Kind } else { 'String' }
        $val = if ($null -eq $Snap.Value) { '' } else { $Snap.Value }
        if ($kind -eq 'MultiString' -and $val -isnot [array]) { $val = [string[]]@([string]$val) }
        New-ItemProperty -Path $RegPath -Name $Name -PropertyType $kind -Value $val -Force | Out-Null
        return "restored ($kind)"
    }
    return 'removed (did not exist originally)'
}

Write-Host '=== SDM845 / Adreno 630 GPU Fix Uninstaller ===' -ForegroundColor Cyan

# 1. Remove KeepSdbOverride task
Unregister-ScheduledTask -TaskName 'KeepSdbOverride' -TaskPath '\SDM845-X64-GPU-Fix\' -Confirm:$false -ErrorAction SilentlyContinue
Write-Host '[1/4] Removed scheduled task \SDM845-X64-GPU-Fix\KeepSdbOverride (if present)'

# 2. Restore SdbUpdates override, delete patched sysmain_nowarp.sdb, and re-enable SdbinstMergeDbTask
$stateRoot = 'C:\ProgramData\SDM845-X64-GPU-Fix'
$baselinePath = Join-Path $stateRoot 'baseline-manifest.json'
$latestPath = Join-Path $stateRoot 'latest-manifest.json'
$manifestFile = if (Test-Path $baselinePath) { $baselinePath } elseif (Test-Path $latestPath) { $latestPath } else { $null }
$m = if ($manifestFile) { Get-Content $manifestFile -Raw | ConvertFrom-Json } else { $null }

$sdbUpdatesKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\SdbUpdates'
if (Test-Path $sdbUpdatesKey) {
    $curSdb = (Get-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -ErrorAction SilentlyContinue).'sysmain.sdb'
    if ($curSdb -eq 'sysmain_nowarp.sdb') {
        if ($m -and $m.PSObject.Properties['OriginalSdbValue'] -and $m.OriginalSdbValue -and ($m.OriginalSdbValue -ne 'sysmain_nowarp.sdb') -and (Test-Path (Join-Path $env:SystemRoot "AppPatch\$($m.OriginalSdbValue)"))) {
            New-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -PropertyType String -Value $m.OriginalSdbValue -Force | Out-Null
            Write-Host "[2/4] Restored SdbUpdates\sysmain.sdb -> $($m.OriginalSdbValue)"
        } else {
            Remove-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -Force
            Write-Host '[2/4] Removed SdbUpdates\sysmain.sdb override'
        }
    } else {
        Write-Host "[2/4] SdbUpdates\sysmain.sdb is '$curSdb' (not sysmain_nowarp.sdb), leaving untouched"
    }
}

$dstSdb = Join-Path $env:SystemRoot 'AppPatch\sysmain_nowarp.sdb'
if (-not $KeepSdbOnly -and (Test-Path $dstSdb)) {
    Remove-Item -Path $dstSdb -Force
    Write-Host "      Deleted $dstSdb"
}

$liveSysmain = Join-Path $env:SystemRoot 'AppPatch\sysmain.sdb'
$origSysmainBak = Join-Path $stateRoot 'sysmain.orig.sdb'
if (-not (Test-Path $origSysmainBak)) {
    $origSysmainBak = Join-Path $stateRoot 'sysmain.latest.orig.sdb'
}
if (-not $KeepSdbOnly -and (Test-Path $origSysmainBak) -and (Test-Path $liveSysmain)) {
    $curSddl = if ($m -and $m.PSObject.Properties['OriginalSysmainSddl'] -and $m.OriginalSysmainSddl) { $m.OriginalSysmainSddl } else { (Get-Acl -Path $liveSysmain).Sddl }
    & takeown.exe /F $liveSysmain /A | Out-Null
    & icacls.exe $liveSysmain /grant 'Administrators:F' | Out-Null
    Remove-Item -Path $liveSysmain -Force
    Copy-Item -Path $origSysmainBak -Destination $liveSysmain -Force
    if ($curSddl) {
        $acl = Get-Acl -Path $liveSysmain
        $acl.SetSecurityDescriptorSddlForm($curSddl)
        Set-Acl -Path $liveSysmain -AclObject $acl
    }
    Write-Host "      Restored $liveSysmain from $origSysmainBak"
}

$mergeTask = Get-ScheduledTask -TaskPath '\Microsoft\Windows\Application Experience\' -TaskName 'SdbinstMergeDbTask' -ErrorAction SilentlyContinue
if ($mergeTask -and $mergeTask.State -eq 'Disabled') {
    if (-not $m -or -not $m.PSObject.Properties['OriginalMergeTask'] -or $m.OriginalMergeTask -ne 'Disabled') {
        try {
            Enable-ScheduledTask -TaskPath '\Microsoft\Windows\Application Experience\' -TaskName 'SdbinstMergeDbTask' -ErrorAction Stop | Out-Null
            Write-Host '      Re-enabled scheduled task SdbinstMergeDbTask'
        } catch {
            Write-Host '      Note: SdbinstMergeDbTask could not be modified (SYSTEM-protected).'
        }
    }
}

if ($KeepSdbOnly) {
    Write-Host '[3/4] Skipped registry/UMD rollback (-KeepSdbOnly)'
    Write-Host "`nDone. Reboot to apply SDB rollback." -ForegroundColor Green
    exit 0
}

# 3. Restore Display adapter UMD registry bindings & TdrDelay from baseline manifest
$displayClassRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
if ($m) {
    $regPath = Join-Path $displayClassRoot $m.DisplaySubKey
    if (Test-Path $regPath) {
        $x64Snap = [pscustomobject]@{
            Exists = $m.OriginalX64Exists
            Kind   = $m.OriginalX64Kind
            Value  = $m.OriginalX64Value
        }
        Write-Host ("[3/4] Display {0}:" -f $m.DisplaySubKey)
        Write-Host ("      UserModeDriverNameX64   : {0}" -f (Restore-RegSnapshot -RegPath $regPath -Name 'UserModeDriverNameX64' -Snap $x64Snap))
        if ($m.PSObject.Properties['OriginalArm64']) {
            Write-Host ("      UserModeDriverName      : {0}" -f (Restore-RegSnapshot -RegPath $regPath -Name 'UserModeDriverName' -Snap $m.OriginalArm64))
        }
        if ($m.PSObject.Properties['OriginalInstalled']) {
            Write-Host ("      InstalledDisplayDrivers : {0}" -f (Restore-RegSnapshot -RegPath $regPath -Name 'InstalledDisplayDrivers' -Snap $m.OriginalInstalled))
        }
        if ($m.PSObject.Properties['OriginalGpuStats']) {
            Write-Host ("      GpuStatisticsDriverName : {0}" -f (Restore-RegSnapshot -RegPath $regPath -Name 'GpuStatisticsDriverName' -Snap $m.OriginalGpuStats))
        }
    }
    if ($m.PSObject.Properties['OriginalTdrDelay']) {
        $gfxKeyPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'
        Write-Host ("      GraphicsDrivers\TdrDelay: {0}" -f (Restore-RegSnapshot -RegPath $gfxKeyPath -Name 'TdrDelay' -Snap $m.OriginalTdrDelay))
    }
} else {
    $targetKey = Get-ChildItem $displayClassRoot -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -match '^\d{4}$' } |
        Where-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DriverDesc -match 'Adreno.*630' } |
        Select-Object -First 1
    if ($targetKey) {
        Remove-ItemProperty -Path $targetKey.PSPath -Name 'UserModeDriverNameX64' -ErrorAction SilentlyContinue
        Write-Host "[3/4] No backup manifest found; removed UserModeDriverNameX64 from $($targetKey.PSChildName)"
    } else {
        Write-Warning '[3/4] Could not find Adreno 630 display registry key.'
    }
}

# 4. Optionally remove ARM64X UMD DLLs from System32
if ($RemoveUmdFiles) {
    $sys32 = Join-Path $env:SystemRoot 'System32'
    foreach ($dll in @('qcdx11arm64xum850.dll','qcdx12arm64xum850.dll','qcdxarm64xcompiler850.DLL','qcdxsdarm64x.dll')) {
        $p = Join-Path $sys32 $dll
        if (Test-Path $p) {
            Remove-Item -Path $p -Force
            Write-Host "      Removed $p"
        }
    }
    Write-Host '[4/4] Removed ARM64X UMD DLLs from System32'
} else {
    Write-Host '[4/4] Kept ARM64X UMD DLLs in System32 (pass -RemoveUmdFiles to delete them)'
}

Write-Host "`nRollback complete. Please REBOOT the device for dxgkrnl to reload." -ForegroundColor Green
