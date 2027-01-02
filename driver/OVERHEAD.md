# Driver overhead measurements (2027-01-02, main e81788e)

Tool: `scripts/measure_driver_overhead.py` (wrapped by `scripts/measure_driver_overhead.ps1`,
which holds `scripts/perf_guard.ps1`). The fake-tool section below is from main 6e272e9
(12 trials per scenario); the real-tool section was rerun on main e81788e after the
staged parallel PCH emit and `--obj-cache-dir` ports. Full JSON kept at
`build/driver_overhead_result.json` and `build/driver_overhead_real_multi_result.json`
(gitignored).

Fake tools: 12 trials per scenario, Python script tools, one SCons-style driver process
per translation unit. Guard released after each run.

Formula per invocation: `wall = startup_teardown + record.seconds.total`,
`record.seconds.total = child_seconds + compile_overhead`. Values below are medians
(means in parentheses where they differ noticeably).

## Results

| Scenario (per-TU invocation) | Python wall | Native wall | Python startup/teardown | Native startup/teardown | Python warm-cache work |
|---|---:|---:|---:|---:|---:|
| C TU GPU cold (`--no-obj-cache`) | 0.414s (0.448) | 0.264s (0.277) | 0.232s | 0.105s | n/a |
| C++ direct-IR cold (`--no-obj-cache`) | 0.662s (0.678) | 0.575s (0.614) | 0.200s | 0.102s | n/a |
| C++ direct-IR warm cache hit, small fake tools | 0.200s | not wired yet | 0.196s | n/a | 0.0045s |
| C++ direct-IR warm hit, padded tools (~25 MB total) | 0.267s | not wired yet | 0.199s | n/a | 0.068s |
| C++ direct-IR warm hit, padded tools + 2 MB dep headers | 0.281s | not wired yet | 0.201s | n/a | 0.077s |

Compile orchestration (inside `compile_tu`, excluding child tools) was 2-3.5 ms for
Python and 3.5 ms for native in all cold scenarios. The dominant per-invocation cost is
process startup/imports, and on the warm path the object-cache lookup/fingerprint work.

Microbenchmarks (median):

- Python `-c pass`: 147ms; Python driver `--help` (imports + arg parse): 200ms
- Native driver `--help`: 98ms (same host spawn/Defender environment; raw process spawn
  floor is about 0.10-0.15s here, so absolute walls are inflated on both sides)
- Python child spawn (`-c pass`): 152ms
- SHA-256 of a file: 1 MB 2.8ms, 5 MB 13.2ms, 24 MB 63.6ms
- Copy + atomic replace: 64 KB 0.6ms, 1 MB 1.4ms
- `append_record` (locked JSONL): 0.41ms/call; `load_records` (200 lines): 1.4ms
- Python import breakdown (cumulative): site 35ms, `__editable___antigravity_multiagent...`
  22ms, pathlib 9ms, importlib.util 7.8ms, contextlib 6.6ms, fnmatch 5.5ms, os 5.2ms,
  subprocess 5.0ms, re 4.3ms

## Interpretation

1. Native saves about 0.09-0.13s of Python startup/import/teardown per driver
   invocation (0.20-0.23s Python vs 0.10-0.11s native on this host). On cold per-TU
   invocations that is a 13-36% wall reduction depending on how much child tool time
   dominates.
2. Warm-cache hit path: Python spends about 0.20s on startup/imports and 0.005s on the
   cache itself with empty deps and tiny fake tools. With real binary sizes the per-TU
   fresh process re-hashes the full tool fingerprints (`front` 1 MB, `gpu2exe` 23 MB,
   `cl` 0.7 MB; 24 MB hashes in ~64ms) plus every manifest dependency file content
   (2 MB headers added ~9ms here, scales with included header bytes). That puts a
   realistic Python warm hit near 0.27-0.30s/TU in this SCons-style invocation shape.
3. Native upside on the warm hit requires wiring `ObjCacheHook` (not yet in scaffold):
   with the same hashing work the expected wall is ~0.14-0.18s (saving ~0.10-0.15s/TU);
   adding a persistent mtime/size-keyed tool-fingerprint cache in the hook could cut the
   24 MB rehash and target ~0.11-0.13s/TU (0.15-0.17s/TU saving).
4. Extrapolated to a 72-TU SCons-style build (one driver process per TU): native saves
   roughly 6.5-11s across the build on cold paths and, with the hook optimized, roughly
   11-12s on a fully warm no-op build. If the build batches many TUs into one driver
   invocation, Python startup is paid once and the per-process saving is negligible;
   the hashing/deps work remains.
5. Tests are isolated with fake tools. Real-tool single-TU cold/warm runs (and the
   native hook) are the next timing step once the hook is implemented.

## Real-tool measurement (main e81788e, 3 trials, medians)

`scripts\measure_driver_overhead.ps1 -Real -Trials 3 -RealTrials 3 -RealBuildDir <primary build>`
under `perf_guard.ps1`, using the primary `build\gpu2exe.exe`, `build\front.cpu.exe`,
`build\front.exe`, and real `cl.exe`. Single-TU scenario: one C++ direct-IR TU with a
header. Multi-TU scenarios: 4 C++ TUs with `--jobs 2` (shared header for object cache;
two 2-TU header clusters for `--pch`).

| Scenario (wall seconds, median) | Python | Native | Native result |
|---|---:|---:|---|
| Single TU cold (`--no-obj-cache`) | 0.689 | 0.538 | same route gpu_direct_ir; range 0.48-1.27 |
| Single TU warm object cache | 0.280 | 0.103 | cached_obj, cache work 0.001s vs Python 0.07s |
| Multi (4 TU, jobs 2) cold (`--no-obj-cache`) | 1.587 | 1.571 | gpu_direct_ir x4; tool-time dominated |
| Multi (4 TU, jobs 2) warm object cache | 0.423 | 0.130 | cached_obj x4; ~0.29s saved |
| Multi (4 TU, jobs 2) PCH cold | 1.318 | 1.666 | all 4 pch_used, 2 anchors, cache_hit=false |
| Multi (4 TU, jobs 2) PCH warm cache | 1.308 | 1.383 | all 4 pch_used and pch_cache_hit=true |

- Warm object-cache hits: Python spends ~0.22-0.25s in startup/imports and ~0.04-0.07s
  re-hashing the ~24 MB tool fingerprint and dependency headers per fresh process. Native
  with the stat-keyed `.tool_hash_cache.json` sidecar takes ~0.10-0.13s wall total
  (~0.001-0.006s cache work inside the records), cutting per-invocation warm overhead by
  roughly 3x for multi-TU runs.
- PCH: staged parallel emit (up to 4 workers, private attempt directories) produced both
  cluster snapshots on cold runs and reused cached snapshots on warm runs identically to
  Python (`pch_prefix_len` 295/297, two anchors). Native cold PCH looked ~0.35s slower in
  the first 3-trial sample, but a follow-up 7-trial alternating profile on main 3c27f60
  did not reproduce it: wall mean 1.478s vs Python 1.421s (median 1.463s vs 1.440s),
  emit workers=2 with overlap in 7/7 trials, prepass ~0.20s, emit phase ~0.20s, replay
  ~0s, and matching GPU batch waves [1, 3]. See `driver/PCH_COLD_ANALYSIS.md` and the
  env-gated contract `DRIVER_PROFILE_PCH` phase timings (default
  `GPU2EXE_DRIVER_PROFILE_PCH=1`).
- Long-path fix: a temp directory path near MAX_PATH (241-char cache entry directory)
  exposed that Win32 temp names exceeded 260 chars and left empty cache entries. Native
  now uses short `.o`/`.m` temp names plus `\\?\` long-path prefixes (`wide_path`) for
  stat/open/copy/move/delete/state/cache/PCH paths.
- Cross-compatibility is covered by the fake-tool parity suite: Python-created cache and
  PCH entries are restored by native, native-created entries are restored by Python.

Full JSON: `build/driver_overhead_real_multi_result.json` (gitignored).

## Reproduce

```
driver\build.ps1
scripts\measure_driver_overhead.ps1 -Trials 12 -Out build\driver_overhead_result.json
scripts\measure_driver_overhead.ps1 -Real -Trials 5 -RealTrials 5 -RealBuildDir <build dir> -Out build\driver_overhead_real_result.json
python tests\win64\test_native_driver.py
```
