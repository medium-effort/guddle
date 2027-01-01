<#
.SYNOPSIS
    Cross-runner concurrency guard for gpu2exe perf/benchmark runs.

.DESCRIPTION
    Provides a machine-wide named kernel mutex (Global\gpu2exe_perf_global) with a
    per-session fallback namespace, plus a receipt JSON in %TEMP% so a busy check
    can name the owning process instead of reporting a bare BUSY.

    Kernel mutexes are released by the kernel when the owning process terminates,
    so neither can go stale and neither needs manual cleanup. That matters because
    benchmark runners are often killed by their own watchdog.

    Usage (dot-source from a benchmark script):

        . "$PSScriptRoot\perf_guard.ps1"
        $guard = Enter-PerfGuard -NoGlobalGuard:$NoGlobalGuard
        if (-not $guard.Owned) {
            $owner = if ($guard.BusyOwner) { $guard.BusyOwner.runner } else { 'unknown' }
            Write-Host "BUSY: perf guard held by $owner (pid $($guard.BusyOwner.pid))"
            exit 2
        }
        try {
            # ... run benchmark ...
        } finally {
            Exit-PerfGuard -Guard $guard
        }

    Cross-repo courtesy: perf runs share the same CPU cores, GPU and wall clock as
    the godot-directstorage-extension (dsgd) test runners. Enter-PerfGuard reports
    any in-flight dsgd global run via the DsgdBusy property so callers can warn or
    defer. Pass -NoGlobalGuard only for the legitimate case of separate GPUs or
    separate machines where contention does not exist.

    Receipts are validated against the live process (PID + start time), so a stale
    receipt left by a dead process is ignored and cleaned up automatically.
#>

function Get-PerfGuardName {
    [CmdletBinding()]
    param()
    return 'gpu2exe_perf_global'
}

function Get-DsgdGlobalGuardName {
    [CmdletBinding()]
    param()
    return 'dsgd_run_global'
}

function Get-GuardReceiptPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Prefix = 'gpu2exe_guard'
    )
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Name))
    }
    finally {
        $sha.Dispose()
    }
    $key = ([System.BitConverter]::ToString($digest[0..7])).Replace('-', '').ToLowerInvariant()
    return (Join-Path $env:TEMP ("{0}_{1}.json" -f $Prefix, $key))
}

function Get-GuardReceipt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Prefix = 'gpu2exe_guard'
    )
    $path = Get-GuardReceiptPath -Name $Name -Prefix $Prefix
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $receipt = $null
    try {
        $receipt = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    }
    catch {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return $null
    }
    if ($null -eq $receipt) { return $null }
    $stale = $false
    $proc = Get-Process -Id $receipt.pid -ErrorAction SilentlyContinue
    if ($null -eq $proc) { $stale = $true }
    else {
        try {
            $start = $proc.StartTime.ToUniversalTime().ToString('o')
            if ($start -ne [string]$receipt.process_start) { $stale = $true }
        }
        catch { $stale = $true }
    }
    if ($stale) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return $null
    }
    return $receipt
}

function Write-GuardReceipt {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Prefix = 'gpu2exe_guard'
    )
    $path = Get-GuardReceiptPath -Name $Name -Prefix $Prefix
    $proc = Get-Process -Id $PID -ErrorAction SilentlyContinue
    $runner = ''
    foreach ($frame in @(Get-PSCallStack)) {
        $framePath = [string]$frame.InvocationInfo.MyCommand.Path
        if (-not [string]::IsNullOrWhiteSpace($framePath) -and $framePath -notlike '*perf_guard.ps1') {
            $runner = $framePath
            break
        }
    }
    $receipt = [ordered]@{
        guard         = $Name
        pid           = $PID
        process_start = if ($null -ne $proc) { $proc.StartTime.ToUniversalTime().ToString('o') } else { '' }
        acquired      = [DateTime]::UtcNow.ToString('o')
        runner        = $runner
    }
    $json = $receipt | ConvertTo-Json -Compress
    if ($PSCmdlet.ShouldProcess($path, 'Write guard receipt')) {
        [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
    }
}

function Remove-GuardReceipt {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Prefix = 'gpu2exe_guard'
    )
    $path = Get-GuardReceiptPath -Name $Name -Prefix $Prefix
    if (Test-Path -LiteralPath $path) {
        if ($PSCmdlet.ShouldProcess($path, 'Remove guard receipt')) {
            Remove-Item -LiteralPath $path -Force
        }
    }
}

function Get-DsgdGlobalBusyOwner {
    [CmdletBinding()]
    param()
    return (Get-GuardReceipt -Name (Get-DsgdGlobalGuardName) -Prefix 'dsgd_guard')
}

function Test-DsgdGlobalBusy {
    [CmdletBinding()]
    param()
    return ($null -ne (Get-DsgdGlobalBusyOwner))
}

function Exit-PerfGuard {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Guard)
    if ($null -eq $Guard) { return }
    if ($Guard.NoGlobalGuard) { return }
    if ($null -ne $Guard.Mutex) {
        Remove-GuardReceipt -Name $Guard.Name -Prefix 'gpu2exe_guard'
        try { $Guard.Mutex.ReleaseMutex() }
        catch { Write-Verbose -Message ("guard cleanup: ReleaseMutex failed: " + $_.Exception.Message) }
        $Guard.Mutex.Dispose()
    }
}

function Enter-PerfGuard {
    [CmdletBinding()]
    param(
        [switch]$NoGlobalGuard,
        [int]$WaitSeconds = 0
    )
    $name = Get-PerfGuardName
    $dsgdBusy = Get-DsgdGlobalBusyOwner
    if ($NoGlobalGuard) {
        return [pscustomobject]@{
            Owned         = $true
            Mutex         = $null
            Name          = $name
            FullName      = $name
            NoGlobalGuard = $true
            BusyOwner     = $null
            DsgdBusy      = $dsgdBusy
        }
    }
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ($true) {
        foreach ($prefix in @('Global\', '')) {
            $mutex = $null
            try { $mutex = New-Object System.Threading.Mutex($false, ($prefix + $name)) -ErrorAction Stop }
            catch { continue }
            $owned = $false
            try { $owned = $mutex.WaitOne(0) }
            catch [System.Threading.AbandonedMutexException] { $owned = $true }
            if ($owned) {
                Write-GuardReceipt -Name $name -Prefix 'gpu2exe_guard'
                return [pscustomobject]@{
                    Owned         = $true
                    Mutex         = $mutex
                    Name          = $name
                    FullName      = ($prefix + $name)
                    NoGlobalGuard = $false
                    BusyOwner     = $null
                    DsgdBusy      = $dsgdBusy
                }
            }
            $mutex.Dispose()
        }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Seconds 1
        $dsgdBusy = Get-DsgdGlobalBusyOwner
    }
    $busyOwner = Get-GuardReceipt -Name $name -Prefix 'gpu2exe_guard'
    return [pscustomobject]@{
        Owned         = $false
        Mutex         = $null
        Name          = $name
        FullName      = $name
        NoGlobalGuard = $false
        BusyOwner     = $busyOwner
        DsgdBusy      = $dsgdBusy
    }
}
