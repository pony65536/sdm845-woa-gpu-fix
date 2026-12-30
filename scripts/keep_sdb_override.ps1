<#
.SYNOPSIS
    Ensure AppCompatFlags\SdbUpdates\sysmain.sdb stays pointed at sysmain_nowarp.sdb.
    Prevents Windows scheduled maintenance (SdbinstMergeDbTask) from silently restoring
    the Adreno 630 x64 WARP blocklist.
#>
$ErrorActionPreference = 'SilentlyContinue'

$patchedSdb = Join-Path $env:SystemRoot 'AppPatch\sysmain_nowarp.sdb'
$sdbUpdatesKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\SdbUpdates'

if (-not (Test-Path $patchedSdb)) {
    exit 0
}

if (-not (Test-Path $sdbUpdatesKey)) {
    New-Item -Path $sdbUpdatesKey -Force | Out-Null
}

$cur = (Get-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -ErrorAction SilentlyContinue).'sysmain.sdb'
if ($cur -ne 'sysmain_nowarp.sdb') {
    New-ItemProperty -Path $sdbUpdatesKey -Name 'sysmain.sdb' -PropertyType String -Value 'sysmain_nowarp.sdb' -Force | Out-Null
    $mergeVer = (Get-ItemProperty -Path $sdbUpdatesKey -Name 'MergeVer' -ErrorAction SilentlyContinue).MergeVer
    if ($null -ne $mergeVer) {
        New-ItemProperty -Path $sdbUpdatesKey -Name 'MergeVer_sysmain.sdb' -PropertyType DWord -Value ([int]$mergeVer) -Force | Out-Null
    }
}
