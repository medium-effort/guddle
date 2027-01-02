<#
.SYNOPSIS
  Builds the C++ front end: cxx\front.cu -> build\front.exe. -Name prototype builds the first, small one.
.PARAMETER Arch
  Several, separated by commas, make a program for more than one generation of cards: sm_75,sm_86,sm_120.
.PARAMETER HostOnly
  Builds only the CPU version with cl. Takes seconds, for finding mistakes.
.PARAMETER NoGlobalGuard
  Skip the machine-wide nvcc guard mutex (the workspace guard is still held).
#>
param([string]$Name = "front", [string[]]$Arch = @(), [switch]$HostOnly, [switch]$NoGlobalGuard, [string]$Stem = "")
$ErrorActionPreference = "Continue"
$root = Split-Path -Parent $PSScriptRoot
$toolEnvPy = Join-Path $root "scripts\tool_env.py"
function Get-ToolEnvValue([string]$suffix) { ((& python $toolEnvPy get $suffix) -join "").Trim() }
function Get-ToolEnvName([string]$suffix) { ((& python $toolEnvPy env-name $suffix) -join "").Trim() }
function Get-ToolEnvBool([string]$suffix) { ((& python $toolEnvPy get-bool $suffix) -join "").Trim() -eq "1" }
& python (Join-Path $root "scripts\gen_tool_env.py")
if ($LASTEXITCODE -ne 0) { throw "gen_tool_env.py failed" }

# Serialize nvcc/ptxas builds across runners with Windows named kernel mutexes.
# HostOnly uses cl only and takes no build guard.
if (-not $HostOnly -and -not $NoGlobalGuard -and -not (Get-ToolEnvBool "GUARD_HELD")) {
    $guardArgs = @((Join-Path $root "scripts\gpu_guard.py"), "--kind", "nvcc", "--workspace", $root, "--",
        "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath, "-Name", $Name)
    if ($Arch -and $Arch.Count) { $guardArgs += @("-Arch", ($Arch -join ",")) }
    & python @guardArgs
    if ($HostOnly) {
    $manifestArgs = @((Join-Path $root "scripts\write_build_manifest.py"), "--build-dir", "build",
                      "--version", "0.1.1", "--arch", "host", "--cuda", "none", "--msvc", $env:VCToolsVersion)
    if ($Stem) { $manifestArgs += @("--stem", $Stem) }
    & python @manifestArgs
}
exit $LASTEXITCODE
}
if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue) -or -not $env:INCLUDE) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    foreach ($l in (cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul 2>&1 && set")) { $i = $l.IndexOf("="); if ($i -gt 0) { [Environment]::SetEnvironmentVariable($l.Substring(0, $i), $l.Substring($i + 1), "Process") } }
}
New-Item -ItemType Directory -Force (Join-Path $root "build") | Out-Null
$frontLayout = $null
if ($Name -eq "front") {
    $layoutArgs = @((Join-Path $root "scripts\toolchain_paths.py"), "--layout", "--json")
    if ($Stem) { $layoutArgs += @("--stem", $Stem) }
    $layoutJson = & python @layoutArgs
    if ($LASTEXITCODE -ne 0 -or -not $layoutJson) { throw "toolchain_paths.py failed" }
    $frontLayout = ($layoutJson -join "`n") | ConvertFrom-Json
}
if ($Name -eq "front") {
    $outLeaf = if ($HostOnly) { $frontLayout.front_cpu } else { $frontLayout.front }
    $objLeaf = [IO.Path]::GetFileNameWithoutExtension($outLeaf) + ".obj"
} else {
    $outLeaf = $Name + $(if ($HostOnly) { ".cpu.exe" } else { ".exe" })
    $objLeaf = $Name + $(if ($HostOnly) { ".cpu.obj" } else { ".obj" })
}
$out = Join-Path $root ("build\" + $outLeaf)
$objPath = Join-Path $root ("build\" + $objLeaf)
if (Test-Path $out) { Remove-Item $out -ErrorAction Stop } # after a failed build, no old program may be left to test
if ($HostOnly) {
    & cl.exe /nologo /O2 /std:c++17 /EHsc /bigobj /F 67108864 /TP "$PSScriptRoot\$Name.cu" "/Fo$objPath" "/Fe$out"
} else {
    if (-not $Arch) {
        $Arch = @("sm_75")
        $smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
        if ($smi) {
            $cap = (& $smi.Source --query-gpu=compute_cap --format=csv,noheader 2>$null | Select-Object -First 1)
            if ($cap -match '^\s*(\d+)\.(\d+)\s*$') { $Arch = @("sm_$($Matches[1])$($Matches[2])") }
        }
    }
    $nvccCompat = @()
    $msvc_major = 0; $msvc_minor = 0
    if ($env:VCToolsVersion -match '^(\d+)\.(\d+)') {
        $msvc_major = [int]$Matches[1]; $msvc_minor = [int]$Matches[2]
    } elseif ($cl = Get-Command cl.exe -ErrorAction SilentlyContinue) {
        # From the file: starting cl.exe prints its version as an error, and that sometimes stops Windows PowerShell.
        $msvc_major = $cl.Version.Major; $msvc_minor = $cl.Version.Minor
    }
    if ($msvc_major -gt 14 -or ($msvc_major -eq 14 -and $msvc_minor -ge 50)) {
        $nvccCompat += "-allow-unsupported-compiler"
    }
    $nvcc = (Get-Command nvcc.exe -ErrorAction SilentlyContinue).Source
    if (-not $nvcc) {
        $tk = if ($env:CUDA_PATH) { $env:CUDA_PATH } else {
            Get-ChildItem (Join-Path $env:ProgramFiles "NVIDIA GPU Computing Toolkit\CUDA") -Directory |
                Sort-Object { [version]($_.Name.TrimStart('v')) } -Descending | Select-Object -First 1 -ExpandProperty FullName }
        $nvcc = Join-Path $tk "bin\nvcc.exe"
    }
    $Arch = @($Arch | ForEach-Object { $_ -split "," } | Where-Object { $_ })
    # sm_120 is made from the general code for sm_86. From its own, CUDA 12.8 was still busy with arch_d.cu after 25 minutes; this way takes 3.
    $target = @(if ($Arch.Count -eq 1 -and $Arch[0] -ne "sm_120") { "-arch=$Arch" } else { $Arch | ForEach-Object { "-gencode=arch=$($_ -replace 'sm_120', 'sm_86' -replace 'sm_', 'compute_'),code=$_" } })
    # Optional sccache wrapper: set the contract SCCACHE variable to 1 (or a path to sccache.exe).
    $sccacheSetting = Get-ToolEnvValue "SCCACHE"
    $sccacheName = Get-ToolEnvName "SCCACHE"
    $sccache = $null
    if ($sccacheSetting -and $sccacheSetting -notin @("0", "false", "off")) {
        if ($sccacheSetting -in @("1", "true", "on")) {
            $sc = Get-Command sccache.exe -ErrorAction SilentlyContinue
            if (-not $sc) { throw "sccache.exe not found on PATH (set $sccacheName to its path)" }
            $sccache = $sc.Source
        } else {
            $sccache = $sccacheSetting
            if (-not (Test-Path $sccache)) { throw "sccache not found: $sccache" }
        }
    }
    Push-Location $PSScriptRoot # only the file name: the program should not contain the folders of this computer
    try {
        if ($sccache) {
            $obj = $objPath
            & $sccache $nvcc @nvccCompat -O2 -std=c++17 @target --expt-relaxed-constexpr --expt-extended-lambda -c "$PSScriptRoot\$Name.cu" -o "$obj"
            $code = $LASTEXITCODE
            if ($code -eq 0) {
                & $nvcc @nvccCompat @target "$obj" -o "$out"
                $code = $LASTEXITCODE
            }
        } else {
            & $nvcc @nvccCompat -O2 -std=c++17 @target --expt-relaxed-constexpr --expt-extended-lambda -o "$out" "$Name.cu"
            $code = $LASTEXITCODE
        }
    } finally { Pop-Location }
    exit $code
}
if ($HostOnly) {
    $manifestArgs = @((Join-Path $root "scripts\write_build_manifest.py"), "--build-dir", "build",
                      "--version", "0.1.1", "--arch", "host", "--cuda", "none", "--msvc", $env:VCToolsVersion)
    if ($Stem) { $manifestArgs += @("--stem", $Stem) }
    & python @manifestArgs
}
exit $LASTEXITCODE
