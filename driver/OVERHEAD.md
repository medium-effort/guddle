# Driver overhead measurements (2027-01-02, main 6e272e9)

Note: these results were captured before main 8d560a4 (staged parallel PCH emit and
`--obj-cache-dir`). The native driver has since been rebased onto 8d560a4 with the
staged 4-worker PCH emit ported; the multi-TU real-tool cold/warm comparison is queued
for the next timing token.

Tool: `scripts/measure_driver_overhead.py` (wrapped by `scripts/measure_driver_overhead.ps1`,
which holds `scripts/perf_guard.ps1`). 12 trials per scenario, fake gpu2exe/front/cl
tools (Python scripts), one SCons-style driver process per translation unit. Guard
released after the run. Full JSON kept at `build/driver_overhead_result.json`
(gitignored).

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

## Real-tool single-TU measurement (main 6e272e9, after ObjCacheHook wiring)

`scripts\measure_driver_overhead.ps1 -Real -Trials 5 -RealTrials 5 -RealBuildDir <primary build>`
under `perf_guard.ps1`, using the primary `build\gpu2exe.exe`, `build\front.cpu.exe`,
`build\front.exe`, and real `cl.exe` on a tiny C++ direct-IR TU with one included header.
Medians:

| Scenario (per-TU process) | Python wall | Python rec.total | Native wall | Native rec.total |
|---|---:|---:|---:|---:|
| Cold C++ direct-IR (`--no-obj-cache`) | 0.639s | 0.457s | 0.516s | 0.453s |
| Warm object-cache hit | 0.321s | 0.085s | 0.106s | 0.001s |

- Cold: driver startup/teardown drops from 0.175s (Python) to 0.057s (native) with real
  tools; child compile time is unchanged (~0.45s).
- Warm hit: Python spends ~0.233s in startup/imports and ~0.085s in cache lookup
  (re-hashing the 24 MB tool fingerprint and header deps in each fresh process). Native
  with the stat-keyed `.tool_hash_cache.json` sidecar takes ~0.106s wall total (about
  0.001s cache work inside the record), a ~0.21s/TU saving. The sidecar stores SHA-256
  values keyed by `(normcase path, size, mtime_ns)` under
  `<work_dir>/gpu2exe_obj_cache/.tool_hash_cache.json`; if the stat matches, the hash and
  cache key are identical to the Python driver's full re-hash.
- Cross-compatibility is covered by the fake-tool parity tests: Python-created cache
  entries are restored by native, native-created entries (same key directory, manifest
  fields except `created_ns`, object bytes) are restored by Python.

Full JSON: `build/driver_overhead_real_result.json` (gitignored).

## Reproduce

```
driver\build.ps1
scripts\measure_driver_overhead.ps1 -Trials 12 -Out build\driver_overhead_result.json
scripts\measure_driver_overhead.ps1 -Real -Trials 5 -RealTrials 5 -RealBuildDir <build dir> -Out build\driver_overhead_real_result.json
python tests\win64\test_native_driver.py
```
