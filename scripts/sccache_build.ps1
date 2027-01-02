<#
.SYNOPSIS
  Run a GPU build through a stable substituted drive so sccache can reuse nvcc cache keys across worktrees.

.DESCRIPTION
  sccache 0.14 hashes nvcc's absolute --orig_src_path_name and output paths. Building each
  worktree from a different path therefore misses the PTX/device-code cache. This wrapper
  maps one stable drive letter to the current worktree, invokes the normal build script
  through that drive, and removes the mapping afterwards. Run builds serially as usual.

  sccache's server also creates compiler temp files in its TMP/TEMP directory. The 14
  parallel nvcc jobs can exhaust a low-space C: drive (about 232 MiB free was too little),
  so the wrapper points TMP/TEMP at <repo>\.cache\tmp and restarts sccache with that
  environment, then restores the previous environment variables. sccache removes its
  per-compile temp folders; leftovers after a crash can be removed manually.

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
# Prefer the shared repository root for caches and temp across git worktrees.
$repoRoot = $root
try {
    $commonGitOut = & git -C $root rev-parse --path-format=absolute --git-common-dir 2>$null
    $gitRc = $LASTEXITCODE
    $commonGit = @($commonGitOut) | Select-Object -First 1
    if ($gitRc -eq 0 -and $commonGit) {
        $resolvedGit = (Resolve-Path -LiteralPath $commonGit.Trim()).Path
        $repoRoot = Split-Path -Parent $resolvedGit
    }
} catch { }
$Drive = $Drive.Trim().TrimEnd('\')
if ($Drive.Length -eq 1) { $Drive += ":" }
if ($Drive -notmatch '^[A-Za-z]:$') { throw "Invalid drive '$Drive'; use a drive letter such as S:" }
if (Test-Path "$Drive\") { throw "Drive $Drive is already in use; pass -Drive with a free drive letter" }

$tmpDir = Join-Path $repoRoot ".cache\tmp"
$cacheDir = Join-Path $repoRoot ".cache\sccache"
New-Item -ItemType Directory -Force $tmpDir | Out-Null
$sccacheEnv = ((& python (Join-Path $root "scripts\tool_env.py") env-name SCCACHE) -join "").Trim()
$oldTmp = $env:TMP; $oldTemp = $env:TEMP; $oldCacheDir = $env:SCCACHE_DIR
$oldUseSccache = [Environment]::GetEnvironmentVariable($sccacheEnv, "Process")
$env:TMP = $tmpDir
$env:TEMP = $tmpDir
if (-not $env:SCCACHE_DIR) { $env:SCCACHE_DIR = $cacheDir }
if (-not $oldUseSccache) { [Environment]::SetEnvironmentVariable($sccacheEnv, "1", "Process") }
& cmd /c "subst $Drive `"$root`""
if ($LASTEXITCODE -ne 0) { throw "subst $Drive failed" }
$code = 1
try {
    # The sccache server reads TMP/TEMP when it starts; restart it so compiler temp goes to D:.
    try { & sccache --stop-server 2>$null | Out-Null } catch { }
    & sccache --start-server 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "failed to start sccache server" }
    $script = if ($Target -eq "front") { "$Drive\cxx\build.ps1" } else { "$Drive\scripts\build_windows.ps1" }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script @args
    $code = $LASTEXITCODE
} finally {
    & cmd /c "subst $Drive /D" | Out-Null
    if ($null -eq $oldTmp) { Remove-Item Env:TMP -ErrorAction SilentlyContinue } else { $env:TMP = $oldTmp }
    if ($null -eq $oldTemp) { Remove-Item Env:TEMP -ErrorAction SilentlyContinue } else { $env:TEMP = $oldTemp }
    if ($null -eq $oldCacheDir) { Remove-Item Env:SCCACHE_DIR -ErrorAction SilentlyContinue } else { $env:SCCACHE_DIR = $oldCacheDir }
    if ($null -eq $oldUseSccache) { [Environment]::SetEnvironmentVariable($sccacheEnv, $null, "Process") } else { [Environment]::SetEnvironmentVariable($sccacheEnv, $oldUseSccache, "Process") }
}
exit $code
