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
    if ($ExtraArgs.Count -gt 0) { $pyArgs += $ExtraArgs }
    & python @pyArgs
    $code = $LASTEXITCODE
}
finally {
    Exit-PerfGuard -Guard $guard
}
exit $code
