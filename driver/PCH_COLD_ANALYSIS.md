# Native cold-PCH overhead and parity-flake analysis (main e81788e)

Static analysis only (no builds/tests run; Agent 02 held the timing token). Follow-up
from the e81788e real-tool measurement:

- 4-TU PCH cold (`--pch --jobs 2 --no-obj-cache`, two clusters): Python wall median
  1.318s (range 1.20-1.49), Native median 1.666s (range 1.64-2.02).
- 4-TU PCH warm cache: Python 1.308s, Native 1.383s (difference 0.075s).
- One full parity run on e81788e reported a single `parallel pch_cold tool calls`
  mismatch; two subsequent full runs passed 281/281.

## 1. Cold-PCH overhead findings

### Evidence from the recorded JSON (before any new measurement)

`ParallelCompiler` and Python set `item["started"]` while building the item list, before
cache prefetch and before `setup_pch`. Every `record.seconds.total` therefore includes
the complete PCH prepass + staged emit setup time. Decomposing the 3-trial means:

| Metric (4 TU PCH) | Python cold | Native cold | Native - Python | Python warm | Native warm | Native - Python |
|---|---:|---:|---:|---:|---:|---:|
| wall | 1.337 | 1.776 | +0.439 | 1.409 | 1.355 | -0.054 |
| record.total mean | 1.042 | 1.551 | +0.509 | 0.838 | 1.079 | +0.241 |
| child mean (front+gpu+preprocess) | 0.544 | 0.765 | +0.221 | 0.552 | 0.750 | +0.198 |
| compile overhead mean | 0.498 | 0.786 | +0.288 | 0.286 | 0.365 | +0.079 |

Two distinct effects are visible:

1. **Cold-specific setup effect (~0.27s)**: the native-Python record-total delta is
   +0.51s cold vs +0.24s warm; the extra ~0.27s exists only when PCH snapshots are
   emitted. Because `record.total` starts before `setup_pch`, this is PCH setup/emit
   time (prepass + staged emit + replay), not the compile workers.
2. **Non-direct-ir child/queue effect (~0.20s)**: warm PCH (no emit) still shows native
   child mean +0.198s while direct-ir multi-TU child means match (0.542 vs 0.568).
   `child` includes the batch `gpu2exe` call duration attached to every TU in a batch.
   The GPU worker grabs whatever is in `gpu_queue_` when it wakes; with `jobs=2`,
   small timing differences in CPU front completions can split the 4 TUs into different
   numbers of gpu2exe batch calls (each call pays CUDA/process startup and its whole
   duration is charged to every item in that batch).

### Static review of setup_pch / CachedPchEmitter vs Python

Structure matches the Python staged implementation:

- Prepass: same 4 `cl /P` tasks through the CPU pool, same futures join.
- Staging: `pch_group_eligible`, optimistic `remaining` set, request list, same
  `PCH_MAX_GROUPS=12` bound.
- Worker bound: `min(jobs, 4, requests, max(1, mem_budget/512))` when `mem_budget >= 0`.
  With jobs=2 and two clusters this should be 2 workers when available memory yields
  `mem_budget >= 1024` MiB.
- Emit one: `MemorySlot(reserve_mb)` + `CachedPchEmitter::emit` with shared front
  fingerprint and buffered messages; private `pch_<pid>_<seq>` attempt directory,
  full `pch_cache_file_valid` check, publish recheck, attempt dir removal.
- Replay: deterministic plan order, buffered message printing, serial replay for missing
  attempts, same skip logs.
- The fake-tool `pch_parallel_overlap` test already proved the native local `ThreadPool`
  runs `front --emit-pch` concurrently (peak >= 2, 4 unique attempt dirs) for jobs=4,
  requests=4.

No shared mutex serializes emit workers (only the short `MemorySlot` accounting lock).
The remaining plausible native contributors, in priority order:

1. **Emit worker count / memory cap**: if `mem_budget_` is in [512, 1024) MiB, both
   Python and native cap `emit_workers` to 1 and emit serially (each real
   `front.cpu.exe --emit-pch` launch pays process startup + prefix parse). The measured
   ~0.27s cold delta is close to one extra real front launch. Must verify the actual
   worker count and whether the two emits overlap; the fake jobs=4 test does not cover
   jobs=2/requests=2 or real memory pressure.
2. **GPU batch-wave splitting (non-direct-ir path)** contributing ~0.2s in both cold and
   warm PCH: not PCH code, but interactive with cold setup. Needs batch-count logging
   before touching scheduling.
3. **Per-child run_tool overhead**: native creates a Job Object and two reader threads
   for every child; this is small per call (~ms) but there are ~14 tool calls in the PCH
   cold path (4 cl /P, 2 emit front, 4 use-pch front, 4 gpu2exe), so a per-call
   regression would show up here. Measure, do not speculate.
4. **`pch_front_fingerprint` implementation**: native currently loads the whole front
   binary into a string and hashes magic+content; Python streams 1 MiB blocks. For
   front.cpu.exe (~1 MB) this is only a few ms, but switching to a streaming
   BCryptHashData loop is a trivial cleanup.

### Instrumentation added (env-gated, default off)

`driver/parallel.cpp` now emits phase lines to stderr when
`GPU2EXE_DRIVER_PROFILE=1` or `GPU2EXE_DRIVER_PROFILE_PCH=1`:

- `run_start`, `items_built`, `cache_prefetch_done`, `pch_setup_done`
- `pch_prepass_start candidates=N`, `pch_prepass_done good=N`
- `pch_stage_done plans=N requests=N`
- `pch_emit_start workers=N requests=N mem_budget_mb=N`
- `pch_emit plan=N seconds=X ok=0|1` (one line per worker-emitted snapshot)
- `pch_emit_phase_done attempts=N`
- `pch_replay_done groups=N`
- `gpu_batch items=N seconds=X rc=R` (one line per gpu2exe batch wave)
- `workers_idle rc=R`, `cleanup_done`

Default runs produce no extra output, so parity tests and normal builds are unchanged.

### Profile plan for the next timing token

1. Rebuild host-only and run the expanded fake parity suite to confirm 281/281 still
   passes with the instrumentation and hardened test logger.
2. Run the 4-TU real PCH cold scenario (two clusters, `--pch --jobs 2 --no-obj-cache`,
   cache cleared before each trial) 5-7 trials with `GPU2EXE_DRIVER_PROFILE_PCH=1` under
   `scripts/perf_guard.ps1`, capturing stderr profile lines and wall time. Use a small
   scratch script in `.agents/scratch` (not tracked) or the existing debug runner.
3. Read the profile:
   - `pch_emit` lines: confirm `workers=2`; compare the two `pch_emit seconds` values and
     their absolute `t=` stamps to verify overlap. If workers=1, check `mem_budget_mb`
     (compare against Python's GlobalMemoryStatusEx value; consider that the cap is
     intended parity behavior, in which case the real fix is memory-budget/measurement
     context, not removing the cap).
   - `gpu_batch items=` lines: count waves and item counts per wave on Python vs Native
     for the same scenario. If Native splits into more/smaller batches, add a short
     coalescing window or count in-flight CPU front tasks before the GPU worker drains
     `gpu_queue_` (or document as parity-preserving scheduling difference and tune
     `gpu_batch_size`/wait).
   - Compare `pch_prepass_done - pch_prepass_start` and `pch_setup_done - run_start` to
     isolate prepass vs emit vs replay.
   - If emit is genuinely overlapped and worker count matches, profile `run_tool` child
     setup overhead by timing create/assign/wait phases behind the same profile flag.
4. Patch plan by outcome:
   - Emit worker count/cap issue: align cap computation and verify `available_memory_mb`
     parity; if memory pressure is environmental, keep parity and report.
   - GPU batch splitting: introduce a bounded batch coalesce (only if measured; keep
     route/state parity) or reduce native wake latency differences.
   - run_tool child overhead: create the Job Object lazily/once per driver, or skip job
     assignment when timeout handler can kill direct process for tools that do not spawn
     grandchildren (keep job for nvcc/cl/pch emit safety).
   - Streaming fingerprint cleanup: hash front file in 1 MiB chunks without loading it.
5. Add the phase numbers to `OVERHEAD.md` and decide whether cold-PCH parity needs code.

## 2. Transient pch_cold tool-call parity diff

The failing assertion was `parallel pch_cold tool calls`; records matched in that run,
so the driver routes/state were identical and the difference was in the fake-tool call
log captured by the test harness.

Review of the shared `FAKE_TOOL` log helper (imported from `test_hybrid_driver.py`):

- `append_log` locks a sidecar `.lock` file with `msvcrt.locking(LK_LOCK, 1)` and has
  an `except Exception:` fallback that appends the line **without holding the lock**.
- Under `--jobs 2` + parallel PCH, multiple fake tool processes append concurrently.
  With `LK_LOCK` Windows retries internally for a bounded time and can raise OSError on
  contention; falling into the unlocked fallback can lose or tear log lines. A single
  lost `emit_trace` or tool record produces exactly this symptom (calls differ, state
  records identical), and the failure was non-reproducible in two subsequent runs.
- `Harness.clear()` also unlinked only `fake_log.jsonl`, leaving a stale `.lock` file
  from the previous run; if the lock file was empty/recreated concurrently during a run
  the NUL-seed write in `append_log` is also racy.

Hardening applied in `tests/win64/test_native_driver.py` (does not edit shared
`test_hybrid_driver.py`):

- Replace the imported fake tool's `append_log` with a robust version: `LK_NBLCK`
  non-blocking lock with 5 ms retry loop up to 30 s (no unlocked fallback), and a single
  `os.open(O_APPEND | O_CREAT | O_WRONLY)` + `os.write()` of the complete JSON line while
  holding the lock, closing both handles in `finally`.
- `Harness.clear()` now removes both `fake_log.jsonl` and `fake_log.jsonl.lock`.

This preserves driver behavior and makes concurrent fake-tool logging lossless. If a
parity mismatch recurs after this change, the next step is to add a test assertion that
parses every log line and checks the exact expected call count per tool, which will
distinguish a genuine driver call-count bug from a logging failure immediately.
