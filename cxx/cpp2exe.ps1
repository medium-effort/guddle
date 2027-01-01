<#
.SYNOPSIS
  Turns one C++ file into a Windows program. Microsoft's preprocessor puts the headers together on the CPU, the GPU
  turns C++ into C and C into machine code, and the CPU links. Exceptions are turned off.
.EXAMPLE
  cxx\cpp2exe.ps1 hello.cpp -o hello.exe
.PARAMETER KeepC
  Keeps the C code next to the program, as <name>.gpu.c.
.PARAMETER ExeName
  Base name of the compiler executable in build (default: gpu2exe).
#>
param([Parameter(Mandatory)][string]$Source, [Alias("o")][string]$Out, [switch]$KeepC, [string]$ExeName = "gpu2exe")
$root = Split-Path -Parent $PSScriptRoot
$frontName = "front.exe"; $toolName = "$ExeName.exe"
$manifestPath = Join-Path $root "build\build-manifest.json"
if (Test-Path $manifestPath) {
    try {
        $manifest = [IO.File]::ReadAllText($manifestPath, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
        if ($manifest.roles) {
            if ($manifest.roles.front) { $frontName = $manifest.roles.front }
            if ($manifest.roles.tool) { $toolName = $manifest.roles.tool }
            elseif ($manifest.roles.compiler) { $toolName = $manifest.roles.compiler }
        }
    } catch { $manifest = $null }
}
$front = Join-Path $root ("build\" + $frontName); $gpu2exe = Join-Path $root ("build\" + $toolName)
foreach ($x in $front, $gpu2exe) { if (-not (Test-Path $x)) { Write-Host "Missing $x. Build it first, see README.md."; exit 2 } }
if (-not (Test-Path $Source)) { Write-Host "Cannot find $Source"; exit 2 }
if (-not $Out) { $Out = [IO.Path]::ChangeExtension($Source, ".exe") }
if (-not $env:INCLUDE -or -not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    foreach ($line in (cmd /c "`"$(Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat')`" >nul 2>&1 && set")) {
        $i = $line.IndexOf("=")
        if ($i -gt 0) { [Environment]::SetEnvironmentVariable($line.Substring(0, $i), $line.Substring($i + 1), "Process") }
    }
}
$pre = [IO.Path]::ChangeExtension($Out, ".gpu.i"); $c = [IO.Path]::ChangeExtension($Out, ".gpu.c")
try {
    $said = & cl.exe /nologo /std:c++17 /D_HAS_EXCEPTIONS=0 /P "/Fi$pre" $Source 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -or -not (Test-Path $pre)) { $said | Select-Object -Skip 1 | Write-Host; exit 1 }
    & $front $pre $c | Out-Null
    if ($LASTEXITCODE -eq 1 -or $LASTEXITCODE -eq 2) { exit 1 } # it said why
    if ($LASTEXITCODE) { Write-Host "The translator stopped working on ${Source}: it uses C++ that is not supported yet."; exit 1 }
    & $gpu2exe $c -o $Out -llibcpmt
    exit $LASTEXITCODE
} finally {
    Remove-Item $pre -ErrorAction SilentlyContinue
    if (-not $KeepC) { Remove-Item $c -ErrorAction SilentlyContinue }
}
