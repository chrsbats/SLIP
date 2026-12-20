# Native SLIP in Nim

A fresh runtime using the Python 0.3 interpreter's small execution model and
Nim-native platform types. [SPEC.md](SPEC.md) defines the contracts;
[PLAN.md](PLAN.md) covers remaining interoperability work and
[HISTORY.md](HISTORY.md) records verified checkpoints.

The native conformance gate checks the current Python suite against the Nim
runtime. The pytest transport is test-only. A production pipe runner, shared
Etcher datastore and Domain integration are separate milestones.

## Execution model

Native Koine converts shared grammar syntax into symbolic SLIP values. Binding
prepares ordinary sequences of retained callable references, getter procedures and
values in source order. Each execution starts at position zero in its prepared
row. `pop` reads the next term and advances only that execution's position.
Nested calls and repeated query updates have independent positions.
Syntax and pipe boundaries determine which operands a call receives; the
receiving function checks arity. Known functions capture when a
definition executes; parameters, nearer local bindings and member data remain live.
Code stays editable, with fresh explicit execution observing edits and ordinary
controls reusing preparation. Interpolation is parsed/prepared before warm calls.

Use ordinary Nim `int`, `float`, `string`, sequences, ordered tables and references.
Integer width follows the target. Text is UTF-8 by convention; length/index/slice
units are bytes. Arithmetic uses native operations/build checks, with SLIP primitive
domain checks such as division by zero. Mutable container identity is preserved.
Effects belong to explicit Scopes; execution has no global active evaluator.

Ordinary names prepare direct Scope reads/writes. Data assignment skips irrelevant
old-value lookup, and a sole eligible method dispatches directly while still checking
live extensions, typing and guards. Scope effects/metadata and native argument/control
storage avoid unnecessary allocations. `foreach` reads each list position or
mapping value at its turn. Changing mapping size raises an error; replacing a
key at constant size can end native iteration early.
Assignment transfers its working stack instead of copying it through helper calls;
query pipe updates retain independent per-target state. Hole-free double quotes are
literal i-strings. Native table copies, reserved output capacity, direct composite
scoring, lazy empty Scope bindings and selected inlining reduce local overhead.
Integer exponentiation uses multiplication by squaring and honors native build checks.

## Requirements and build

- Nim 2.0+; verified with **Nim 2.2.12**, default memory management.
- The sibling Koine checkout containing its native Nim package.
- NimYAML 2.2.1, toml_serialization 0.2.20, Chronos 4.4.1 and cookiejar 0.3.1,
  declared in the Nimble package.
- OpenSSL for HTTPS; native SSL support is enabled by the build configuration.

The build defaults to `../../koine/nim` relative to `nim/`;
`KOINE_NIM_PATH` can point to that package elsewhere. Native execution requires no
Python. Build from `nim/`:

```bash
nimble install -y --depsOnly
nimble build -d:release
./bin/slip my-script.slip
./bin/slip
```

`slip filename.slip` executes a file. Bare `slip` starts a persistent line REPL;
`slip -` executes stdin as one program. The REPL retains bindings, recovers after
errors and exits on EOF, `exit` or Ctrl+C. Prompts appear only on a terminal.
Ordinary values and ordered stdout/stderr effects are displayed directly;
callable results remain data. File/read/runtime failures return nonzero.

The build places `slip`, Koine's native shared library and `grammar/` in `nim/bin/`.
Move that bundle together: resources resolve beside the executable, independent of
the working directory. The shared root source is embedded during compilation.
Set `NIM` to the compiler executable if `nim` is not on PATH.

## Native API

```nim
import std/json
import slip_nim

let runtime = newEvaluator()
discard runtime.run("increment: fn {x} [x + 1]")
let increment = scopeGet(runtime.scope, "increment")
let result = invoke(increment, [intValue(41)], runtime.scope)
doAssert toJson(result) == %42
runtime.close()
```

Keep the runtime alive for repeated calls to preloaded functions. `root` contains
the language/library; `scope` contains user bindings. `effects` exposes ordered
native events. Public primitive input errors are catchable SLIP failures; native
integer-overflow checks retain the chosen compiler/build behavior.

`run` and `runCode` return values and raise native exceptions. The standard
library initializes at first execution or public import. Call `runtime.initialize()`
before using the low-level `execute` API with standard library definitions.
`handleScript(source,
sourcePath = "")` returns an `ExecutionResult`: `status` (`"ok"` or `"err"`), `value`,
`error`, `errorToken` and `sideEffects`, with `errorMessage` for display. User bindings
persist while each call gets isolated effects. `runOperation` supplies the same
boundary to host operations. Errors retain source lines, body tokens and SLIP call
chains, including imported/cached function sources. Uncaptured runtime errors emit
one stderr effect; domain failures and `do`-captured errors retain structured data.
Checked native overflow is captured by result/Outcome boundaries and raised by
direct calls. Evaluator execution and resource APIs belong to their creating thread.

`invoke` accepts fixed arrays, sequences and slices through borrowed `openArray`
supplied inputs. Argument readers return owned sequences before native execution;
`NativeFn` callbacks keep their `seq[SlipValue]` interface and can retain arguments.
For `nativeFunction` and `lazyFunction`, prefer `stack: var Stack` when consuming
operands with `len`, `peek` and `pop`. A callback taking `stack: var seq[SlipValue]`
receives a private, pop-last sequence of the remaining terms. Its edits affect
only the current execution. The low-level `evaluate` and `invoke` overloads also
accept a pop-last sequence and return unconsumed terms in it, even on error.
Lazy readers copy supplied values without executing getter data. Pipe and collection
callbacks use native stack arrays for their small supplied inputs.

Keep one Evaluator per session. `newEvaluator()` reuses the host thread's default
parser for the executable-relative grammars. For checkout tools or after grammar
edits, call `let parser = loadSlipParser("/path/to/slip")` and pass that parser
to `newEvaluator(parser)` for each new session. Existing parsers keep their
loaded grammar and fingerprint. User files still use content-based validation.
The thread keeps one unbound standard-library graph for the current pipeline
and cache directory. Each Evaluator gets an independent editable copy and
initializes it in its own root on first use.
Close the Evaluator at host shutdown; closing is idempotent and later execution
fails clearly. Injected resources remain caller-owned.

### Host values and public commands

Pass a native callable as `newEvaluator(hostData = loader)` to install the host
gateway. `host-data` retains that callable; `host-object` passes exact IDs to it
and returns the supplied native values/Scopes unchanged. Shared mutation and object
identity follow native references: saved nested values keep their identity across
parent replacement. `scope` marks a mapping in place. Runtime `meta` and stored
`__slip__` markers are recognized at use; `as-slip`/`asSlip` retains the original
graph. Named prototypes resolve in the receiving Evaluator. Use `HostAccess`
callbacks for lookup, assignment, deletion and membership on opaque host objects.

Public modules use ordinary SLIP functions and signature-derived JSON schemas.
For a module `api.slip` containing:

```slip
take: fn {actor, object} [#[actor, object]] |public
```

the host can discover and invoke its prepared commands directly:

```nim
let runtime = newEvaluator()
let api = runtime.importPublicModule("file://api.slip")
doAssert api.publicNames() == @["take"]
let schema = api.jsonSchema(["actor"])
let command = api.jsonCommandFromSource("take 'key'", ["actor"])
let execution = api.runJsonCommand(command, fromJson(%*{"actor": "person"}))
doAssert execution.status == "ok", execution.errorMessage
doAssert toJson(execution.value) == %*["person", "key"]
runtime.close()
```

Host parameter names are excluded from the schema and supplied as native values.
`validateJsonCommand`, `commandsSchema` and `runJsonCommands` support explicit
validation and command arrays. Source conversion accepts literal data only and
never executes argument expressions. Repeated JSON calls invoke retained functions
without parsing or expanding source. SLIP's `command` adapter projects prototype
arguments to IDs and hydrates them through the host gateway, preserving overloads,
guards, rest arguments and original prototype identity.

## Values, resources and modules

Ordinary numeric/text/data helpers, common-margin multiline strings, explicit
injection/splicing, signature reflection, symbolic source printing, typed binary
literals, schema validation, refs/cells and explicit example testing are implemented.
`to`/`from` support JSON, YAML and TOML using native codec libraries. Formatted `emit`
uses those same codecs; single structured messages retain their native identity.

File and HTTP locators use the same prepared getters and ordinary native functions:

```slip
file://nested/data.json: #{answer: 42}
data: file://nested/data.json
api: resource `https://example.test/items#(content-type: 'application/json')`
-- get api / put api data / post api data / del api
module: import `file://math.slip`
```

Reads continue into ordinary queries and member access. Binding performs no I/O;
metadata and payloads execute once before retries. File reads handle text, directory
byte contents, structured formats and unexecuted `.slip` Code. Module execution is
isolated and source-ordered, with shared completed exports, fresh shadow scopes,
relative source directories, explicit cycles and retryable failures.

HTTP reuses an owned native client, follows redirects, retries transport failures
twice by default and decodes JSON/YAML/TOML/XML or text. Non-2xx responses are
structured protocol failures; `response-mode: full` returns the response envelope.
`newEvaluator(httpClient = client)` borrows a native HttpClient and preserves its
session/timeout defaults; `close()` only closes owned resources. Foreground HTTP is
synchronous; owned foreground/background requests share one native session.

File-loaded Code is cached as native serialized **unbound syntax**. Reads return
recursively independent graphs and bind in the receiving runtime. Content, grammars,
the compiled syntax pipeline and native Koine binary identify artifacts. Native
locks and atomic writes coordinate cold loads and last-path cleanup. Cache failures
fall back to parsing; source I/O and syntax failures propagate. The cache root uses
`SLIP_CACHE_DIR`, otherwise `$XDG_CACHE_HOME/slip` or `~/.cache/slip`; an empty override
disables disk caching. `transformed-nim/` separates native artifacts from Python's.

Known third-party limitations are retained without local dependency patches:
toml_serialization 0.2.20 emits invalid apostrophe escapes in strings, and NimYAML
2.2.1 can lose explicitly tagged cyclic aliases. Ordinary format round trips are
checked; invalid decoder graphs are rejected at the boundary.

## Explicit background I/O

`newEvaluator()` owns one I/O worker by default. `newEvaluator(backgroundIO = false)`
creates no worker and keeps synchronous foreground HTTP; submission then fails
before target resolution or metadata execution. The worker uses native Chronos
Futures with 32 active slots and at most 128 outstanding jobs; saturation fails
immediately. `close()` cancels queued/running jobs, joins the worker and closes
owned transports/signals.

```slip
job: submit `https://example.test/data`
if [job-done job] [data: job-result job]
```

Nim hosts call `runtime.submit(locator)` or submit a native async operation with
JSON arguments. `IOOperation` is a gcsafe, noncapturing native procedure from
`JsonNode` to `Future[JsonNode]`; `ioFunction(operation)` exposes it to SLIP. Encoded
I/O data crosses the worker boundary; local Scopes, callbacks and SLIP Code stay on
the owning host thread. Native custom failures return as ValueError messages;
HTTP retains structured protocol failures.

Submission returns a native `JobFuture`. Host ticks call `runtime.pollIO()` and
inspect `future.finished`; `jobResult(future)` and SLIP's `job-result` raise
`"I/O job is not complete"` while pending. Explicit Chronos host awaiting is also
available. Foreground resource waits do not pump host callbacks during SLIP
execution. Ordinary opaque return values stay data and are never awaited or closed
by evaluation. Borrowed synchronous HTTP clients preserve their foreground behavior;
explicit background HTTP requires the owned async session.

## Queries and collections

Filters, plucks and nonfinal slices retain their original container/key targets:

```slip
players: #[#{hp: 75}, #{hp: 45}, #{hp: 30}]
players.hp[< 50]: + 10
-- => #[55, 40]
players.hp
-- => #[75, 55, 40]
```

Computed field names use the same pluck route. Prefixes and computed keys run
once; slice bounds run once per receiver. Scalar filters keep the values that
satisfied their predicates.
Ordinary query assignment evaluates its RHS once, broadcasting a scalar or writing
an exact-length list elementwise. Pipe updates execute per target in source order.
An empty query selection skips the RHS. Explicit setter `call` broadcasts its one
already-produced value unchanged, including lists and callables.

A final unbranched list slice replaces a whole region and can grow or shrink.
Deletion retains empty ancestors, removes original sequence indexes in reverse
order, and evaluates metadata once. A query delete returns the first source-order
removed value; a final slice delete returns the removed list region.

`keys`, `values`, `items`, `sort`, `zip`, `update` and `copy` use native containers.
Scope enumeration is local; inherited lookup still works. `update` replaces values
and returns its target. `copy` detaches outer lists/dicts/local Scope bindings while
retaining nested values and prototype identity. `sort` returns a new list; `zip`
stops at the shorter list.

## Verification

From the repository root, with the project's Python environment active and
the native bundle built, use a fresh scratch directory for probe logs.
Each completed run replaces `outputs/nim_native.json` and
`outputs/nim_conformance.json`. To redirect them, set `SLIP_NIM_REPORT`
for the verifier and pass the corresponding native input and an optional
final output path to `conformance.py`.

```bash
out=$(mktemp -d)
unset LD_LIBRARY_PATH
uv run pytest --collect-only -q tests > "$out/nodes.txt"
uv run pytest -q tests --junitxml="$out/python.xml"
uv run python3 nim/tools/verify_functional.py
uv run python3 nim/tools/run_shared.py debug "$out/shared"
uv run python3 nim/tools/run_shared.py release "$out/shared"
uv run python3 nim/tools/conformance.py "$out/nodes.txt" outputs/nim_native.json \
  "$out/shared/debug.nodes" "$out/shared/release.nodes"
```

The node ledger separates shared pytest executions, named native assertions,
integration checks, native differences, Python-only checks and blocked cases.
Shared tests must enter the native probe and pass in both modes.

The pytest plugin reuses one idle probe across compatible cases. Each runner
starts a new session and waits for cleanup before returning the probe. Concurrent
runners, changed environments or working directories, parser-free loads and
process-sensitive checks use separate processes. This transport is test-only.

For a quick rerun of the compiled release tests, keep the verifier's work
directory. From the same shell and checkout, with unchanged inputs:

```bash
work=$(uv run python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["work"])' outputs/nim_native.json)
find "$work" -maxdepth 1 -type f -name 'release-test_*' -print0 |
  xargs -0 -n1 -P8 sh -c 'exec "$1"' sh
```

This reruns the existing binaries only. Rebuild after source edits. The full
gate also compiles debug tests, builds relocated bundles and checks real I/O.

### Earlier functional checkpoint

The earlier functional checkpoint passed **292 native cases in debug and 292 in
release**, across 20 suites with overflow/bounds checks enabled. This includes
105 checked Python examples plus focused behavior/mechanism checks:

| Supported surface | Focused verification |
| --- | --- |
| Native calls, capture, editable Code, dispatch and effects | prepared/core/function/control/Outcome and workload suites |
| Original-target queries and native collections | path, fast-path and supplied-argument suites |
| Strings, source/reflection, typed binary and ordinary helpers | source and 105-case compatibility suites |
| Schemas/defaults/nested errors, refs/cells, examples | derived suite |
| JSON/YAML/TOML, file resources and isolated modules | codec and file-resource suites |
| Unbound Code cache and cross-process publication | cache suite and 8 process checks |
| Host identity, explicit conversion, per-call results and diagnostics | 10 native embedding cases |
| Public schemas, prepared commands and host hydration | 8 native public cases and 2 relocated/independent-schema checks |
| HTTP/session/borrowed ownership and external I/O jobs | 20 loopback HTTP and 24 worker checks |

The black-box gate passes **66 checks** in total, including **12 relocated CLI
checks**. Cache/jobs/public embedding and borrowed-client cases run in both build
modes. Export inventory finds **172 native names**, including all 144 recorded
Python names; presence complements behavioral tests. The corpus explicitly records
the native-int literal range difference.

The following report names refer to [archived Nim checkpoints](../archive/nim/).
`verification_functional.json` records source/binary/bundle fingerprints, commands,
raw outputs, exact counts, dependency limitations and the export inventory. The
driver reads back saved source/artifact hashes and totals before succeeding. An
independent read-back also verified all 69 source and 86 artifact hashes, suite
coverage and all JUnit results. Contract-document hashes capture the documents at
verification time, before the final PLAN/README status update. The earlier
`verification_functional_resources.json` remains a historical resource checkpoint.

The earlier optimization checkpoint passed 131 cases per mode and 12 CLI checks.
The parser gate checks 76 Python-generated cases, the current
shared-root AST and computed lower-bound regressions. The path suite has 27 tests
covering once-only evaluation, original mutation targets and collection identity.
Fourteen additional ordinary-execution tests cover the optimized common paths,
effects ownership, selected branches and iteration snapshots/failure timing.
Six supplied-argument cases cover arrays/sequences/slices/empty inputs, retained
ownership, aliasing/source mutation, lazy values and nested collection callbacks.
Thirteen local-optimization cases cover strings, detached table/Scope ownership,
native keys, callback iteration, effects, pipe reads, assignment replay, composite
dispatch, native power edges, empty binding growth and JSON/display boundaries.
Prepared execution and unchanged workloads remain covered by neighboring suites.
The preceding shared slice-grammar checkpoint passed the **1,478-test Python suite**.

For a focused suite, from the repository root:
```bash
nim c -r --hints:off nim/tests/test_embedding.nim
uv run pytest nim/tests/cli_checks.py
```

Add `-d:release` for release verification. Refresh comparison data with
`uv run python3 nim/tools/generate_parser_fixtures.py`; only fixture generation
and the Python test driver require Python. Set `NIM` to the compiler executable
for CLI checks if it is not on PATH. Current commands, outputs, source/binary/bundle
hashes and JUnit results for that historical optimization checkpoint are saved in
`verification_remaining.json`. Separate
read-back checks verify the saved sources, binaries, samples and report arithmetic.

## Remaining local optimizations: measured batch

This earlier batch excluded candidate 9 (positional consumption) and measured
the reversed-copy/pop evaluator.
The measured batch uses fresh immutable source/binary snapshots, Nim 2.2.12/default
ORC, enabled native overflow/bounds checks, unchanged real workloads and seven warm
samples with setup and validation excluded.

| Workload | Warm median before/after | Less time | Allocation events before/after |
| --- | ---: | ---: | ---: |
| 1,000-iteration sum | 1.387 / 1.164 ms | 16.1% | 14,087 / 10,083 (28.4% fewer) |
| 1,000 increment calls | 2.108 / 2.001 ms | 5.1% | 22,082 / 18,078 (18.1% fewer) |
| 40-object traversal | 0.119 / 0.106 ms | 11.5% | 2,891 / 2,784 (3.7% fewer) |

Primary timing ranges do not overlap; a reverse-order replay of the same frozen
binaries confirms gains. These are batch results, not individual optimization
speedups. Allocation counts are events, not bytes or peak memory. Plain and
attributed native probes agree on totals in every sample. Empty Scope backing
storage is deferred until insertion, whose later allocation remains counted.

Generated C confirms moved assignment storage with copied per-target replay,
retained composite-member traversal without graph/sequence copying, native table
copies and direct immediate pipe target reads. Final disassembly eliminates the
remaining calls to all six selected scalar constructors/predicates. Definition-time
annotation capture and pipe-as-data behavior retain their existing boundaries.
Scope metadata copies preserve constructor defaults and order through their overlay.

`benchmark_remaining.json` records raw timing/allocation samples, source/binary
fingerprints, confirmation runs, native table probes and compiler inspection.
`verification_remaining.json` records that checkpoint's conformance and relocated CLI.
The earlier reports below retain their historical checkpoints.

## Previous allocation profile and borrowed-argument checkpoint

Native ORC allocation counters showed material temporary supplied-argument costs.
The borrowed boundary removes exactly those allocation events per warm call:

| Workload | Allocations before | Allocations after | Reduction | Time before/after |
| --- | ---: | ---: | ---: | ---: |
| loop-sum | 17,088 | 14,087 | 17.6% | 1.500 / 1.419 ms |
| function-calls | 25,083 | 22,082 | 12.0% | 2.322 / 2.308 ms |
| traverse-objects | 2,943 | 2,891 | 1.8% | 0.128 / 0.125 ms |

Reversed-expression, Scope and other counts are unchanged. Plain and attributed
probes agree in all seven samples; counts describe allocation events, not allocated
bytes. Instrumentation lives in disposable copies. Timings use separate ordinary
release builds, the same unchanged workloads, native checks and seven warm samples,
with setup/validation excluded. Loop-sum improves; function-calls and traversal have
overlapping ranges, so their small median changes are not firm timing gains.

`benchmark_borrowed.json` saves both immutable source/binary snapshots, raw timing
and allocation samples, attribution cross-checks and generated-C evidence. Generated
C passes pointer/length supplied views into readers, owned sequences into `NativeFn`,
and local arrays at pipe/map/filter/reduce sites. The pop evaluator is preserved.

## Previous common-path performance checkpoint

The first eight allocation/common-path changes were measured against an immutable
snapshot of the query-capable runtime, using the unchanged three real workloads.
Nim 2.2.12 release/default memory management, native overflow/bounds checks, inputs,
results and effects are matched. Seven warm samples exclude setup and validation.

| Workload | Before | After | Before/after |
| --- | ---: | ---: | ---: |
| 1,000-iteration sum | 2.747 ms | 1.548 ms | 1.775x |
| 1,000 increment calls | 4.252 ms | 2.395 ms | 1.775x |
| 40-object traversal | 0.147 ms | 0.136 ms | 1.084x |

`benchmark_fastpaths.json` contains cumulative group results, raw samples, immutable
source/binary fingerprints and generated-C inspection evidence. A later fixed
baseline/final replay confirms gains; small group-to-group differences vary between
runs. The table uses the original reports and measures the complete batch rather
than attributing speedups to individual changes. `verification_paths.json` and the
foundation reports below retain their preceding source checkpoints.

## Previous foundation warm-workload checkpoint

Use the [current benchmark commands](../benchmarks/README.md) to refresh
`benchmarks/nim_overhead.json`.

The harness loads the unchanged Python/SLIP workload definitions once and times
native invocations, with startup excluded. Seven checked samples retain raw times,
build settings and source identifiers. The following medians describe the earlier
70-test foundation source, before the ordinary CLI and query-mutation increment:

| Workload | Python 0.3 | Nim release | Python/Nim |
| --- | ---: | ---: | ---: |
| 1,000-iteration sum | 20.278 ms | 1.980 ms | 10.24x |
| 1,000 increment calls | 30.911 ms | 3.315 ms | 9.32x |
| 40-object traversal | 1.804 ms | 0.120 ms | 15.05x |

See `benchmark_results.json`, `benchmark_python.json`, `benchmark_comparison.json`
and the corresponding `verification.json`. Those saved source fingerprints remain
historical. Current native before/after measurements and acceptance evidence are
recorded above.

## Current scope

The rewritten execution foundation, ordinary controls/composition, native
collections, prototypes/dispatch, editable Code, signatures/guards, Outcomes and
effects, original-target query mutations, the value/library helpers and resource/
import/cache surface work through the shared root. Native host hydration, public
commands, source diagnostics and explicit external I/O jobs are covered by the
native gate above. See PLAN for the status of deferred integration work.

Local SLIP task/sleep suspension, resolver/this transaction authority, remote RPC
and automatic example-driven signature synthesis remain deferred. Historical
source/performance checkpoints remain separate; prior prototype records are
in [HISTORY.md](HISTORY.md).
