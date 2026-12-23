# Warm SLIP measurements

## Python 0.4.0 release comparison

[Paired measurements](release_040.json) use the original twelve workloads,
including ten before any resolver exists. The [earlier review](release_review.json)
supplies frozen source edits and hashes for B0, Stage 1 and pre-resolver
`dcac756`. Its rejection concerned an earlier working tree. To reproduce
on the release checkout, write `driver` from `release_040.json` to
`compare.py` in an empty temporary directory and run
`uv run --no-sync python3 -B /absolute/path/to/compare.py` from the repo.
The driver replaces `benchmarks/release_040.json`. Use `candidate_lf_hashes`
to compare with Git blobs irrespective of checkout line endings.

Each pair uses separate preloaded processes. For each workload the driver
runs seven rounds of baseline, candidate, candidate, baseline, one batch
at a time. The report includes raw ns per invocation, per-order medians,
seven adjacent percentage differences per order, their median and median
absolute deviation (MAD), separate setup, profiles and line traces.
Positive means slower. These are historical comparisons, not isolated
measurements of resolver overhead.

**Review of changes over 5% in both orders.** The threshold calls for
review, not automatic rejection. The final decision was to retain the
corrected Code and shadow semantics with these costs:

- Traversal vs B0: +10.25/+8.78%; vs Stage 1: +8.44/+9.09%.
  The paired medians were +9.94/+8.24% and +7.59/+7.46%, with MAD
  4.56/1.46 and 1.15/3.53 percentage points. One traversal now
  constructs a fresh signature and parameter and enters 68 literal
  getters. The binder must not leak shared mutable syntax; nested blocks
  keep live names across edits. Prepared expressions are still reused.
- Guard vs `dcac756`: +7.00/+7.03% (about 0.42 µs per invocation).
  Paired medians +3.56/+6.33%, MAD 4.24/1.95 points. Guard selection
  now enters `Generic.select` and checks transaction authority. No
  resolver was created. The paired estimates are less consistent than
  the ratios of medians. The profile cannot assign time to one change.
- Deposit vs B0: +3.25/−0.65%; vs Stage 1: +5.68/−2.01%.
  The reverse Stage 1 paired MAD was 15.25 points. No stable speed
  conclusion follows. One deposit takes one turn and one signature match.
  Shadows and publication replace undo; request records are released.

Ordinary execution still tests reserved `this` and borrowed bindings
2,002 times in the sum, checks private results 66 times in traversal,
and checks ownership 20 times in the filtered update. Ordinary scripts
do not enter a resolver queue or allocate resolver services.

Run from the repository root:

```bash
uv run python3 -m benchmarks.python_overhead --samples 7 \
  --output benchmarks/python_overhead.json
nim c -d:release --overflowChecks:on --boundChecks:on \
  -o:nim/bin/benchmark nim/tools/benchmark.nim
nim/bin/benchmark benchmarks/nim_overhead.json
```

Use the [Nim build environment](../nim/README.md) for the native run.
Repeat these commands to replace the current measurements. Supply another
path for a private comparison. The Python command without `--output` only
prints its summary. See [native verification](../nim/README.md#verification)
for the separate reports in `outputs/`.

`python_overhead.slip` and the direct Python functions in `python_overhead.py`
retain the same algorithms and inputs:

| Workload | Work per invocation | Expected result |
| --- | --- | --- |
| loop-sum | Explicit while loop over 0–999 | 499500 |
| function-calls | 1,000 increment calls inside a while loop | 1000 |
| traverse-objects | Visit 40 dictionaries, accumulate 26 visible items | [26, 533] |

## Timing boundary

The Runner parses and defines functions once. Current warm calls use native
`invoke(function, args, runner.scope)`; frozen v0.2.1 uses its ordinary async
evaluator call in one event loop. The harness selects the delivered API without
changing the workload. All ordinary runtime semantics stay enabled; there is no
surrogate reducer or special workload fast path.

Startup, loading, fixture creation, validation, profiling, serialization and
cleanup are outside warm timing. Preparation is reported separately and is
excluded from performance acceptance. Each implementation has three warmups,
independently calibrated batches targeting 100 ms, and seven samples alternating
Python/SLIP order. GC remains enabled. Times are batch averages per complete
workload invocation, not tail latency or per-addition latency.

The report retains all samples/ranges, Python/Koine/package versions, runtime and
workload/harness hashes, outputs, input immutability, empty effects and a separate
one-call profile. Correctness is checked after every batch. Tests exercise empty
and smaller inputs, replacement objects and hidden items without stats.

## Frozen v0.2.1 comparison

The release-completion comparison uses a fresh installation of the protected
v0.2.1 wheel (commit `7913c071d7d156d5a3a4bceeb8ebc8c61a59eca7`) and the
installed 0.3 wheel, with identical Python/Koine and this same harness/workload.
See the archived [frozen run](../archive/benchmarks/python_overhead_03_frozen.json),
[0.3 run](../archive/benchmarks/python_overhead_03_results.json) and
[release checks](../archive/benchmarks/release_03_verification.json). These
microbenchmarks do not establish application command/database latency.

## Historical evidence

[Earlier Python measurements](../archive/benchmarks/HISTORY.md) and
[Nim checkpoints](../archive/nim/) describe prior production
and isolated-reducer checkpoints. Old JSON and [rewrite reports](../archive/independent/) retain their
original source identifiers; they are not current release acceptance.
`reducer_resolution.py` remains an isolated Python experiment with its own tests,
not another SLIP engine or a production performance claim.
