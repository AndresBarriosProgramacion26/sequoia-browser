# Local performance measurements

Use the same Release arm64 build, device, OS, power mode, window size and fixture across comparisons. Record sample count, warm-up, median and p95 where meaningful. Keep cold and warm launches separate. Disclose unmeasured items. The numbers below are goals for this Mac, not guaranteed WebKit behavior.

| Metric | Goal | Measurement |
| --- | --- | --- |
| Cold launch | Under 400 ms | Instruments App Launch plus a signpost for a visible responsive window. Record first runs after restart separately from repeat launches |
| Bundle | Under 20 MB | Record logical bytes and allocated disk size of the Release .app alone |
| Idle RAM | Under 120 MB app process | Measure after 60 seconds on Start Page, then a fixed single page. Report WebContent, GPU, networking and combined footprint separately |
| Idle CPU | Under 1% | Measure a 60-second idle interval without playback or foreground activity |
| Resident tab switch | Under 16 ms | Measure selection to presented frame over 50 switches. Record evicted reloads separately |
| Layout change | Under 150 ms | Measure input to settled layout over 20 cycles. Require zero extra navigations and no state loss |
| Command search | Under 10 ms | Benchmark 100 synthetic queries over 10,000 history rows and 1,000 bookmarks. Report SQL and end-to-end timings separately |
| View lifetime | Zero leaked closed views or handlers | Open and close 30 fixture tabs, drain async work, inspect weak references, Allocations and Leaks |

Use Instruments, signposts, Activity Monitor and built-in tools. Timing the return of `open` alone does not measure interactivity. Do not claim cold samples by purging system caches. Check the system process list for other WebKit clients before attributing shared memory.

## Comparing reusable components

Use [the same selection criteria](AGENTS.md#reuse-before-implementation) for established projects and alternatives. Capture the current app or system baseline first. Compare the smallest useful integration against it using the same build configuration and synthetic workload. Report changes in resident memory, launch time, app size, relevant operation latency and transitive dependencies. Measure build time separately for development tools. Use a small representative fixture if the feature has no prior implementation.

For example, test a fuzzy matcher on the same saved queries, check result relevance before comparing latency and confirm that typing stays local. For audio, compare idle and playing CPU and listen for dropouts. Prefer the maintained option that meets the feature and resource goals with the least custom maintenance. Record tradeoffs and remove rejected trial packages.

Record the first baseline in Phase 1. Compare again after storage, blocking and media. For a miss, report the trace, suspected cause and user-visible impact. Fix regressions without dropping security, state preservation or test coverage. Reproducible leaks, lost data and unexpected reloads are functional failures. Discuss isolated timing misses with the owner before revising targets.

## Latest Phase 6.2 observed measurements (`2026-12-30`, Apple M4 arm64, macOS 15.6 / 24G84, Low Power Mode = 1, 60 Hz)

- **Signed Release bundle size (`DerivedDataPhase62FinalRelease/Build/Products/Release/SequoiaBrowser.app`):** `8.9 MiB` (`9,096 KB`) — well under the `< 20 MB` goal; zero test artifacts bundled.
- **Command search (10k history + 1k bookmarks, 100 queries, Runs 1 & 2):** SQL + decode median `3.04–3.06 ms` (`p95 4.18–4.38 ms`), fuzzy rank median `1.01 ms`, end-to-end median `4.23–4.24 ms` (`p95 4.77–4.85 ms`) — under `< 10 ms`.
- **Layout change (60 settled cycles across all 3 architectures, Runs 1 & 2):** median `10.88–11.29 ms` (`p95 12.25–13.05 ms`), zero reloads — well under `< 150 ms`.
- **Resident tab switch (`BENCHMARK_TAB_SWITCH_50` & `BENCHMARK_P61_TAB_SWITCH_50/100`, Runs 1 & 2):** `0` reloads; model select median `0.05 ms`, layout median `5.78–5.84 ms`, commit + display median `6.33–6.40 ms` (`p95 7.59–7.66 ms`), single-stage 50/100 switch median `6.71–6.99 ms` (`p95 7.27–9.21 ms`); live `CADisplayLink` presentation median `16.64–16.65 ms` (`p95 16.72–16.77 ms`), reflecting the exact 1-frame `16.67 ms` vsync quantization of the host display at `60 Hz` under Low Power Mode.
- **View lifetime & 600 s qualification soak (`R8`):** `leakedWebViews = 0` in the 30-tab memory ladder (`29/30` hibernated when enabled, `19` FDs flat) and in the `600.01 s` qualification soak (`660` cycles, `264` motion checks, `0` reloads, `0` black/frozen frames, `0` leaks at cooldown, `126.33 MiB` cooldown footprint).
- **Start Page idle (historical pre-A141 Release 3-way `B01`, `2026-12-26`, LPM=1):** `0.433% -> 0.050%` median CPU (60 s), `53 MiB` footprint, `0` WebKit helpers. **Deferred per owner 2026-12-30 Option 1 finish authorization:** fresh Release `B02`–`B26` micro-benchmark sweep, `B28` 1-hour Release soak, and `G24` 1-hour Debug soak were intentionally skipped by owner direction and are not claimed as measured on the final binary.
