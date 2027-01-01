<#
.SYNOPSIS
  Packs gpu2exe into a zip that works without the CUDA Toolkit.
.DESCRIPTION
  Builds everything for several generations of graphics cards first, which takes much longer than a normal build:
  sm_61 is for GTX 10 cards, sm_75 for RTX 20 and GTX 16, sm_86 for RTX 30 and 40, sm_120 for RTX 50. The zip has the same folders as the
  repository, so all commands in the README work in it. Output: build\gpu2exe-<Version>-windows-x64.zip
.PARAMETER SkipBuild
  Packs what is in build now, for example after running the tests on it.
.PARAMETER ExeName
  Base name of the built executable and runtime library (default: gpu2exe, which packs
  build\gpu2exe.exe and build\gpu2exe_rt.lib).
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\package_release.ps1 -Version 0.1.1
#>
param(
    [Parameter(Mandatory)][string]$Version,
    [string]$Arch = "sm_61,sm_75,sm_86,sm_120",
    [int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount - 2),
    [string]$ExeName = "gpu2exe",
    [switch]$SkipBuild
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root "build"
if (-not $SkipBuild) {
    $env:NVCC_APPEND_FLAGS = "--threads $(($Arch -split ',').Count)" # the generations at the same time
    & (Join-Path $PSScriptRoot "build_windows.ps1") -Arch $Arch -Jobs $Jobs -Clean -ExeName $ExeName
    & (Join-Path $root "cxx\build.ps1") -Arch $Arch
    if ($LASTEXITCODE -ne 0) { throw "The C++ front end was not built" }
}
$programs = "$ExeName.exe", "${ExeName}_rt.lib", "front.exe" | ForEach-Object { Join-Path $build $_ }
# The folders of this computer do not belong in a public file.
foreach ($f in $programs) {
    if ([Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($f)).IndexOf($env:USERPROFILE, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "$f contains the path of your user folder"
    }
}
$name = "$ExeName-$Version-windows-x64"
$out = Join-Path $build $name
$zip = "$out.zip"
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
if (Test-Path $zip) { Remove-Item $zip }
New-Item -ItemType Directory "$out\build", "$out\cxx" | Out-Null
Copy-Item $programs "$out\build"
Copy-Item (Join-Path $root "LICENSE") $out
Copy-Item (Join-Path $root "cxx\cpp2exe.ps1") "$out\cxx"
Copy-Item -Recurse (Join-Path $root "include"), (Join-Path $root "mingw") $out
Copy-Item -Recurse (Join-Path $root "packaging\*") $out
Compress-Archive -Path $out -DestinationPath $zip -CompressionLevel Optimal
Remove-Item -Recurse -Force $out
Write-Host ("{0}: {1:N1} MB, SHA-256 {2}" -f $zip, ((Get-Item $zip).Length / 1MB), (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower())
