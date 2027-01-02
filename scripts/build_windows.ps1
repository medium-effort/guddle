<#
.SYNOPSIS
  Builds gpu2exe with nvcc + MSVC.

.DESCRIPTION
  Requires the CUDA Toolkit (nvcc) and Visual Studio 2022 or its Build Tools with the
  "Desktop development with C++" workload. The script finds both itself, so it runs from
  a plain PowerShell prompt. Output: build\gpu2exe.exe

.PARAMETER Arch
  GPU architecture, e.g. sm_86. Default: detected via nvidia-smi (fallback sm_75). Several, separated by commas, make a
  program for more than one generation of cards: sm_75,sm_86,sm_120 covers RTX 20 to 50.

.PARAMETER Clean
  Rebuild everything.

.PARAMETER Jobs
  Processor threads the GPU code optimizer may use (default: all but two).

.PARAMETER BuildDir
  Output folder (default: build).

.PARAMETER Only
  Rebuild just these units (e.g. main,host_coff) and link with the existing objects of the
  others. For quick host-side changes; run a normal build before relying on the result.

.PARAMETER ExeName
  Base name of the built executable and runtime library (default: env contract tool name).

.PARAMETER NoGlobalGuard
  Skip the machine-wide nvcc guard mutex (the workspace guard is still held).

.PARAMETER List
  Only shows which units would be built.

.PARAMETER NoCard
  For a computer without an NVIDIA card: leaves out gpu2exe_rt.lib, because gpu2exe itself compiles that. Shows whether
  everything builds, but the result cannot make programs that need the library.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\build_windows.ps1
#>
param(
    [string[]]$Arch = @(),
    [switch]$Clean,
    [int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount - 2),
    [string]$BuildDir = "build",
    [string[]]$Only,
    [string]$ExeName = "",
    [string]$Version = "",
    [switch]$NoGlobalGuard,
    [switch]$List,
    [switch]$NoCard
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$src = Join-Path $root "src"
$build = Join-Path $root $BuildDir
$toolEnvPy = Join-Path $root "scripts\tool_env.py"
function Get-ToolEnvValue([string]$suffix) { ((& python $toolEnvPy get $suffix) -join "").Trim() }
function Get-ToolEnvName([string]$suffix) { ((& python $toolEnvPy env-name $suffix) -join "").Trim() }
function Get-ToolEnvBool([string]$suffix) { ((& python $toolEnvPy get-bool $suffix) -join "").Trim() -eq "1" }
if ($Only) { $Only = @($Only | ForEach-Object { $_ -split "," } | Where-Object { $_ }) }

# Serialize nvcc/ptxas builds across runners with Windows named kernel mutexes.
# The wrapper sets the contract GUARD_HELD variable so the nested build does not guard twice.
if (-not $NoGlobalGuard -and -not (Get-ToolEnvBool "GUARD_HELD")) {
    $guardArgs = @((Join-Path $PSScriptRoot "gpu_guard.py"), "--kind", "nvcc", "--workspace", $root, "--",
        "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($Arch -and $Arch.Count) { $guardArgs += @("-Arch", ($Arch -join ",")) }
    if ($Clean) { $guardArgs += "-Clean" }
    if ($PSBoundParameters.ContainsKey("Jobs")) { $guardArgs += @("-Jobs", [string]$Jobs) }
    if ($PSBoundParameters.ContainsKey("BuildDir")) { $guardArgs += @("-BuildDir", $BuildDir) }
    if ($Only) { $guardArgs += @("-Only", ($Only -join ",")) }
    if ($PSBoundParameters.ContainsKey("ExeName")) { $guardArgs += @("-ExeName", $ExeName) }
    if ($List) { $guardArgs += "-List" }
    if ($NoCard) { $guardArgs += "-NoCard" }
    & python @guardArgs
    exit $LASTEXITCODE
}

# ---- Single tool layout source (scripts\toolchain_paths.py) ----
if (-not $PSBoundParameters.ContainsKey("ExeName")) {
    $ExeName = ((& python $toolEnvPy tool-name) -join "").Trim()
}
$stem = $ExeName.Trim()
if ($stem -match '(?i)\.exe$') { $stem = $stem.Substring(0, $stem.Length - 4) }
if (-not $stem) { $stem = ((& python $toolEnvPy tool-name) -join "").Trim() }
$layoutJson = & python (Join-Path $PSScriptRoot "toolchain_paths.py") --layout --json --stem $stem
if ($LASTEXITCODE -ne 0 -or -not $layoutJson) { throw "toolchain_paths.py failed" }
$layout = ($layoutJson -join "`n") | ConvertFrom-Json

# ---- MSVC environment (vcvars64) ----
if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found: install Visual Studio 2022 (or Build Tools) with the C++ workload" }
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) { throw "No Visual Studio installation with the MSVC x64 tools found" }
    $vcvars = Join-Path $vs "VC\Auxiliary\Build\vcvars64.bat"
    $envDump = cmd /c "`"$vcvars`" >nul 2>&1 && set"
    if ($LASTEXITCODE -ne 0) { throw "vcvars64.bat failed: $vcvars" }
    foreach ($line in $envDump) {
        $i = $line.IndexOf("=")
        if ($i -gt 0) { [Environment]::SetEnvironmentVariable($line.Substring(0, $i), $line.Substring($i + 1), "Process") }
    }
}

# ---- Regenerate the env contract header, then build the host-only driver ----
if (-not $List) {
    & python (Join-Path $root "scripts\gen_tool_env.py")
    if ($LASTEXITCODE -ne 0) { throw "gen_tool_env.py failed" }
    $driverScript = Join-Path $root "driver\build.ps1"
    if (Test-Path $driverScript) {
        & $driverScript -BuildDir $BuildDir -Stem $stem -Force:$Clean
        if ($LASTEXITCODE -ne 0) { throw "Hybrid compiler driver build failed" }
    }
}

# ---- nvcc ----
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
if (-not $nvcc -and $env:CUDA_PATH) {
    $cand = Join-Path $env:CUDA_PATH "bin\nvcc.exe"
    if (Test-Path $cand) { $nvcc = $cand }
}
if (-not $nvcc) {
    # Default toolkit location; pick the newest installed version.
    $tk = Join-Path $env:ProgramFiles "NVIDIA GPU Computing Toolkit\CUDA"
    if (Test-Path $tk) {
        $nvcc = Get-ChildItem $tk -Directory | Where-Object { Test-Path (Join-Path $_.FullName "bin\nvcc.exe") } |
                Sort-Object { [version]($_.Name.TrimStart('v')) } -Descending |
                Select-Object -First 1 | ForEach-Object { Join-Path $_.FullName "bin\nvcc.exe" }
    }
}
if (-not $nvcc) { throw "nvcc.exe not found: install the CUDA Toolkit or add its bin folder to PATH" }

# Optional sccache wrapper for nvcc compilations: set the contract SCCACHE variable to 1 (or a path to sccache.exe).
$sccacheSetting = Get-ToolEnvValue "SCCACHE"
$sccacheName = Get-ToolEnvName "SCCACHE"
$sccache = $null
if ($sccacheSetting -and $sccacheSetting -notin @("0", "false", "off")) {
    if ($sccacheSetting -in @("1", "true", "on", "1".ToLower())) {
        $sc = Get-Command sccache.exe -ErrorAction SilentlyContinue
        if (-not $sc) { throw "sccache.exe not found on PATH (set $sccacheName to its path)" }
        $sccache = $sc.Source
    } else {
        $sccache = $sccacheSetting
        if (-not (Test-Path $sccache)) { throw "sccache not found: $sccache" }
    }
}

# ---- GPU architecture ----
if (-not $Arch) {
    $Arch = @("sm_75")
    $smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if ($smi) {
        $cap = (& $smi.Source --query-gpu=compute_cap --format=csv,noheader 2>$null | Select-Object -First 1)
        if ($cap -match '^\s*(\d+)\.(\d+)\s*$') { $Arch = @("sm_$($Matches[1])$($Matches[2])") }
    }
}

New-Item -ItemType Directory -Force $build | Out-Null

# Generate build_info.h before compiling so TOOL_BUILD_* macros are available.
if (-not $Version) { $Version = Get-ToolEnvValue "VERSION" }
if (-not $Version) { $Version = "0.1.1" }
$cudaVer = "unknown"
try {
    $nvccOut = & $nvcc --version 2>$null
    $m = [regex]::Match(($nvccOut -join "`n"), 'release\s+(\d+\.\d+)')
    if ($m.Success) { $cudaVer = $m.Groups[1].Value }
} catch { }
& python (Join-Path $PSScriptRoot "write_build_manifest.py") --build-dir $BuildDir --version $Version --arch ($Arch -join '/') --cuda $cudaVer --msvc $env:VCToolsVersion --stem $stem
$Arch = @($Arch | ForEach-Object { $_ -split "," } | Where-Object { $_ })
# sm_120 is made from the general code for sm_86. From its own, CUDA 12.8 was still busy with arch_d.cu after 25 minutes; this way takes 3.
$target = @(if ($Arch.Count -eq 1 -and $Arch[0] -ne "sm_120") { "-arch=$Arch" } else { $Arch | ForEach-Object { "-gencode=arch=$($_ -replace 'sm_120', 'sm_86' -replace 'sm_', 'compute_'),code=$_" } })
Write-Host "gpu2exe build: $Arch, $nvcc"
if ($sccache) { Write-Host "sccache: $sccache" }

# Each split ptxas job needs roughly 1-2 GB; several units already compile in parallel,
# so avoid a nested split-compile storm when free RAM is limited.
$freeGb = 0
try {
    $freeGb = [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB)
} catch { $freeGb = 0 }
if (-not $PSBoundParameters.ContainsKey('Jobs') -and $freeGb -gt 0 -and $freeGb -lt 12 -and $Jobs -gt 1) {
    Write-Host "  low free RAM (${freeGb} GB): capping -Jobs from $Jobs to 1"
    $Jobs = 1
}

$common = $target + $nvccCompat + @("-std=c++17", "-I$build",
            "-D_CRT_DECLARE_NONSTDC_NAMES=0", "-D_CRT_SECURE_NO_WARNINGS", "-DNOMINMAX", "-DGPU2EXE_ARCH_D_ONLY",
            "-Xcompiler", "/EHsc,/bigobj,/Zc:__cplusplus,/wd4267,/wd4244,/wd4146,/wd4996",
            "-diag-suppress=177,550")
# -rdc=true compiles each shared helper function once. Without it ptxas compiles a private copy
# for every kernel that calls it, on one processor core: 9 minutes instead of 20 seconds.
$split = @(if ($Jobs -gt 1) { "--split-compile=$Jobs" })
$parse = $split + @("-rdc=true", "-O3", "-Xcompiler", "/O2,/arch:AVX2", "--ptxas-options=-O2,--device-function-maxrregcount=64")
$units = @(
    @{ name = "frontend"; flags = $split + @("-O3", "--ptxas-options=-O3") },
    @{ name = "arch_d"; flags = $parse },
    @{ name = "read_decls"; flags = $parse },
    @{ name = "parse_to_ir_plain"; flags = $parse },
    @{ name = "parse_to_ir_asm"; flags = $parse },
    @{ name = "optimize"; flags = @("-O3", "--ptxas-options=-O3") },
    @{ name = "inline_calls"; flags = @("-O3", "--ptxas-options=-O3") },
    @{ name = "volatile_names"; flags = @("-O3", "--ptxas-options=-O3") },
    @{ name = "ir_bundle"; flags = @("-O3", "-Xcompiler", "/O2,/arch:AVX2", "--ptxas-options=-O1") },
    @{ name = "main";     flags = @("-O3", "-Xcompiler", "/O2,/arch:AVX2", "--ptxas-options=-O1") },
    @{ name = "host_coff"; ext = ".cpp"; flags = @("-O2") },
    @{ name = "host_link"; ext = ".cpp"; flags = @("-O2") },
    @{ name = "host_server"; ext = ".cpp"; flags = @("-O2") },
    @{ name = "host_info"; ext = ".cpp"; flags = @("-O2", "-DGPU2EXE_BUILT_FOR=$($Arch -join '/')") }
)

# Next to each object file, <name>.made_from says what it was made from: the contents of its source file and of every header
# that one includes, also through other headers, the compilers and the options. If that is still the same, it is not built again.
# Contents, not times: this also notices a file that was saved during a build, and other graphics cards than last time.
$headerPaths = @{}
foreach ($h in Get-ChildItem $src -File | Where-Object { $_.Extension -in ".cuh", ".hpp" }) { $headerPaths[$h.Name] = $h.FullName }
foreach ($hname in @("tool_env.h", "tool_env_generated.h")) {
    $hp = Join-Path $root "driver\$hname"
    if (Test-Path $hp) { $headerPaths[$hname] = $hp }
}
$headers = @($headerPaths.Keys)
$sources = @{}
function Read-SourceFile([string]$name) {
    if (-not $sources.ContainsKey($name)) {
        # build_info.h is generated into the build dir, not src; driver headers live in driver\.
        if ($name -eq "build_info.h") { $path = Join-Path $build $name }
        elseif ($headerPaths.ContainsKey($name)) { $path = $headerPaths[$name] }
        else { $path = Join-Path $src $name }
        $includes = @()
        if (Test-Path $path) {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($path), '(?m)^[ \t]*#[ \t]*include[ \t]*(["<])([^">\r\n]+)[">]')) {
                $file = $m.Groups[2].Value
                $leaf = Split-Path -Leaf ($file -replace '/', '\')
                if ($headerPaths.ContainsKey($leaf) -or $leaf -eq "build_info.h") { $includes += $leaf }
                elseif ($m.Groups[1].Value -eq '"') { $includes += $headers } # not found: rather too many than too few
            }
            $hash = (Get-FileHash $path -Algorithm SHA256).Hash
        } else {
            $hash = "MISSING"
        }
        $sources[$name] = @{ hash = $hash; includes = $includes }
    }
    $sources[$name]
}
function Get-MadeFrom([string]$file, [string[]]$options) {
    $found = @($file)
    for ($i = 0; $i -lt $found.Count; $i++) {
        foreach ($h in (Read-SourceFile $found[$i]).includes) { if ($found -notcontains $h) { $found += $h } }
    }
    $lines = @("$nvcc, $((Get-Command cl.exe).Source)", "$options $env:NVCC_PREPEND_FLAGS $env:NVCC_APPEND_FLAGS")
    ($lines + @($found | Sort-Object | ForEach-Object { "$((Read-SourceFile $_).hash) $_" })) -join "`n"
}

$procs = @()
# When building only a subset, every non-selected unit must already be up to date:
# its made_from stamp must exist and match the current inputs. Otherwise linking
# would silently mix stale objects with freshly built ones.
if ($Only -and -not $List) {
    $stale = @()
    foreach ($u in $units) {
        if ($Only -contains $u.name) { continue }
        $cu = Join-Path $src "$($u.name)$(if ($u.ext) { $u.ext } else { ".cu" })"
        $stamp = Join-Path $build "$($u.name).made_from"
        $madeFrom = Get-MadeFrom (Split-Path -Leaf $cu) ($common + $u.flags)
        if (-not (Test-Path $stamp) -or [IO.File]::ReadAllText($stamp) -cne $madeFrom) {
            $stale += $u.name
        }
    }
    if ($stale.Count -gt 0) {
        throw "Stale or missing build stamps for non-selected units: $($stale -join ', '). Run a full build without -Only first."
    }
}
foreach ($u in $units) {
    $cu = Join-Path $src "$($u.name)$(if ($u.ext) { $u.ext } else { ".cu" })"
    $obj = Join-Path $build "$($u.name).obj"
    $log = Join-Path $build "$($u.name).log"
    $stamp = Join-Path $build "$($u.name).made_from"
    $madeFrom = Get-MadeFrom (Split-Path -Leaf $cu) ($common + $u.flags)
    if ($Only) { if ($Only -notcontains $u.name) { continue } }
    elseif (-not $Clean -and (Test-Path $obj) -and (Test-Path $stamp) -and [IO.File]::ReadAllText($stamp) -ceq $madeFrom) {
        Write-Host "  up to date: $($u.name)"; continue
    }
    if ($List) { Write-Host "  to build:   $($u.name)"; continue }
    if (Test-Path $stamp) { Remove-Item $stamp } # comes back when this unit is done
    # Keep the source path as given so a stable substituted drive keeps nvcc cache keys identical across worktrees.
    $nvArgs = @($common + $u.flags + @("-c", "`"$cu`"", "-o", "`"$obj`""))
    Write-Host "  compiling:  $($u.name)"
    $launcher = $nvcc
    $launchArgs = $nvArgs
    if ($sccache) {
        $launcher = $sccache
        $launchArgs = @("`"$nvcc`"") + $nvArgs
    }
    $p = Start-Process -FilePath $launcher -ArgumentList $launchArgs -WorkingDirectory $src -NoNewWindow -PassThru `
                       -RedirectStandardOutput $log -RedirectStandardError "$log.err"
    $null = $p.Handle  # Windows PowerShell 5.1 only reports ExitCode if the handle was opened early
    $procs += @{ name = $u.name; log = $log; p = $p; stamp = $stamp; madeFrom = $madeFrom }
}
if ($List) { return }

$failed = @()
foreach ($e in $procs) {
    $e.p.WaitForExit()
    $out = @(Get-Content $e.log -ErrorAction SilentlyContinue) + @(Get-Content "$($e.log).err" -ErrorAction SilentlyContinue)
    $out | Where-Object { $_ -match "error|warning" } | Select-Object -First 40 | ForEach-Object { Write-Host "    [$($e.name)] $_" }
    if ($e.p.ExitCode -ne 0) { $failed += $e.name } else { [IO.File]::WriteAllText($e.stamp, $e.madeFrom) }
}
if ($failed.Count -gt 0) { throw "Compilation failed: $($failed -join ', ') (full logs in build\*.log)" }

$objs = $units | ForEach-Object { "`"$(Join-Path $build "$($_.name).obj")`"" }
$exe = Join-Path $build $layout.tool
if (Test-Path $exe) {
    Start-Process $exe "--server-stop" -Wait -WindowStyle Hidden  # a running background process locks the file
    for ($i = 0; $i -lt 50 -and (Test-Path $exe); $i++) { try { Remove-Item $exe } catch { Start-Sleep -Milliseconds 100 } }
}
# setargv.obj expands wildcards such as *.c, which Windows shells leave to the program.
& $nvcc @target @($objs | ForEach-Object { $_.Trim('"') }) -Xlinker setargv.obj -Xlinker /NOIMPLIB -Xlinker /NOEXP -o $exe
if ($LASTEXITCODE -ne 0) { throw "Link failed" }

if ($NoCard) { Write-Host "Built $exe, without $($layout.rt_lib)"; return }

# The runtime functions that Microsoft's libraries lack, compiled by gpu2exe itself.
$rtObjs = @()
foreach ($f in Get-ChildItem (Join-Path $root "runtime") -Filter *.c) {
    $o = Join-Path $build "rt_$($f.BaseName).obj"
    & $exe -c $f.FullName -o $o
    if ($LASTEXITCODE -ne 0) { throw "gpu2exe failed on runtime\$($f.Name)" }
    $rtObjs += Split-Path -Leaf $o
}
Push-Location $build # the library remembers the path of each file it is given
try { & lib.exe /nologo "/out:$($layout.rt_lib)" @rtObjs; $code = $LASTEXITCODE } finally { Pop-Location }
if ($code -ne 0) { throw "lib.exe failed" }
if (-not $Version) { $Version = Get-ToolEnvValue "VERSION" }
if (-not $Version) { $Version = "0.1.1" }
$cudaVer = "unknown"
try {
    $nvccOut = & $nvcc --version 2>$null
    $m = [regex]::Match(($nvccOut -join "`n"), 'release\s+(\d+\.\d+)')
    if ($m.Success) { $cudaVer = $m.Groups[1].Value }
} catch { }
& python (Join-Path $PSScriptRoot "write_build_manifest.py") --build-dir $BuildDir --version $Version --arch ($Arch -join '/') --cuda $cudaVer --msvc $env:VCToolsVersion --stem $stem
Write-Host "Built $exe"
