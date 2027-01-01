<#
.SYNOPSIS
  Runs scripts\measure_driver_overhead.py while holding the cross-runner perf guard.
.DESCRIPTION
  Dot-sources scripts\perf_guard.ps1, checks free space on the work drive, acquires
  Enter-PerfGuard, runs the Python measurement harness, and always releases the guard.
  Exits 2 when the perf guard is busy or free space is below -MinFreeGb.
#>
param(
    [int]$Trials = 15,
    [string]$Out = "",
    [string]$WorkDir = "",
    [double]$MinFreeGb = 1.5,
    [switch]$NoGlobalGuard,
    [switch]$Keep,
    [switch]$Real,
    [string]$RealBuildDir = "",
    [int]$RealTrials = 5,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$ExtraArgs = @()
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "perf_guard.ps1")

$driveLetter = (Get-Item $root).PSDrive.Name
$drive = Get-PSDrive -Name $driveLetter -ErrorAction SilentlyContinue
if ($null -ne $drive) {
    $freeGb = [math]::Round($drive.Free / 1GB, 2)
    if ($freeGb -lt $MinFreeGb) {
        Write-Output ("ERROR: drive {0}: has {1} GB free, below -MinFreeGb {2}" -f $driveLetter, $freeGb, $MinFreeGb)
        exit 2
    }
}

$guard = Enter-PerfGuard -NoGlobalGuard:$NoGlobalGuard
if (-not $guard.Owned) {
    $owner = if ($guard.BusyOwner) { $guard.BusyOwner.runner } else { "unknown" }
    Write-Output ("BUSY: perf guard held by {0}" -f $owner)
    exit 2
}
try {
    $pyArgs = @((Join-Path $PSScriptRoot "measure_driver_overhead.py"), "--trials", $Trials)
    if ($Out) { $pyArgs += @("--out", $Out) }
    if ($WorkDir) { $pyArgs += @("--work-dir", $WorkDir) }
    if ($Keep) { $pyArgs += "--keep" }
    if ($Real) {
        if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue) -or -not $env:INCLUDE) {
            $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
            $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
            foreach ($l in (cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul 2>&1 && set")) {
                $i = $l.IndexOf("=")
                if ($i -gt 0) { [Environment]::SetEnvironmentVariable($l.Substring(0, $i), $l.Substring($i + 1), "Process") }
            }
        }
        $clCmd = Get-Command cl.exe -ErrorAction SilentlyContinue
        if (-not $clCmd) { throw "ERROR: cl.exe not found for -Real" }
        $buildDir = if ($RealBuildDir) { $RealBuildDir } else { Join-Path $root "build" }
        $pyArgs += @("--real", "--real-build-dir", $buildDir, "--real-cl", $clCmd.Source,
                     "--real-trials", $RealTrials)
    }
    if ($ExtraArgs.Count -gt 0) { $pyArgs += $ExtraArgs }
    & python @pyArgs
    $code = $LASTEXITCODE
}
finally {
    Exit-PerfGuard -Guard $guard
}
exit $code
