<#
.SYNOPSIS
  Turns one C++ file into a Windows program: C++ -> C -> machine code on the GPU, linking on the CPU.
.EXAMPLE
  cxx\cpp2exe.ps1 hello.cpp -o hello.exe
#>
param([Parameter(Mandatory)][string]$Source, [Alias("o")][string]$Out, [switch]$KeepC)
$root = Split-Path -Parent $PSScriptRoot
$front = Join-Path $root "build\prototype.exe"; $gpu2exe = Join-Path $root "build\gpu2exe.exe"
foreach ($x in $front, $gpu2exe) { if (-not (Test-Path $x)) { Write-Host "Missing $x. Build it first, see README.md."; exit 2 } }
if (-not (Test-Path $Source)) { Write-Host "Cannot find $Source"; exit 2 }
if (-not $Out) { $Out = [IO.Path]::ChangeExtension($Source, ".exe") }
$c = [IO.Path]::ChangeExtension($Out, ".gpu.c")
& $front $Source $c | Out-Null
if ($LASTEXITCODE -eq 1 -or $LASTEXITCODE -eq 2) { exit 1 } # it said why
if ($LASTEXITCODE) { Write-Host "The translator stopped working on ${Source}: it uses C++ that is not supported yet."; Remove-Item $c -ErrorAction SilentlyContinue; exit 1 }
& $gpu2exe $c -o $Out
$code = $LASTEXITCODE
if (-not $KeepC) { Remove-Item $c -ErrorAction SilentlyContinue }
exit $code
