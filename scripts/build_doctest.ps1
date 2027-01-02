<#
.SYNOPSIS
  Builds the doctest selftest executable (host-only, cl.exe).
#>
param(
    [string]$BuildDir = "build",
    [switch]$Force
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
& python (Join-Path $PSScriptRoot "gen_tool_env.py")
if ($LASTEXITCODE -ne 0) { throw "gen_tool_env.py failed" }
if ([IO.Path]::IsPathRooted($BuildDir)) { $buildDir = $BuildDir } else { $buildDir = Join-Path $root $BuildDir }
$objDir = Join-Path $buildDir "doctest_obj"
New-Item -ItemType Directory -Force $buildDir, $objDir | Out-Null

if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    foreach ($l in (cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul 2>&1 && set")) {
        $i = $l.IndexOf("=")
        if ($i -gt 0) { [Environment]::SetEnvironmentVariable($l.Substring(0, $i), $l.Substring($i + 1), "Process") }
    }
}

$src = Join-Path $root "driver"
$inc = @($src, (Join-Path $root "src"), (Join-Path $root "tests\doctest"), (Join-Path $root "tests\third_party"))
$flags = @("/nologo", "/Od", "/std:c++17", "/EHsc", "/bigobj", "/MD", "/utf-8", "/DUNICODE", "/D_UNICODE", "/W3")
foreach ($i in $inc) { $flags += "/I$i" }

$driverObjs = @("util.cpp", "options.cpp")
$objects = @()
foreach ($name in (@("util.cpp", "options.cpp", "depfile.cpp", "state.cpp", "obj_cache.cpp", "coff.cpp", "tool_env.cpp", "main.cpp", "test_driver_core.cpp", "test_driver_options.cpp", "test_driver_depfile.cpp", "test_driver_objcache.cpp", "test_coff.cpp", "test_tool_env.cpp"))) {
    $srcPath = Join-Path $root "tests\doctest\$name"
    if (-not (Test-Path $srcPath)) { $srcPath = Join-Path $src $name }
    $obj = Join-Path $objDir ($name + ".obj")
    & cl.exe @flags /c $srcPath /Fo$obj
    if ($LASTEXITCODE -ne 0) { throw "compile failed: $name" }
    $objects += $obj
}
$hostCoff = Join-Path $root "src\host_coff.cpp"
if (Test-Path $hostCoff) {
    $obj = Join-Path $objDir "host_coff.cpp.obj"
    & cl.exe @flags /c $hostCoff /Fo$obj
    if ($LASTEXITCODE -ne 0) { throw "compile failed: host_coff.cpp" }
    $objects += $obj
}
$out = Join-Path $buildDir "doctest.exe"
if (Test-Path $out) { Remove-Item $out }
& cl.exe /nologo /Fe$out @objects /link bcrypt.lib
if ($LASTEXITCODE -ne 0) { throw "link failed" }
Write-Host "Built $out"