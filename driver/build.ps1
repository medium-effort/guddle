<#
.SYNOPSIS
  Builds the native host-only compiler driver (build\gpu2exe_driver.exe) and its
  parity selftest helper (build\gpu2exe_driver_selftest.exe) with cl.exe only.
.DESCRIPTION
  No nvcc or GPU is needed. Objects go to build\driver_obj. Mirrors the vcvars
  bootstrap used by cxx\build.ps1 -HostOnly.
#>
param()
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$buildDir = Join-Path $root "build"
$objDir = Join-Path $buildDir "driver_obj"

if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue) -or -not $env:INCLUDE) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) { Write-Output "ERROR: Visual Studio build tools not found" -ForegroundColor Red; exit 1 }
    foreach ($l in (cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul 2>&1 && set")) {
        $i = $l.IndexOf("=")
        if ($i -gt 0) { [Environment]::SetEnvironmentVariable($l.Substring(0, $i), $l.Substring($i + 1), "Process") }
    }
}

New-Item -ItemType Directory -Force $buildDir | Out-Null
New-Item -ItemType Directory -Force $objDir | Out-Null

$coreSources = @("util.cpp", "options.cpp", "pch.cpp", "process.cpp", "state.cpp", "coff.cpp", "compile.cpp", "obj_cache.cpp", "parallel.cpp")
$commonFlags = @("/nologo", "/O2", "/std:c++17", "/EHsc", "/utf-8", "/DUNICODE", "/D_UNICODE", "/W3", "/c")
$objects = @{}

function Invoke-DriverObjectCompile([string[]]$names) {
    foreach ($name in $names) {
        $src = Join-Path $PSScriptRoot $name
        $obj = Join-Path $objDir ($name + ".obj")
        & cl.exe @commonFlags "$src" "/Fo$obj"
        if ($LASTEXITCODE -ne 0) { Write-Output "ERROR: compile failed for $name" -ForegroundColor Red; exit 1 }
        $objects[$name] = $obj
    }
}

Invoke-DriverObjectCompile ($coreSources + @("main.cpp", "selftest.cpp"))

$driverOut = Join-Path $buildDir "gpu2exe_driver.exe"
$selftestOut = Join-Path $buildDir "gpu2exe_driver_selftest.exe"
if (Test-Path $driverOut) { Remove-Item $driverOut -ErrorAction Stop }
if (Test-Path $selftestOut) { Remove-Item $selftestOut -ErrorAction Stop }

$driverObjs = @()
foreach ($n in ($coreSources + @("main.cpp"))) { $driverObjs += $objects[$n] }
$selftestObjs = @()
foreach ($n in ($coreSources + @("selftest.cpp"))) { $selftestObjs += $objects[$n] }

& cl.exe /nologo /Fe"$driverOut" @driverObjs
if ($LASTEXITCODE -ne 0) { Write-Output "ERROR: link failed for gpu2exe_driver.exe" -ForegroundColor Red; exit 1 }
& cl.exe /nologo /Fe"$selftestOut" @selftestObjs
if ($LASTEXITCODE -ne 0) { Write-Output "ERROR: link failed for gpu2exe_driver_selftest.exe" -ForegroundColor Red; exit 1 }

Write-Output "Built $driverOut"
Write-Output "Built $selftestOut"
exit 0
