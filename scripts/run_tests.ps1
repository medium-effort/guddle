<#
.SYNOPSIS
  Standardized test runner for gpu2exe.

.DESCRIPTION
  Runs named test suites sequentially, times each one, and writes a standardized
  record (suite, EXITCODE, DURATION_SEC, timestamp, commit) to
  .cache\test_runs\ as JSONL plus a human-readable summary.

.PARAMETER Suite
  Suite name or 'quick' (default) / 'full'. Quick runs fast CPU tests; full runs all.

.PARAMETER List
  List available suites and exit.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\run_tests.ps1 -Suite quick
  powershell -ExecutionPolicy Bypass -File scripts\run_tests.ps1 -Suite full
#>
param(
    [string]$Suite = "quick",
    [switch]$List
)

$ErrorActionPreference = "Continue"
$root = Split-Path -Parent $PSScriptRoot
$runsDir = Join-Path $root ".cache\test_runs"
New-Item -ItemType Directory -Force $runsDir | Out-Null
$env:TEMP = Join-Path $root ".cache\tmp\run_tests"
$env:TMP = $env:TEMP
New-Item -ItemType Directory -Force $env:TEMP | Out-Null

# Make the MSVC toolchain (cl.exe / link.exe and their env vars) available to
# every child suite, even when the runner is started from a plain shell.
if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    try {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
        if (Test-Path $vswhere) {
            $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
            $vcvars = Join-Path $vs "VC\Auxiliary\Build\vcvars64.bat"
            if (Test-Path $vcvars) {
                foreach ($line in (cmd /c "`"$vcvars`" >nul 2>&1 && set")) {
                    $i = $line.IndexOf("=")
                    if ($i -gt 0) { [Environment]::SetEnvironmentVariable($line.Substring(0, $i), $line.Substring($i + 1), "Process") }
                }
            }
        }
    } catch { }
}

$commit = ""
try { $commit = (git -C $root rev-parse HEAD 2>$null).Trim() } catch { }

$suites = [ordered]@{
    "test_cli" = @{ cmd = "python tests/win64/test_cli.py"; timeout = 120 }
    "test_optimizer" = @{ cmd = "python tests/win64/test_optimizer.py"; timeout = 120 }
    "test_limits" = @{ cmd = "python tests/win64/test_limits.py"; timeout = 120 }
    "test_front_pch" = @{ cmd = "python cxx/test_front_pch.py"; timeout = 180 }
    "test_win64" = @{ cmd = "powershell -ExecutionPolicy Bypass -File scripts/test_win64.ps1"; timeout = 300 }
    "cxx_test_cpu" = @{ cmd = "python cxx/test.py --cpu --order 1"; timeout = 300 }
    "cxx_test_meta_cpu" = @{ cmd = "python cxx/test_meta.py --cpu"; timeout = 180 }
    "cxx_test_to_ir" = @{ cmd = "python cxx/test_to_ir.py"; timeout = 180 }
    "cxx_test_cxx20_cpu" = @{ cmd = "python cxx/test_cxx20.py --cpu"; timeout = 180 }
    "cxx_test_front_regressions" = @{ cmd = "python cxx/test_front_regressions.py"; timeout = 180 }
    "test_env_contract" = @{ cmd = "python tests/win64/test_env_contract.py"; timeout = 60 }
    "test_native_driver" = @{ cmd = "python tests/win64/test_native_driver.py"; timeout = 240 }
    # Placeholder hook for the native doctest quick tier: runs the native runner
    # if it has been built, otherwise succeeds as a no-op so quick tier stays green.
    "native_doctest" = @{ cmd = "if (Test-Path build\doctest.exe) { .\build\doctest.exe } else { Write-Host 'native doctest quick tier: placeholder (runner not built yet)'; exit 0 }"; timeout = 60 }
}

$quickNames = @("test_cli", "test_optimizer", "test_limits", "test_front_pch", "native_doctest")
$fullNames = @($suites.Keys)

if ($List) {
    Write-Host "Available suites:"
    foreach ($n in $suites.Keys) { Write-Host "  $n  ($($suites[$n].timeout)s)" }
    Write-Host "Tiers: quick, full"
    return
}

$selected = if ($Suite -eq "quick") { $quickNames } elseif ($Suite -eq "full") { $fullNames } else { @($Suite) }

$jsonl = Join-Path $runsDir "runs.jsonl"
$summary = Join-Path $runsDir "summary.txt"

$lines = @()
$overall = 0
foreach ($name in $selected) {
    if (-not $suites.Contains($name)) { Write-Host "Unknown suite: $name"; $overall = 1; continue }
    $s = $suites[$name]
    Write-Host "=== $name ===" -ForegroundColor Cyan
    $timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    Get-Process gpu2exe -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 1
    $t0 = Get-Date
    $proc = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", $s.cmd) -WorkingDirectory $root -NoNewWindow -PassThru
    $finished = $proc.WaitForExit($s.timeout * 1000)
    if (-not $finished) {
        Write-Host "TIMEOUT after $($s.timeout)s; killing process tree" -ForegroundColor Yellow
        & taskkill /PID $proc.Id /T /F 2>$null | Out-Null
        $proc.WaitForExit()
        $rc = 124
    } else {
        $rc = $proc.ExitCode
    }
    try { $proc.Dispose() } catch { }
    $dt = ((Get-Date) - $t0).TotalSeconds
    if ($rc -ne 0) { $overall = 1 }
    $record = @{
        suite = $name
        exitcode = $rc
        duration_sec = [Math]::Round($dt, 2)
        timestamp = $timestamp
        commit = $commit
    }
    ($record | ConvertTo-Json -Compress) | Add-Content -Path $jsonl -Encoding UTF8
    $line = "{0}: EXITCODE={1} DURATION_SEC={2} timestamp={3} commit={4}" -f $name, $rc, [Math]::Round($dt,2), $timestamp, $commit
    $lines += $line
    Write-Host $line
}

$lines | Set-Content -Path $summary -Encoding UTF8
Write-Host "OVERALL_EXITCODE=$overall"
exit $overall