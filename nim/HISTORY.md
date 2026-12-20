# Historical Nim checkpoints

Each checkpoint describes the implementation, measurements and decisions at
that time. See [SPEC.md](SPEC.md) for current requirements and [PLAN.md](PLAN.md)
for remaining work.

## Native parity and performance

Historical report names below refer to [archived Nim evidence](../archive/nim/).
For current reports see [verification](README.md#verification) and
[benchmarks](../benchmarks/README.md).

**A0–A5 verified for native runtime parity, 2026-12-18.** Restored Nim 2.2.12,
preserved the working baseline and matched all 69 source hashes. Reproduced
292 cases per mode and 66 integrations. The migrated runtime passed **549 cases
in each checked build** across 27 suites and **68 integration checks**.

Python passed all 1,823 collected cases. [Node ledger](../archive/nim/verification_parity.json):
1,312 shared pytest cases (1,687 native entries per mode), 373 mapped to native
assertions and 37 to integration checks, all verified in debug and release.
Two out-of-range integer literals have checked native differences. The 25
Python-only checks and 74 real Etcher cases are excluded from native passes.
No unresolved in-scope rows. Production bridging, Etcher and Domain remain open.
[Native evidence](../archive/nim/verification_parity_native.json) includes commands, outputs and
hashes. Source, binary, JUnit and node records were read back; document hashes
precede this status update.

[Matched release measurements](../archive/nim/benchmark_parity.json), seven samples per workload,
baseline first and then reversed order. Median ms per preloaded call:

| Workload | Before → after | Before → after (reverse order) | Allocations before → after |
| --- | ---: | ---: | ---: |
| loop-sum | 1.457 → 1.237 | 1.346 → 1.219 | 13,099 → 10,022 |
| function-calls | 2.482 → 1.872 | 2.405 → 2.005 | 22,094 → 18,022 |
| traverse-objects | 0.134 → 0.085 | 0.129 → 0.083 | 3,278 → 1,080 |

An interim call regression exposed a retained iterator argument. A named local
restored destruction; a lifetime regression checks frame and metadata release.
Local reads now bypass prototype traversal. Results, inputs and effects matched.
All 27 nesting/size/iteration combinations had zero warm scans, prepared rows
or copied rows. At depth 12, 200 statements and 100 iterations, warm row copies
fell from 21,314 to zero with 405 evaluations in both builds.

### A. Native runtime parity and full behavioral accounting

0. **A0: Reproduce the native checkpoint.** Preserve a source-matched snapshot,
   bundle and evidence. Restore Nim 2.2.12 and declared dependencies in an
   isolated build environment. Reproduce checked debug/release and integration
   results. Measure the unchanged preloaded release workloads before editing.

1. **A1: Inventory and baseline.** Collect all current `tests/` node IDs, including
   `tests/legacy/`, parametrizations, documentation assertions and failure cases.
   Read `tests/legacy/INVENTORY.md` for the earlier behavioral migration; archive
   references fill contract gaps but are not another executable interpreter.
   Run the full Python suite with its declared dependencies, preserve JUnit, source
   identifiers and any existing failures. Record a compact node-ID mapping to shared
   pytest executions or concrete native equivalents, with unresolved cases visible.
   Do not infer coverage from module names, exports or the 105-case fixture corpus.
2. **A2: Exercise the actual Nim evaluator from pytest.** Add the smallest test
   transport over the existing Evaluator so source, results, errors and effects can
   be checked from Python. Reuse the relocated-build fixture and native entry APIs.
   This is a conformance harness; production wrapper packaging and application RPC
   belong to B. Keep the same SLIP source, setup intent, meaningful assertions and
   multi-call state. Prefer shared runner fixtures over extracting only successful
   parametrizations into another snapshot. Preserve default/opt-out I/O behavior.
3. **A3: Adapt construction, not behavior.** Tests that construct Python Scope/Code
   objects, retain callable identity, inject Python async functions or monkeypatch
   Python internals need executable native-boundary equivalents. Keep the original
   Python assertions and identify the precise Nim assertion/mechanism that covers
   each behavior. Python-specific implementation/package checks remain explicitly
   Python checks; they cannot be counted as Nim passes. Native equivalents must
   preserve identity, once-only access, warm preparation, errors and ownership.
   JSON snapshots alone cannot verify live references or executable-value identity.
4. **A4: Migrate by subsystem.** Reproduce failures first. Keep the parser,
   shared grammar, native services, CLI, embedding and single pop evaluator.
   Adapt affected callers together. Replace conflicting old native expectations
   only where the approved SPEC changed; retain their remaining assertions.
   - Bind actual call positions and consume through bound pipe boundaries.
     Remove arity-driven grouping, runtime regrouping, generic arity scans and
     unnecessary ranking. Check bare/grouped callees, assignment binders,
     lazy controls, live operands, errors, effects and overload extension.
   - Fix Code ownership and nested preparation. Edit a bound `[1]` to `[99]`:
     visible value, execution and raw source must give `[99, 99, 1]`.
     Check repeated saved-row edits, captures and independent literals.
   - Migrate mapping identity, metadata, overlays, prototype traversal,
     paths, schemas and public commands. Verify alias writes, safe cycle
     rejection, filtered targets, per-receiver slices and direct iteration.
     Remove snapshots, pre-scans and detached host conversion.
   - Close remaining applicable differences across syntax, strings, binary,
     reflection, refs/examples, Outcomes, effects, diagnostics, files, HTTP,
     modules, codecs, cache and I/O ownership. Keep real integration checks.
5. **A5: Close the conformance gate.** Run all mapped behavioral assertions against
   Nim in checked debug/release builds, the existing native suites, real CLI and
   resource/job/public boundaries. Reconcile every collected Python case with its
   executed result/native equivalent or an explicitly agreed contract difference.
   Save commands, raw failures, exact counts, source/compiler/dependency/binary IDs
   and read back the final evidence. No uncovered in-scope behavior, blanket
   skips, automatic xfails or weakened assertions may be hidden by a green subtotal.
   Compare seven matched release samples and allocations with A0, checking
   results, inputs and effects. Trace binding versus execution. Vary nesting,
   block size and iteration count: passing an untouched block must not scale
   with its syntax size; stable warm loops must not rebind. Investigate and
   explain repeatable regressions. No speed multiplier or call-count quota.

**Gate A:** reconcile every Python node ID. Require passing shared executions
or traced native equivalents for every applicable behavior in both modes.
Separate Python-only checks, specifically verified native differences and
genuinely blocked Etcher/process cases. Record reasons and precise assertions.
Test native integer/overflow and byte text, same-size mapping key replacements
and equivalent error meaning/location rather than Python wording. Surface new
conflicts or dependency defects; do not assume further exceptions.

This milestone stops at native parity. Real datastore and production process
cases remain open, not passes. Check in-memory identity and host behavior now.
Do not implement B–D or claim full integration conformance in this increment.

### Native performance increment: startup and warm calls

Use the A5 runtime as baseline. Follow SPEC “Parser lifetime and session
isolation”, “Closed execution model” and “Approved allocation profile and
borrowed supplied arguments”.

1. Compare current Python and Nim call paths. Attribute the 18,022 allocator
   events in a warm `function-calls 1000` invocation. Reconcile counts with
   the original workload. Compare `total: increment total` with `total: total + 1`
   in otherwise identical loops to separate call costs from loop overhead.
2. Reduce fresh Evaluator startup time and warm allocation counts. Measure
   fingerprinting, standard-library loading and first execution separately.
   Preserve the pop evaluator, argument ownership and observable frame identity.
3. Reuse a native pytest process across compatible cases with fresh isolated
   sessions. Keep real process boundaries for startup, environment, CLI, cache
   and shutdown tests that require them. Verify reload, isolation and cleanup.
4. Repeat Gate A. Report serial compiled-suite and shared pytest times apart
   from builds, integration checks and parallel runs. Compare seven matched
   release samples and allocations on the three unchanged workloads. Verify
   results, inputs and effects. Show both cost reductions and explain regressions.
   Eight seconds and 10× are reference points, not acceptance thresholds.

**Completed.** [Seven-sample measurements](../archive/nim/benchmark_sessions.json) against
the 82-source A5 snapshot. Checked release medians, milliseconds per warm call:

| Workload | A5 → current | A5 → current (reverse order) | Allocations |
| --- | ---: | ---: | ---: |
| loop-sum | 1.315 → 1.218 | 1.315 → 1.157 | 10,022 → 6,018 |
| function-calls | 2.070 → 2.009 | 2.067 → 1.881 | 18,022 → 14,018 |
| traverse-objects | 0.0868 → 0.0910 | 0.0941 → 0.0851 | 1,080 → 972 |

Traversal's 5% slowdown reversed to a 10% gain with run order. Both versions'
sample ranges overlap across runs; no repeatable traversal speedup or regression.
Results, inputs, effects and all 30 warm work traces matched A5.

With the parser loaded and worker disabled, creating and closing an isolated
Evaluator fell from 31.8–34.3 ms to 0.121–0.122 ms. The fingerprint is read
from the parser (~30 ns vs 22.7–22.8 ms); copying unbound library syntax took
0.089 ms vs 9–11 ms for serialized restoration. First `1 + 2` after creation
took 0.41–0.42 ms vs 0.85–0.89 ms. Process startup still pays for parser load
and the first library restore. Checkout preparation includes different filesystem
paths (Linux snapshot vs mounted checkout); use relocated probes for process
comparisons. Zero-script launch varied from 75 → 111 ms in separate batches
to 116 → 96 ms in 14 alternating pairs. Twenty independent one-script sessions
took 1,824 → 110 ms with process reuse. No isolated launch speedup claimed.

[Gate A](../archive/nim/verification_sessions.json): 550 native passes per mode, 68 integrations,
1,823 Python passes and the identical A5 node ledger, including 1,312 shared passes
and 1,687 entries per mode. Serial compiled suites: release 29.14 → 12.79 s,
debug 123.36 → 22.54 s. Shared pytest excluding builds: release 184.85 → 48.22 s,
debug 458.68 → 54.85 s. Including builds the shared commands took 155.80 and
122.48 s respectively. Native verification including builds took 723.84 s,
including 158.87 s of integrations. Build jobs overlapped; no parallel-suite
timing is included in serial figures. Release probe RSS stayed at 17,728 KiB
from 100 through 1,000 closed sessions with background I/O off.

#### Warm allocation investigation

The A5 Python profile of `function-calls 1000` records 6,007 evaluations,
4,003 operand collections and 1,001 `Sig.frame` calls. Python caches adapters
and preparation but still uses `prepared[::-1]`, argument lists and fresh Scopes.
Nim retains callable-specific readers, borrowed supplied inputs, owned argument
sequences, shallow reversals and fresh method Scopes. Neither runtime needs to
reprepare the loop. Python call counts are not allocation measurements.

Native allocator events per invocation, seven identical samples at each size:

| Operation | A5 inline | A5 increment | Optimized increment |
| --- | ---: | ---: | ---: |
| Frame and metadata | 4 | 4,004 | 4,004 |
| Parameter bindings | 2 | 2,002 | 2,002 |
| Reversed expression | 3,005 | 4,005 | 4,005 |
| Owned arguments | 3,003 | 4,003 | 4,003 |
| Assignment location | 2,002 | 2,002 | 0 |
| Store | 2,004 | 2,004 | 2 |
| Block literals | 2 | 2 | 2 |
| Total | 10,022 | 18,022 | 14,018 |

`nim/tools/session_costs.nim` changes only the loop name and `total: increment total`
to `total: total + 1`. At 0, 1 and 1,000 iterations the call adds exactly eight
events per iteration: six for the frame and bindings, one reversal and one argument
sequence. Ordinary name assignment now borrows the prepared key through `store`
instead of copying it into a Location and back out through `keyName`. The two
remaining stores allocate the initial local names. The optimized inline loop uses
6,018 events. Leading pipes retain the old-value read and alias rules.

For `loop-sum`, direct counters at 0, 1 and 1,000 iterations give 18, 24 and
6,018. Each turn adds three reversals and three owned argument sequences for
`<`, `+`, `+`. A separate flat CPU profile across 12,000 invocations sampled
27.8% in generated copy/sink/destroy helpers for the 24-byte `SlipValue`,
6.1% in raw allocation/deallocation and 1.9% in `nativeAdd` and `nativeLt`.
These are self-time samples, not predicted savings. Warm CPython 3.12.11 uses
local slots, `COMPARE_OP_INT` and `BINARY_OP_ADD_INT` on the direct Python
benchmark. SLIP uses name lookups and ordinary captured calls for these operations.

#### Native position-based stack

The user subsequently approved positional consumption in Nim, superseding
the earlier reverse-copy constraint for Nim only. Python keeps its list:
the experimental Python stack increased elapsed time on all three workloads.
Nim's `Stack` holds the current preparation, row and position. `pop` advances
one position; nested calls and replayed updates have independent positions.
Only callbacks requesting a writable sequence need a private pop-last tail.
Owned argument sequences and the existing evaluator remain in use.

[Checked release results](../archive/nim/benchmark_position.json), seven warm samples in
each run order after compilation. Elapsed time fell 13.4–16.4% for loop-sum
(6,018 → 3,013 allocations), 6.4–8.7% for function-calls (14,018 → 10,013)
and 5.8–7.1% for traversal (972 → 834). Earlier runs during builds had mixed
traversal timings and are retained separately in the report. All 30 work
traces matched. Verified 552 tests in each native mode, 1,312 shared release
cases and 68 integrations, including private stack edits and error cleanup.

## Verified checkpoint: nondeferred native functional surface

The user requested finishing functional work. Contract: SPEC "Approved functional
completion", its linked Python contracts, language guides and current executable
tests. The goal is a usable standalone/native embedding implementation of the
nondeferred language, preserving the one prepared pop evaluator and native defaults.

1. Inventory Python/native exports and documented forms; verify the 131-per-mode,
   12-CLI checkpoint. Record coverage by capability and retain historical evidence.
2. Complete strings/common-margin layout, ordinary numeric/text/collection helpers,
   symbolic printing/reflection/inject/splice, signatures and typed binary literals.
   Verify source round trips, live prepared operands, identity and native boundaries.
3. Complete schema inheritance/defaults/nested errors, refs/cells, example/test APIs
   and signature/public markers using ordinary values/getters/callables.
4. Complete native codecs, file/HTTP resources, scheme-path metadata/continuations,
   module isolation/shadows/cycles and unbound Code caching. Verify with disposable
   files and loopback HTTP, once-only effects and borrowed/owned cleanup.
5. Complete native host data/object hydration and public commands, explicit I/O jobs
   and lifecycle/opt-out. Exercise the public native API and real embedding examples;
   pending futures fail immediately and workers never execute local SLIP Code.
6. Run functional compatibility inventory, all native suites debug/release, real CLI
   and boundary checks; inspect scoped ownership/execution risks, save/read back final
   fingerprints/results and reconcile docs. Surface any actual blocking design choice.

Status: this checkpoint's six steps are complete; full Python-suite conformance
was not established. **292 native cases pass in debug and 292 in release**
across 20 suites, with overflow/bounds checks enabled on Nim 2.2.12/Linux amd64.
**66 real CLI/integration checks pass**: 12 relocated CLI, 20 loopback HTTP/borrowed
ownership, 8 cross-process cache, 24 external I/O jobs and 2 relocated public-command
checks. Cache/jobs/public embedding and borrowed-client cases exercise both build
modes. Public schemas also pass an independent JSON Schema validator.

`verification_functional.json` saves the final commands, raw outputs/counts, export
inventory and source/binary/bundle fingerprints. Independent read-back verified all
69 source hashes, 86 native/bundle artifact hashes, suite totals and the JUnit result,
including zero skipped/failed boundary checks. The contract-document hashes capture
the verification-time documents; PLAN/README completion prose was reconciled after
the gate. Scoped source inspection covered ownership/shutdown, worker reentry,
prepared command calls, exception context and unbound cache restoration.

The checked compatibility corpus now passes all 105 Python examples. Native exports
total 172, including all 144 recorded Python names; presence alone is not conformance.
The initial 58-pass/47-fail corpus and 54 absent names remain recorded in
`verification_functional_baseline.json`. Fixtures are reproducible with
`tools/generate_functional_fixtures.py`. One target-native difference is explicit:
an ordinary integer literal above native `int` range is rejected, even inside u64.

Completed capabilities:
- Common-margin multiline strings, native numeric/text/data helpers, typed binary
  streams, source printing/inject/splice, editable signatures, schemas/defaults/
  nested validation, refs/cells and explicit example testing.
- Native JSON/YAML/TOML codecs and formatted effects; file/HTTP resources with
  once-only metadata/payloads, query continuations, retries, full/protocol responses,
  borrowed ownership, reusable connections and shared owned cookies/session.
- Isolated source-ordered modules, fresh shadows, relative source directories,
  diamond-load reuse, retryable failures and cycle errors. Unbound Code caching uses
  native marshal, content/pipeline identity, native locks, atomic publication and
  last-path cleanup under `transformed-nim`. Executable fields/non-tree references
  are rejected before restoration; unavailable/corrupt storage remains best-effort.
- Existing Evaluator direct and per-call result APIs, isolated effects, native
  host gateway identity and explicit as-slip conversion preserving shared graphs/
  cycles. User-selected native host values retain identity across parent replacement;
  generated prototypes and captures remain runner-local.
- Public discovery/signature-derived JSON schemas, literal-only source conversion,
  direct prepared JSON calls, native host arguments, command hydration, guards,
  overloads, ID specificity, rest arguments and collision-safe parameter names.
- Source/call-chain diagnostics through native exception context, preserving native
  exception classes, imported/cached source locations and single-error effects.
  Checked native overflow propagates directly and is captured by result/Outcome APIs.
- One native I/O worker with cancellable Chronos Futures, 32 active slots and at most
  128 outstanding jobs. Noncapturing native async operations exchange JSON data;
  local Code stays on the host thread. Pending collection fails immediately.
  Foreground waits do not pump host callbacks. Worker-free opt-out, cancellation,
  owner-thread/closed guards and owned descriptor/transport shutdown are verified.

Known external codec limitations, agreed to remain unpatched: toml_serialization
0.2.20 emits invalid apostrophe escapes (`\'`), independently rejected by Python's
tomllib; NimYAML 2.2.1 can lose explicitly tagged cyclic aliases. Ordinary-data
formats pass; invalid decoder graphs are rejected. Arbitrary cyclic YAML round trips
were an exploratory expectation, not codec acceptance. The rejected parsetoml probe
is removed. `verification_functional_resources.json` retains the earlier successful
273-per-mode/34-boundary resource checkpoint as historical evidence.

Next action: the active conformance/interoperability plan above supersedes this
checkpoint's completion as the overall delivery target. Local task/sleep, resolver
authority, general remote RPC and inferred signatures retain their deferrals.

## Completed: remaining local optimizations except candidate 9

The user selected all remaining small/compiler-dependent candidates except 9.
Contract: SPEC "Approved remaining local optimizations", existing native value,
assignment/query, preparation/dispatch and borrowed-argument contracts. Preserve
the reversed-copy/pop evaluator; no positional consumption or new execution model.

1. Recover complete affected sources/contracts and verify the 118-per-mode/12-CLI
   checkpoint. Freeze a fresh source/binary baseline and seven warm samples plus
   cross-checked native allocation counts on unchanged real workloads.
2. Implement 12–15 and 17–19: literal i-strings, native table copies, output capacity,
   temporary removal, native key iteration, once-only reads and immediate pipe calls.
   Preserve outer/nested ownership, error order, iteration and getter boundaries.
3. Inspect generated C and implement 11/16 plus compiler-dependent constructor
   inlining, integer power and lazy empty bindings. Verify per-target RHS replay,
   captured/live composite types, native overflow behavior and table growth/ownership.
   Confirm the fallback-getter optimization is already present.
4. Run focused regressions and all native suites debug/release, real relocated CLI,
   seven matched warm samples and allocation counts. Review consequential ownership
   and dispatch changes; inspect generated code where needed to establish removal.
5. Independently read back saved fingerprints, samples/counts and report arithmetic;
   reconcile README/SPEC/PLAN. Preserve historical checkpoint reports.

Status: complete. **131 native tests pass in debug and 131 in release**, across
twelve suites, plus **12 relocated-bundle CLI checks**. Twelve new behavior cases
passed before runtime edits; the final thirteen cases also verify retained literal
i-strings, extreme integer exponents, metadata defaults and JSON/display boundaries.
Path, prepared/capture, effects/control and borrowed-argument suites remain covered.

Implemented all selected candidates:
- 11: move the assignment stack into one owned working sequence; only per-target
  pipe replay copies it. The caller's stack is empty before RHS getters execute.
- 12: hole-free double quotes become literal i-strings after normal decoding/layout.
- 13: native dictionary/local Scope binding-table copies. Scope metadata remains an
  overlay to preserve constructor defaults and canonical metadata order.
- 14–15: reserve known capacities through collections, symbolic copies/preparation,
  constructors and JSON/display; remove list-scalar/filter singleton and emit-slice
  temporaries without changing callback iteration or shallow snapshots.
- 16: score retained composite members directly; definition-time type capture still
  copies/resolves annotations. Generated-C inspection found an implicit member-seq
  iterator snapshot, which was removed using indexed traversal before final checks.
- 17–19: native mapping value/key iteration, once-only repeated conversions/parent
  reads, and pipe target resolution without a discarded invocation wrapper. A source
  inspection refinement preserves invalid nested-pipe behavior without reading it.
- Compiler-dependent items: inline none/int/bool/float constructors and isFunction/
  isPiped; native integer power by squaring; native lazy empty Scope binding storage.
  The fallback-getter optimization was already present and is confirmed.

Native ORC events and uninstrumented seven-sample warm medians:

| Workload | Events before/after | Fewer events | Time before/after | Less time |
| --- | ---: | ---: | ---: | ---: |
| loop-sum | 14087 / 10083 | 28.4% | 1.386900 / 1.164178 ms | 16.1% |
| function-calls | 22082 / 18078 | 18.1% | 2.108140 / 2.000972 ms | 5.1% |
| traversal | 2891 / 2784 | 3.7% | 0.119177 / 0.105525 ms | 11.5% |

Compiler, native checks/default ORC, unchanged algorithms/fixtures, results, inputs
and effects match. Plain/attributed totals agree in all seven samples. Reversal
counts remain 3005/4005/138; supplied temporary counts remain zero. Lazy bindings
defer the backing allocation until first insertion: that later cost belongs to the
"other" profile category, so reduced constructor counts are not all removed events.
These are event counts, not bytes or peak memory. Individual changes are not timed
separately. Primary before/after timing ranges do not overlap. A reverse-order
binary replay confirms gains (1.394505/1.150600, 2.092703/1.932107 and
0.116949/0.103880 ms before/after), retaining the primary runs in the table above.

Immutable sources, binaries and raw probes are under
`/tmp/opencode/slip-nim-remaining-20261027/`. `candidate-checked/` is final;
`candidate/` retains the intermediate member-iterator version. Generated C confirms
assignment moves with independent query replay, no composite graph/member-seq copy
during scoring, direct native table copies and wrapper-free immediate invocation.
All six selected helper call/jump counts drop to zero in final disassembly.
The native empty-table probe confirms one reference event, zero empty-read events,
one first-insert event and normal growth, versus two eager construction events.

`benchmark_remaining.json` saves fingerprints, all raw samples, comparisons/replays,
native table and compiler evidence. `verification_remaining.json` saves final
source-matched suite/CLI/bundle results. Separate read-back checks verify current
sources/binaries, historical fingerprints, raw statistics/attribution, generated code
and report arithmetic. Scoped source inspection covers ownership, capture/dispatch,
collection iteration, errors and native numeric behavior. Lint and whitespace checks
pass. Candidate 9 remains excluded; Python publication remains paused.

## Completed: allocation profile and borrowed supplied arguments

The user approved the next conditional increment. Sources: SPEC "Approved allocation
profile and borrowed supplied arguments", current `NativeFn`/`ArgumentReader`/`invoke`
contracts, prepared/call/fast-path regressions and unchanged warm workloads.

1. Verify the 112-test/12-CLI checkpoint fingerprints; capture immutable current
   source and a fresh baseline. Use native ORC allocation counters in disposable
   copies to attribute supplied temporaries, reversed expression copies and Scopes.
   Cross-check instrumented versus ordinary total counts. End profiling when that
   attribution supports or rejects the proposed argument-boundary change.
2. If supported, use borrowed `openArray` only for supplied arguments/`invoke`, with
   owned reader output and unchanged `NativeFn`. Replace small supplied sequences at
   pipe/callback sites with stack arrays. Preserve the pop evaluator and common calls.
3. Verify empty/stack-array/sequence/slice inputs, retained argument lifetime, source
   mutation during argument reads, lazy branches, returns, identity and arity. Run all
   native suites debug/release and the real relocated CLI; compare seven warm samples.
4. Review the concrete ownership/call boundary, verify saved profiles/source/binary/
   timing results, and reconcile documentation. No other optimization is selected.

Status: complete. **118 native tests pass in debug and 118 in release**, across
eleven suites, plus **12 relocated-bundle CLI checks**. Six new cases cover native
arrays/sequences/slices/empty views, retained argument ownership, source/stack alias
mutation, lazy getter data and nested callback identities. The owned `NativeFn`
interface and reverse-copy/pop evaluator are preserved.

Native ORC allocation counts per warm call:

| Workload | Total before | Supplied temporaries | Reversal | Scope | Total after |
| --- | ---: | ---: | ---: | ---: | ---: |
| loop-sum | 17088 | 3001 | 3005 | 5 | 14087 |
| function-calls | 25083 | 3001 | 4005 | 5005 | 22082 |
| traversal | 2943 | 52 | 138 | 5 | 2891 |

Supplied temporary allocation events fall to zero, removing 17.6% / 12.0% / 1.8%
of total allocation calls. Reversal, Scope and other categories are unchanged.
Ordinary and attributed probes match total counts in all seven samples. Counts are
events, not allocated bytes; probe instrumentation stays in disposable copies.

Uninstrumented seven-sample warm medians before/after (ms) are 1.499574/1.418931,
2.322004/2.307940 and 0.127611/0.124958. Loop-sum improves; function-call/traversal
ranges overlap, so those small median differences are not firm gains. Native
checks/default memory management, workload source, results, inputs and effects match.
Immutable snapshots/probes are in `/tmp/opencode/slip-nim-borrowed-20261027/`.
An initial candidate attribution build had an instrumentation-only replacement error;
`candidate-checked/` holds the corrected profile, with identical runtime source.

`benchmark_borrowed.json` records raw profiles/timings, source/binary IDs, ratios and
generated-C inspection. `verification_borrowed.json` records the final source-matched
suites and CLI bundle. Independent read-back checks pass. Generated C confirms
pointer/length supplied views, owned reader output to `NativeFn`, and local arrays
instead of singleton/pair sequence payloads at pipe/callback sites.

Scoped architecture `ses_e82d76a32ffefaPza4Xp72Btk7` and behavior
`ses_e82d76a22ffe8igegc6SWePVkM` reviews are clear. Reviewers read current source and
the exact before/after change contract; they executed no tests or benchmarks and did
not independently inspect the historical snapshot. At that checkpoint no further
optimization was selected; the subsequently approved batch is recorded above.
Python publication stays paused.

## Completed: common-path allocation reductions (first eight candidates)

The user approved the proposed bounded performance increment. Contract:
[SPEC.md](SPEC.md) "Approved common-path allocation increment" plus existing call,
Scope, query and copy contracts. Preserve native types/checks, captures and the one
reverse-copy/pop evaluator. No positional evaluator or borrowed-argument amendment
is selected by this approval.

1. Capture an immutable snapshot/binary and fresh seven-sample baseline for unchanged
   `benchmarks/python_overhead.slip`; verify current acceptance fingerprints.
2. Group A: skip old-value lookup for ordinary data; direct prepared plain-name
   getters/setter locations; live sole-untyped-unguarded-method dispatch shortcut.
   Verify prepared/capture/name/assignment/dispatch cases, then measure workloads.
3. Group B: select inherited effects before allocating; initialize Scope metadata
   for its three entries. Verify standalone/parent/caller ownership and metadata
   identity/growth, then measure workloads.
4. Group C: reserve bounded argument capacity; fixed if branch slots; flat one-name
   foreach snapshots/native mapping pairs. Verify receiving-arity/pipe boundaries,
   selected-only branches, mutations during iteration, empty inputs, destructuring
   timing and callable identity; then measure workloads.
5. Run all native suites debug/release and real relocated CLI checks; obtain scoped
   common-path/call/iteration review. Inspect generated code where allocation removal
   needs confirmation. Verify saved source/binary/statistics evidence and update docs.

At that checkpoint: **112 native tests pass in debug and 112 in release**, across ten
suites, plus **12 relocated-bundle CLI checks**. Fourteen new regressions preserve
live names/extension/guards/annotations, effects/metadata, argument/branch boundaries,
shallow snapshots, collection mutation and destructuring failure timing. They passed
before their corresponding optimizations and in the final build.

| Warm workload | Baseline | Group A | Group B | Final Group C | Baseline/final |
| --- | ---: | ---: | ---: | ---: | ---: |
| loop-sum | 2.747285 ms | 1.605878 ms | 1.594831 ms | 1.547934 ms | 1.775x |
| function-calls | 4.251573 ms | 2.833323 ms | 2.502344 ms | 2.394583 ms | 1.775x |
| traverse-objects | 0.146958 ms | 0.129752 ms | 0.133673 ms | 0.135530 ms | 1.084x |

Native Nim 2.2.12 release/default memory management and overflow/bounds checks are
matched. Each immutable source/binary/report under
`/tmp/opencode/slip-nim-fastpaths-20261027/` uses unchanged real workloads, three
warmups and seven checked warm samples. Current Group C reserves required/supplied
argument capacity; `group-c/` retains its earlier maximum-capacity experiment, while
`group-c-final/` matches the final implementation and table above. Small staged
timing differences overlap run variability. One later baseline/final replay also
confirms gains; the primary comparison retains the original seven-sample reports.

`benchmark_fastpaths.json` retains the four selected stages, all raw samples and
source/binary IDs, confirmation runs, ratios and generated-C inspection hashes.
`verification_fastpaths.json` records that checkpoint's source-matched suites and CLI bundle.
Read-back checks verify their source/binary fingerprints, counts and arithmetic.
Generated C confirms direct required-capacity reservation, standalone-only effects
allocation, three-entry metadata initialization, fixed if slots and one flat foreach
snapshot without per-item singleton sequences.

Scoped architecture `ses_e832ab1ddffeIU2eQ93KWPQdZg` and behavior
`ses_e832ab1b1ffe7tXJ77OVQDuLzv` reviews are clear, including the final capacity
refinement. Reviews compared the pre-edit source and current implementation; they
were source-only. User-authorized temporary baseline review copies were hash-checked
and removed afterward. Further optimization candidates require separate selection;
the positional evaluator remains a proposal. Python publication remains paused.

## Completed: ordinary CLI, query mutations and collection helpers

The user approved the normal interface: `slip file.slip` runs a file and `slip`
starts a persistent REPL. Remove the prototype root/evaluation/parser switches.
Use executable-relative bundled grammars/native Koine library and compiled-in
shared root source; retain explicit parser loading for grammar fixtures.

1. Implement the public `slip` entrypoint, native package build/bundle, ordinary
   display, ordered effects, persistent REPL, error recovery and clean exits.
2. Test the real relocated bundle from unrelated directories, file/explicit stdin
   execution, no-argument REPL persistence, EOF/interrupt/error behavior, missing
   files, and callable data. Run neighboring native suites.
3. Continue with original-target query mutations and basic native collection
   helpers, with once-only query/bounds/RHS checks and source-order results.
4. Verify debug/release conformance, review the consequential mutation boundary,
   and record current evidence/docs without relabeling old benchmark checkpoints.

At that checkpoint: all four steps complete. **98 native tests pass in debug and
98 in release** across nine suites. **12 real relocated-bundle CLI checks pass**, including REPL
persistence, effect/error recovery, EOF and native interrupt exit. The shared grammar
correction passes the full **1,478-test Python suite** (111.80 s, RuntimeWarnings
treated as errors). Scoped lint and whitespace checks pass. Checkpoint source/binary/
bundle hashes, raw suite outputs and JUnit checks are in `verification_paths.json`.
The 70-test rewrite/timing evidence below identifies the preceding source checkpoint.

The mutation increment resolves one native container/key for ordinary paths and
creates target sequences only for selection branches. Nim's internal result variant
distinguishes one coordinate, a final native slice and multiple coordinates; it is
path-operation data, not executable instructions. Preserve whole-slice replacement,
per-target pipe updates, scalar broadcast versus elementwise lists, explicit call's
single supplied-value semantics, reverse-index deletion and once-only metadata.
Basic helpers in this increment are keys/values/items, sort/zip/update/copy, using
native container operations and local-only Scope enumeration.

Baseline: 15 of the 16 new path/helper tests fail on unsupported behavior; relative
setters/identity protection already pass. A computed lower slice bound is consumed
as an assignment by the shared grammar in both runtimes. The user explicitly
approved fixing that grammar defect with Python/native parser regressions. Keep
the syntax correction in the grammar, then exercise both bounds' once-only behavior
through the real query mutation test. Copy is shallow: detach the outer container
and local Scope bindings while retaining nested values and prototype identity.

Implemented and verified:
- Ordinary paths remain direct; only query branches allocate selected targets.
  Selected entries retain read values through scalar filters, including getter-backed
  list entries. Computed string keys use the same pluck route as named fields.
- Prefixes, keys and bounds execute once; scalar/vector RHS evaluation, per-target
  pipe argument effects, empty selections and stable original coordinates are covered.
  Final list slices resize natively; nonfinal slices retain original field addresses.
- Explicit setters replace incoming data unchanged, including callable identity.
  Ordinary definition assignment/destructuring retain generic-method merging.
  Relative setters can create missing current-item fields.
- Deletes retain ancestors, preserve original indexes/results and execute prepared
  metadata once with local bindings and caller-owned effects.
- Native mapping enumeration, shallow copy, replacement update, sort and zip pass
  value/reference/prototype checks. No second evaluator or runtime AST repair added.

Scoped reviews: architecture `ses_e83f6710effe5vpsQ1LVV7xBh3` and behavior
`ses_e83f670f4ffeGNX5EizhRoPZcb`. All concrete findings were corrected and closed by
source review; reviewers did not execute tests. Parent verification includes the
computed pluck/relative-setter/callable-identity/getter-value regressions.

Python publication remains paused for user testing. Its previously built 0.3
wheel/sdist predate this approved shared-grammar correction and require rebuilding
and installed-artifact verification when that release work resumes.

## Completed: fresh native execution foundation

Contract: [SPEC.md](SPEC.md), explicitly approved by the user. Use the Python 0.3
six-concept prepared-list model with Nim target-native int/float/string, byte text
positions and native operations/build checks. The approved first milestone is the
fresh core, shared-root bootstrap and unchanged three warm workloads.

Steps complete:
1. Recovered original source/toolchain and reproduced the old root-loading failure.
2. Replaced the stale flat-AST/fixed-int64/code-point specification with the approved
   native platform and synchronous prepared-execution contract.
3. Rewrote symbolic values/conversion, binding, native invocation and evaluation as
   one coherent path. Removed the old AST walker, global active evaluator and
   per-render parser. Native Koine and the existing build setup remain in use.
4. Bootstrapped current root and preserved the meaningful original cases. Added 28
   prepared/capture/call/binder/Scope/Code/guard/native-boundary regressions and two
   actual workload checks. Refreshed the 76 parser fixtures and shared-root AST.
5. Verified all eight suites: **70 tests pass in debug and 70 in release** on Nim
   2.2.12/Linux amd64. Three standalone CLI checks pass with an empty PATH, covering
   ordered stdout/value output, callable data and clear error exit. Python fixture
   generator lint and scoped whitespace checks pass.
6. Measured/read back seven-sample warm reports and source/build evidence. Scoped
   architecture/behavior findings were reproduced, corrected and source-reviewed
   closed; reviewers did not execute the tests. Runtime/CLI source totals **1,837
   physical lines**, including comments and blanks.

## Previous foundation checkpoint: verification and measured results

- `verification.json`: exact suite outputs/counts, commands, binary/source hashes
  and standalone CLI checks. `benchmark_results.json` is the actual release Nim
  run; `benchmark_python.json` is a fresh installed Python 0.3 run.
- Both execute unchanged `benchmarks/python_overhead.slip` with identical generated
  inputs, checked outputs 499500/1000/[26, 533], unchanged inputs and empty effects.
- Warm invocation only, three warmups, calibrated >=100 ms batches, seven samples;
  construction/loading/validation/profiling/cleanup excluded. Default native checks
  remain enabled in the measured release build; int/float are 64-bit on this target.

| Workload | Python 0.3 median | Nim release median | Python/Nim |
| --- | ---: | ---: | ---: |
| while sum, 1,000 iterations | 20.278 ms | 1.980 ms | 10.24x |
| 1,000 increment calls | 30.911 ms | 3.315 ms | 9.32x |
| 40-object traversal | 1.804 ms | 0.120 ms | 15.05x |

Acceptance inspection confirms retained native callable identity and shallow-pop
execution. Tests poison symbolic source and remove the parser before warm calls,
retaining correct live operands and interpolation. Per-call binding state is not
introduced. Definition merging is separate from incoming-value binding; reference
dictionary keys retain native ownership. Assignment RHS heads share the ordinary
binding rules, preserving local binder shadowing and callable alias/update behavior.

Reviews: `ses_e84654668ffeMiaJ8JA9oK6LDZ` (architecture),
`ses_e8465464dffeEqf6MidkclZs70` (behavior). Closed findings cover member/RHS binder
discovery, composite prototype capture, variant-input validation, mapping generic
assignment and replacement of callable loop bindings. Saved-artifact verification
checks source digests, raw statistics and fresh native workload execution.

## Scope after the native functional checkpoint

The checkpoint implemented the native language/library, resources/cache, host/public
embedding, source diagnostics and external I/O jobs covered by its recorded tests.
Complete Python-suite conformance and process/shared-datastore interoperability are
the active plan above; the checkpoint does not establish their acceptance.
Local tasks/sleep, resolver/this authority, remote RPC and implicit example synthesis
remain deferred. Candidate 9 positional consumption remains excluded.

Historical prototype records follow below. Python
release publication remains paused for user testing; no Git staging or release
operation is part of this rewrite increment.

## Archived rewrite preparation

The user approved a fresh runtime following Python 0.3's six-concept prepared-list
model and explicitly selected Nim's native target/types/operations. Contract:
[SPEC.md](SPEC.md). Reuse external native Koine, build setup and applicable tests.
The first milestone is the coherent core, shared root and unchanged warm workloads;
wider integration remains subsequent work, not implicit full Python parity.

1. Recover current source/contracts and toolchain; reproduce old-root incompatibility.
2. Record approved native platform and execution contracts (complete).
3. Replace value/symbolic/binding/evaluation boundaries together. Use native procs,
   sequences and ordered mappings, explicit Scopes/effects, one argument/call path.
4. Bootstrap current root; retain meaningful original assertions and add regressions
   for capture/live data, callable groups/arguments, dynamic binders, scopes, guards,
   Code edits/identity, native integers/UTF-8 byte operations and no warm conversion.
5. Run native parser and runtime suites in debug/release, standalone CLI and exact
   workload parity. Measure seven warm release samples versus Python 0.3; read back
   source/build/statistics evidence. Obtain scoped critical-path/behavior review.
6. Record verified support, remaining integration and next action; assess the whole
   model for material avoidable machinery before declaring the increment complete.

Active step: 3. Nim 2.2.12 is available from the pre-existing archive extracted under
`/tmp/opencode`; no system installation is needed. The old shared-root test fails
before its suite on `Cannot look up member meta on vkFunction`, confirming that its
historical root result below no longer describes current source. The old prototype
used runtime operator lookup, a global active evaluator and per-render parsing.
Those mechanisms are being replaced, not retained behind another execution path.

Acceptance checks distinguish the selected mechanism from an AST-walker surrogate:
prepared native callable identity and list reuse; no parse/bind work on warm calls;
current shared root uses native core-bind/core-execute; native target numeric/text
rules; matching workload results 499500, 1000 and [26, 533], unchanged inputs and
empty effects. Root loading does not claim unimplemented resource/host integration.

## Historical prototype status

Agreed direction and interpreter architecture are recorded in [SPEC.md](SPEC.md).
The parser integration gate, minimal execution slice, basic functions/dispatch,
basic control flow/scopes, shared root-library loading, interpolated strings,
structured Outcomes, and captured effects are complete. Full runtime semantics
remain pending.

Python reference baseline: **1,328 tests passed** with Koine **0.11.0** after the
native-membership and membership hot-path changes. This is reference evidence, not
verification of a Nim runtime.

## Parser integration gate

Status: complete. Native Koine is consumed through its Nim package at
`/mnt/x/mabandits/code/koine/nim`, with `KOINE_NIM_PATH` available as an override.

Implemented:

- `nim/slip_nim.nimble`, `nim/config.nims`, and a minimal library/CLI layout.
- `slip_nim/parser` loads the unchanged SLIP grammars and exposes result/AST calls.
- `slip_nim_cli` parses files or stdin and prints the Koine AST.
- Python-generated fixtures cover the full parser cases, isolated path and
  signature cases, and the complete `root.slip` AST.
- `nim/tools/generate_parser_fixtures.py` regenerates fixtures from the Python
  Koine reference.

Verification:

- `nim c -r --hints:off nim/tests/test_parser_gate.nim`: all five tests pass,
  comparing 76 parser/path/signature cases and the full root AST.
- `nim c -d:release -r --hints:off nim/tests/test_parser_gate.nim`: all five tests
  pass.
- `nim c -r --hints:off nim/tests/test_execution_slice.nim` and the release
  variant: all eleven execution tests pass.
- `nim c -r --hints:off nim/tests/test_functions.nim`: all six function/dispatch
  tests pass.
- `nim c -r --hints:off nim/tests/test_control_flow.nim`: all seven control/scope
  tests pass.
- `nim c -r --hints:off nim/tests/test_root_library.nim`: all five root-library
  tests pass.
- `nim c -r --hints:off nim/tests/test_outcomes.nim`: all six tests pass.
- `nimble check` from `nim/`: package `slip_nim` is valid.
- CLI smoke test parses `10 + 5 * 2`, executes `a: 1; b: a + 2; b`, and parses
  the complete `slip/root.slip` without Python.
- Fixture generation uses the installed Python Koine reference; the compiled
  parser gate itself does not call Python.

## Native execution slice

Status: native execution slice complete for the implemented primitive surface;
the full language surface remains pending.

Implemented:

- `SlipValue` tagged value with inline scalars and reference-backed list/dict/scope
  containers.
- String-keyed scopes and insertion-ordered general-key dicts.
- Native AST conversion from Koine JSON for literals, paths, groups, lists, dicts,
  code blocks, and expressions.
- Direct flat-expression evaluation with accumulator-based pipes and left-to-right
  infix application.
- Minimal primitives: arithmetic with int64 overflow checks, comparison, logical
  short-circuit, containment, `len`, `print`, list/dict construction, name/index/
  slice paths, and Unicode code-point string operations.
- `slip_nim_cli --eval` for supported programs.

Verification:

- `nim c -r --hints:off nim/tests/test_execution_slice.nim`: all eight tests pass.
- Covers left-to-right evaluation, bindings, prefix calls, pipes, lists, dicts,
  paths, containment, logical short-circuit, Unicode, division by zero, and int64
  overflow.
- Full root-library loading, user functions, closures, dispatch, effects, and the
  wider standard library remain subsequent increments.

## Functions and dispatch

Status: basic slice complete. Guard-aware dispatch and scope inheritance are
exercised; the full generic-dispatch contract remains pending.

Implemented:

- Native `fn` values with code blocks and signatures.
- Call scopes chained to the function definition scope for closures.
- User-method selection by arity, typed parameters, rest parameters, guards, and
  specificity.
- Typed positional parameters for int/float/string/bool/list/dict/scope/function/id.
- Generic-function merging when a name is assigned more than one method.
- Tests for direct calls, closures, typed overloads, rest arguments, and failure on
  no matching method.

Verification:

- `nim c -r --hints:off nim/tests/test_functions.nim`: all six tests pass.

## Control flow and scopes

Status: basic slice complete. Guard and union selection are exercised through the
shared root library; full core primitives remain pending.

Implemented:

- Caller-scope `if`, `when`, `while`, `foreach`, and `for`.
- Function-local `return` via a non-local signal caught at function boundaries.
- `do`, `run-with`, `current-scope`, `fail`, and `type-of`.
- `scope`, `create`, and `inherit` with parent-chain lookup.
- Tests for branching, loops, map/list iteration, early return, code execution in a
  supplied scope, scope construction, and inheritance.

Verification:

- `nim c -r --hints:off nim/tests/test_control_flow.nim`: all seven tests pass.

## Interpolated strings and outcomes

Status: complete for the native execution slice.

Implemented:

- Interpolated strings auto-dedent, evaluate each `{{...}}` hole through the
  configured parser in the current scope, stringify the result, and preserve
  parser syntax errors.
- Native effects are recorded in order as `{topics, message}` events from `emit`
  and `print`; nested `do` blocks capture only the effects emitted inside them.
- `do` returns an Outcome with `status`, `value`, `error`, and `effects` for both
  success and failure, while `return` passes through unchanged.
- `fail` preserves a path/string code and arbitrary data. Execution errors expose
  runtime kind, code, message, and null data. Division by zero reports
  `zero-division-error`.

Verification:

- `nim c -r --hints:off nim/tests/test_execution_slice.nim`: all eleven tests
  pass, including interpolation, multiline dedent, and failure propagation.
- `nim c -r --hints:off nim/tests/test_outcomes.nim` and the release variant: all
  six Outcome/effect tests pass, including structured failures, runtime errors,
  effect slicing, return passthrough, and unhandled failure details.

## Shared root library

Status: root loads and a useful subset of helpers executes. Full semantic parity is
still pending.

Implemented:

- The shared `slip/root.slip` parses and evaluates into the native root scope.
- Root operator aliases, status path literals, sig unions, guards, multi-set paths,
  dynamic path indexes, and top-level scope construction convert successfully.
- Root type aliases resolve during dispatch.
- Native root predicates, collection helpers, and root `for`/`when`/`cond` execute.

Verification:

- `nim c -r --hints:off nim/tests/test_root_library.nim`: all five tests pass.
- Confirmed root bindings for `is-number`, `map`, and `Schema`.
- `is-number`, `is-string`, `map`, `filter`, basic scope construction, root `for`,
  `when`, and `cond` execute.
- Remaining gaps include the host effect sink, protocol failures, serialization,
  schemas, projections, reflection members beyond the implemented basics, and the
  wider primitive surface.

## Subsequent increments

1. Complete serialization (`to`/`from`), schemas, projections, signature
   reflection, host effects, and the wider primitive surface.
2. Complete paths, selections, resolver ownership, tasks, imports, I/O, and JSON
   rehydration against the existing public contracts and focused regression cases.
3. Run the common conformance cases and representative applications. Confirm all
   intended differences are documented in SPEC rather than hidden by the harness.
4. Benchmark release builds against Python on equal workloads and outputs. Make
   the smallest evidence-backed optimizations while retaining behavioral checks.

## Verification record

- Saved SPEC/PLAN content and relative links reviewed; both documents are visible
  to Git under `nim/`.
- Root README roadmap now links to the port documents and reflects the native
  interpreter target.
- `uv run pytest tests/test_documentation_examples.py -q`: **311 passed**.
- `git diff --check`: passed.
- Python parser baseline (structural, paths, signatures, placeholders, and root
  comment/signature integration): **145 passed in 6.11s**. Native Koine now
  matches the generated full-parser, path, signature, and root AST fixtures.
- `uv lock --upgrade-package koine --refresh` moved the Python reference from
  0.10.3 to 0.11.0. Regenerating the parser fixtures produced no changes.
- `uv run pytest -q`: **1,328 passed**.
- All six Nim suites pass in debug and release: **40 tests**.
