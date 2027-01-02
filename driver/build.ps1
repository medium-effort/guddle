<#
.SYNOPSIS
  Builds the host-only hybrid compiler driver (<stem>_driver.exe) and its parity
  selftest helper (<stem>_driver_selftest.exe) with cl.exe only.
.DESCRIPTION
  No nvcc or GPU is needed. Artifact names come from scripts\toolchain_paths.py
  (single source of truth derived from the tool stem). Objects go to
  <BuildDir>\driver_obj. Mirrors the vcvars bootstrap used by cxx\build.ps1 -HostOnly.
.PARAMETER BuildDir
  Output folder (default: build).
.PARAMETER Stem
  Tool stem passed to toolchain_paths.py (default: env contract tool name).
.PARAMETER Force
  Rebuild even when the driver outputs are newer than all driver sources.
#>
param(
    [string]$BuildDir = "build",
    [string]$Stem = "",
    [switch]$Force
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
if ([IO.Path]::IsPathRooted($BuildDir)) { $buildDir = $BuildDir } else { $buildDir = Join-Path $root $BuildDir }
$objDir = Join-Path $buildDir "driver_obj"
& python (Join-Path $root "scripts\gen_tool_env.py")
if ($LASTEXITCODE -ne 0) { Write-Output "ERROR: gen_tool_env.py failed" -ForegroundColor Red; exit 1 }
$layoutScript = Join-Path $root "scripts\toolchain_paths.py"
$layoutArgs = @($layoutScript, "--layout", "--json")
if ($Stem) { $layoutArgs += @("--stem", $Stem) }
$layoutJson = & python @layoutArgs
if ($LASTEXITCODE -ne 0 -or -not $layoutJson) { Write-Output "ERROR: toolchain_paths.py failed" -ForegroundColor Red; exit 1 }
$layout = ($layoutJson -join "`n") | ConvertFrom-Json
$driverOut = Join-Path $buildDir $layout.driver
$selftestOut = Join-Path $buildDir $layout.driver_selftest

if (-not $Force -and (Test-Path $driverOut) -and (Test-Path $selftestOut)) {
    $inputs = @(Get-ChildItem $PSScriptRoot -File | Where-Object { $_.Extension -in ".cpp", ".h", ".ps1" })
    if ($inputs.Count -gt 0) {
        $newestInput = ($inputs | Measure-Object -Property LastWriteTimeUtc -Maximum).Maximum
        $oldestOutput = @((Get-Item $driverOut), (Get-Item $selftestOut)) |
            Measure-Object -Property LastWriteTimeUtc -Minimum | Select-Object -ExpandProperty Minimum
        if ($newestInput -le $oldestOutput) {
            Write-Output "Hybrid compiler driver up to date: $driverOut"
            exit 0
        }
    }
}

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

$coreSources = @("tool_env.cpp", "util.cpp", "options.cpp", "depfile.cpp", "pch.cpp", "process.cpp", "state.cpp", "coff.cpp", "route_cache.cpp", "compile.cpp", "obj_cache.cpp", "parallel.cpp", "daemon.cpp")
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

if (Test-Path $driverOut) { Remove-Item $driverOut -ErrorAction Stop }
if (Test-Path $selftestOut) { Remove-Item $selftestOut -ErrorAction Stop }

$driverObjs = @()
foreach ($n in ($coreSources + @("main.cpp"))) { $driverObjs += $objects[$n] }
$selftestObjs = @()
foreach ($n in ($coreSources + @("selftest.cpp"))) { $selftestObjs += $objects[$n] }

& cl.exe /nologo /Fe"$driverOut" @driverObjs
if ($LASTEXITCODE -ne 0) { Write-Output "ERROR: link failed for $($layout.driver)" -ForegroundColor Red; exit 1 }
& cl.exe /nologo /Fe"$selftestOut" @selftestObjs
if ($LASTEXITCODE -ne 0) { Write-Output "ERROR: link failed for $($layout.driver_selftest)" -ForegroundColor Red; exit 1 }

Write-Output "Built $driverOut"
Write-Output "Built $selftestOut"
exit 0
