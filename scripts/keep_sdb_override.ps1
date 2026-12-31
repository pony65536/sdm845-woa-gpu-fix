<#
.SYNOPSIS
    Ensure AppCompatFlags\SdbUpdates\sysmain.sdb stays pointed at sysmain_nowarp.sdb
    AND ensure C:\Windows\AppPatch\sysmain.sdb does not contain the Adreno 630 x64 WARP
    blocklist entry (needed on Windows 11 26H2+, where dxgi.dll reads sysmain.sdb directly).
#>
$ErrorActionPreference = 'SilentlyContinue'

$stateRoot = 'C:\ProgramData\SDM845-X64-GPU-Fix'
$patchedSdb = Join-Path $env:SystemRoot 'AppPatch\sysmain_nowarp.sdb'
$sysmainSdb = Join-Path $env:SystemRoot 'AppPatch\sysmain.sdb'
$sdbUpdatesKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\SdbUpdates'

if (Test-Path $patchedSdb) {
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
}

if (Test-Path $sysmainSdb) {
    $bytes = [System.IO.File]::ReadAllBytes($sysmainSdb)
    $str = [System.Text.Encoding]::Unicode.GetString($bytes)
    $needleStr = 'DXG:PCI_VEN_4D4F4351&DEV_45373230'
    $replBytes = [System.Text.Encoding]::Unicode.GetBytes('DXG:PCI_VEN_4D4F4351&DEV_45373239')
    $patched = $false
    $searchFrom = 0
    while ($searchFrom -le ($str.Length - $needleStr.Length)) {
        $charIdx = $str.IndexOf($needleStr, $searchFrom, [System.StringComparison]::Ordinal)
        if ($charIdx -lt 0) { break }
        [Array]::Copy($replBytes, 0, $bytes, $charIdx * 2, $replBytes.Length)
        $patched = $true
        $searchFrom = $charIdx + $needleStr.Length
    }

    if ($patched) {
        if (-not (Test-Path $stateRoot)) {
            New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null
        }
        $origBak = Join-Path $stateRoot 'sysmain.orig.sdb'
        if (-not (Test-Path $origBak)) {
            Copy-Item -Path $sysmainSdb -Destination $origBak -Force
        }
        Copy-Item -Path $sysmainSdb -Destination (Join-Path $stateRoot 'sysmain.latest.orig.sdb') -Force

        $origSddl = (Get-Acl -Path $sysmainSdb).Sddl
        & takeown.exe /F $sysmainSdb /A | Out-Null
        & icacls.exe $sysmainSdb /grant 'Administrators:F' | Out-Null
        # Unlink C:\Windows\AppPatch\sysmain.sdb first so the WinSxS hardlink target stays untouched.
        Remove-Item -Path $sysmainSdb -Force
        [System.IO.File]::WriteAllBytes($sysmainSdb, $bytes)
        if ($origSddl) {
            $acl = Get-Acl -Path $sysmainSdb
            $acl.SetSecurityDescriptorSddlForm($origSddl)
            Set-Acl -Path $sysmainSdb -AclObject $acl
        }
    }
}
