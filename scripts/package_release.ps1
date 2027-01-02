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
  Base name of the built executable and runtime library (default: env contract tool name).
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\package_release.ps1 -Version 0.1.1
#>
param(
    [Parameter(Mandatory)][string]$Version,
    [string]$Arch = "sm_61,sm_75,sm_86,sm_120",
    [int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount - 2),
    [string]$ExeName = "",
    [switch]$SkipBuild
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root "build"
$toolEnvPy = Join-Path $PSScriptRoot "tool_env.py"
if (-not $PSBoundParameters.ContainsKey("ExeName") -or -not $ExeName) {
    $ExeName = ((& python $toolEnvPy tool-name) -join "").Trim()
}
$stem = $ExeName.Trim()
if ($stem -match '(?i)\.exe$') { $stem = $stem.Substring(0, $stem.Length - 4) }
if (-not $stem) { $stem = ((& python $toolEnvPy tool-name) -join "").Trim() }
$layoutJson = & python (Join-Path $PSScriptRoot "toolchain_paths.py") --layout --json --stem $stem
if ($LASTEXITCODE -ne 0 -or -not $layoutJson) { throw "toolchain_paths.py failed" }
$layout = ($layoutJson -join "`n") | ConvertFrom-Json

if (-not $SkipBuild) {
    # Build front/front_cpu first (HostOnly writes only a temporary host manifest), then
    # the full GPU build last so its final manifest hashes every role artifact including
    # the driver built by driver\build.ps1.
    & (Join-Path $root "cxx\build.ps1") -HostOnly -Stem $stem
    if ($LASTEXITCODE -ne 0) { throw "The CPU C++ front end was not built" }
    & (Join-Path $root "cxx\build.ps1") -Arch $Arch -Stem $stem
    if ($LASTEXITCODE -ne 0) { throw "The C++ front end was not built" }
    $env:NVCC_APPEND_FLAGS = "--threads $(($Arch -split ',').Count)" # the generations at the same time
    & (Join-Path $PSScriptRoot "build_windows.ps1") -Arch $Arch -Jobs $Jobs -Clean -ExeName $stem
    if ($LASTEXITCODE -ne 0) { throw "gpu2exe was not built" }
}
$programNames = @($layout.tool, $layout.rt_lib, $layout.front, $layout.front_cpu, $layout.driver)
$programs = @($programNames | ForEach-Object { Join-Path $build $_ })
foreach ($f in $programs) {
    if (-not (Test-Path $f)) { throw "Missing release artifact: $f" }
}
# The folders of this computer do not belong in a public file.
foreach ($f in $programs) {
    if ([Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($f)).IndexOf($env:USERPROFILE, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        throw "$f contains the path of your user folder"
    }
}
$manifestPath = Join-Path $build "build-manifest.json"
if (-not (Test-Path $manifestPath)) { throw "Missing build-manifest.json in build" }
$name = "$stem-$Version-windows-x64"
$out = Join-Path $build $name
$zip = "$out.zip"
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
if (Test-Path $zip) { Remove-Item $zip }
New-Item -ItemType Directory "$out\build", "$out\cxx", "$out\scripts" | Out-Null
Copy-Item $programs "$out\build"
Copy-Item $manifestPath "$out\build"
Copy-Item (Join-Path $root "LICENSE") $out
Copy-Item (Join-Path $root "cxx\cpp2exe.ps1") "$out\cxx"
foreach ($script in "compiler_driver.py", "toolchain_paths.py", "tool_env.py", "env_contract.json", "gpu_guard.py") {
    Copy-Item (Join-Path $root "scripts\$script") "$out\scripts"
}
Copy-Item -Recurse (Join-Path $root "include"), (Join-Path $root "mingw") $out
Copy-Item -Recurse (Join-Path $root "packaging\*") $out
Compress-Archive -Path $out -DestinationPath $zip -CompressionLevel Optimal
Remove-Item -Recurse -Force $out
Write-Host ("{0}: {1:N1} MB, SHA-256 {2}" -f $zip, ((Get-Item $zip).Length / 1MB), (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower())
