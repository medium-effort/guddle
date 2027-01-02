<#
.SYNOPSIS
  Checks gpu2exe's calling convention against MSVC: builds tests\win64\abi_*.c with both
  compilers, links all four combinations and runs them natively. Then runs inline.c, lang.c and others, which
  check language features (uses the headers in mingw\include unless -Headers names another folder).
.PARAMETER MsvcOnly
  Only run the MSVC/MSVC combination (checks the tests themselves).
.PARAMETER Headers
  Folder with the MinGW-w64 C headers, e.g. lib\libc\include\any-windows-any of a Zig installation.
.PARAMETER NoGlobalGuard
  Skip the machine-wide GPU guard mutex (the workspace guard is still held).
.PARAMETER ExeName
  Base name of the compiler executable in build (default: env contract tool name).
#>
param([switch]$MsvcOnly, [string]$Headers = (Join-Path (Split-Path -Parent $PSScriptRoot) "mingw\include"), [string]$ExeName = "", [switch]$NoGlobalGuard)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$toolEnvPy = Join-Path $root "scripts\tool_env.py"
if (-not $PSBoundParameters.ContainsKey("ExeName") -or -not $ExeName) {
    $ExeName = ((& python $toolEnvPy tool-name) -join "").Trim()
}
$src = Join-Path $root "tests\win64"
$exe = Join-Path $root "build\$ExeName.exe"
$out = Join-Path $root "build\win64"
New-Item -ItemType Directory -Force $out | Out-Null

# Serialize GPU test runs across runners with Windows named kernel mutexes.
# The wrapper sets the contract GUARD_HELD variable so the nested run does not guard twice.
$guardHeld = ((& python $toolEnvPy get-bool GUARD_HELD) -join "").Trim() -eq "1"
if (-not $NoGlobalGuard -and -not $guardHeld) {
    $guardArgs = @((Join-Path $root "scripts\gpu_guard.py"), "--kind", "gpu", "--workspace", $root, "--",
        "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($MsvcOnly) { $guardArgs += "-MsvcOnly" }
    if ($PSBoundParameters.ContainsKey("Headers")) { $guardArgs += @("-Headers", $Headers) }
    if ($PSBoundParameters.ContainsKey("ExeName")) { $guardArgs += @("-ExeName", $ExeName) }
    & python @guardArgs
    exit $LASTEXITCODE
}
if (-not $env:INCLUDE -or -not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    foreach ($line in (cmd /c "`"$(Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat')`" >nul 2>&1 && set")) {
        $i = $line.IndexOf("=")
        if ($i -gt 0) { [Environment]::SetEnvironmentVariable($line.Substring(0, $i), $line.Substring($i + 1), "Process") }
    }
}
$units = "abi_caller", "abi_callee"
foreach ($u in $units) {
    $log = & cl.exe /nologo /c /O2 /W1 "/Fo$out\$u.msvc.obj" "$src\$u.c"
    if ($LASTEXITCODE -ne 0) { $log | Select-Object -First 10; throw "cl.exe failed on $u" }
    if (-not $MsvcOnly) {
        & $exe -c "$src\$u.c" -o "$out\$u.gpu.obj"
        if ($LASTEXITCODE -ne 0) { throw "gpu2exe failed on $u" }
    }
}
$kinds = if ($MsvcOnly) { , "msvc" } else { "msvc", "gpu" }
$failed = 0
foreach ($a in $kinds) { foreach ($b in $kinds) {
    $exe = "$out\abi_${a}_$b.exe"
    $log = & link.exe /nologo /subsystem:console "/out:$exe" "$out\abi_caller.$a.obj" "$out\abi_callee.$b.obj" libcmt.lib legacy_stdio_definitions.lib 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Host "caller=$a callee=$b : LINK FAILED"; $log | Select-Object -First 8; $failed++; continue }
    $r = & $exe 2>&1; $rc = $LASTEXITCODE
    Write-Host ("caller={0,-4} callee={1,-4} : rc={2} {3}" -f $a, $b, $rc, (($r | Select-Object -Last 6) -join " | "))
    if ($rc -ne 0) { $failed++ }
} }
if ($failed) { Write-Host "$failed combination(s) failed"; exit 1 }
Write-Host "calling convention: all combinations passed"
$exe = Join-Path $root "build\$ExeName.exe"
if ($Headers -and -not $MsvcOnly) {
    foreach ($t in "inline", "lookalike", "decimals", "align", "lang") {
        & $exe -c -idirafter $Headers "$src\$t.c" -o "$out\$t.obj"
        if ($LASTEXITCODE -ne 0) { throw "gpu2exe failed on $t.c" }
        $log = & link.exe /nologo /subsystem:console "/out:$out\$t.exe" "$out\$t.obj" libcmt.lib legacy_stdio_definitions.lib oldnames.lib 2>&1
        if ($LASTEXITCODE -ne 0) { $log | Select-Object -First 8; throw "Linking $t.c failed" }
        & "$out\$t.exe"
        if ($LASTEXITCODE -ne 0) { exit 1 }
    }
} elseif (-not $MsvcOnly) {
    Write-Host "NOT RUN: language checks (pass -Headers <MinGW-w64 include folder>)"
}
