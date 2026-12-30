<#
.SYNOPSIS
  Builds gpu2exe for several generations of graphics cards and packs it into a zip that works without the CUDA Toolkit.
.DESCRIPTION
  Output: build\release\gpu2exe-<Version>-windows-x64.zip. Takes much longer than a normal build.
  sm_75 is for RTX 20 and GTX 16 cards, sm_86 for RTX 30 and 40, sm_120 for RTX 50.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\package_release.ps1 -Version 0.1.0
#>
param(
    [Parameter(Mandatory)][string]$Version,
    [string]$Arch = "sm_75,sm_86,sm_120",
    [int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount - 2),
    [switch]$SkipBuild
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$work = Join-Path $root "build\release"
$name = "gpu2exe-$Version-windows-x64"
$out = Join-Path $work $name
New-Item -ItemType Directory -Force $work | Out-Null
# The program expects its headers next to itself or one folder up.
foreach ($d in "include", "mingw") {
    if (Test-Path "$work\$d") { Remove-Item -Recurse -Force "$work\$d" }
    Copy-Item -Recurse (Join-Path $root $d) "$work\$d"
}
if (-not $SkipBuild) { & (Join-Path $PSScriptRoot "build_windows.ps1") -Arch $Arch -Jobs $Jobs -BuildDir "build\release" }

if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory $out | Out-Null
Copy-Item "$work\gpu2exe.exe", "$work\gpu2exe_rt.lib", (Join-Path $root "LICENSE") $out
Copy-Item -Recurse "$work\include", "$work\mingw" $out
Copy-Item -Recurse (Join-Path $root "packaging\*") $out
$zip = "$out.zip"
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path $out -DestinationPath $zip -CompressionLevel Optimal
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
Write-Host ("{0}: {1:N1} MB, SHA-256 {2}" -f $zip, ((Get-Item $zip).Length / 1MB), $hash)
