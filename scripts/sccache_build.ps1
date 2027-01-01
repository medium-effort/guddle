<#
.SYNOPSIS
  Run a GPU build through a stable substituted drive so sccache can reuse nvcc cache keys across worktrees.

.DESCRIPTION
  sccache 0.14 hashes nvcc's absolute --orig_src_path_name and output paths. Building each
  worktree from a different path therefore misses the PTX/device-code cache. This wrapper
  maps one stable drive letter to the current worktree, invokes the normal build script
  through that drive, and removes the mapping afterwards. Run builds serially as usual.

.PARAMETER Drive
  Free drive letter to map to this worktree, for example S: (default).

.PARAMETER Target
  gpu2exe for scripts\build_windows.ps1, or front for cxx\build.ps1.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\sccache_build.ps1 -Arch sm_61 -Clean
  powershell -ExecutionPolicy Bypass -File scripts\sccache_build.ps1 -Target front -Arch sm_61
#>
param(
    [string]$Drive = "S:",
    [ValidateSet("gpu2exe", "front")] [string]$Target = "gpu2exe"
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$Drive = $Drive.Trim().TrimEnd('\')
if ($Drive.Length -eq 1) { $Drive += ":" }
if ($Drive -notmatch '^[A-Za-z]:$') { throw "Invalid drive '$Drive'; use a drive letter such as S:" }
if (Test-Path "$Drive\") { throw "Drive $Drive is already in use; pass -Drive with a free drive letter" }
if (-not $env:GPU2EXE_SCCACHE) { $env:GPU2EXE_SCCACHE = "1" }
& cmd /c "subst $Drive `"$root`""
if ($LASTEXITCODE -ne 0) { throw "subst $Drive failed" }
$code = 1
try {
    $script = if ($Target -eq "front") { "$Drive\cxx\build.ps1" } else { "$Drive\scripts\build_windows.ps1" }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script @args
    $code = $LASTEXITCODE
} finally {
    & cmd /c "subst $Drive /D" | Out-Null
}
exit $code
