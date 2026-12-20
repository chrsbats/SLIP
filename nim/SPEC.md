# SLIP on Nim's native platform

## Approved rewrite

Migrate the existing Nim port in place. Use the current Python SLIP interpreter
and [language contracts](../plan/SPEC.md) as the behavioral reference, subject to
the native differences below. Keep the small execution model that replaced the
earlier flat-AST walker. SLIP builds on the native
platform: use Nim's target-native types, procedures and containers wherever they
fit the language. Do not emulate Python merely for compatibility.

The objective is a fast standalone interpreter with low cognitive load. Simplicity
is an acceptance condition alongside correct language behavior. Preserve useful
Koine integration, build setup and behavioral tests; replace affected runtime
representations and execution together instead of layering over the old walker.

## Native defaults

| Area | Contract |
| --- | --- |
| Ordinary integers | Nim `int`; width follows the compilation target |
| Floating point | Nim `float` |
| Arithmetic | Native operations/build checks and explicit SLIP primitive domain checks (such as division by zero); no arbitrary-precision or cross-build overflow emulation |
| Text | Nim `string`, containing UTF-8 text by convention |
| Length, indexing, slicing | Native byte units; indexing returns a one-byte string and slices can divide UTF-8 sequences |
| Mutable containers | Native sequences/ordered tables behind references, preserving shared identity |
| Keys | Execution frames bind names. Data mappings retain native keys, including when marked as Scopes. |
| Interchange | Explicit JSON conversion at boundaries; integers do not pass through float |
| Typed binary data | Explicit declared widths remain part of the binary constructor contract |

Out-of-range ordinary integer literals fail at conversion rather than silently
becoming floats. Byte-based text operations and native numeric/build behavior are
intentional departures from Python. Tests describe those differences explicitly.
Match error meaning, timing, source location and effects, without reproducing
Python exception wording. Do not emulate Python internals on the execution path.

## Closed execution model

1. **Symbolic values and Code.** Editable Code, paths, signatures, groups and literal
   constructor/template syntax remain inspectable source data.
2. **Native Scopes.** Ordered bindings, prototype/parent lookup, definition scope,
   caller and explicit execution-target links remain visible.
3. **Binding.** Prepare once into ordinary sequences of retained native callables,
   getter procedures and values. Stable known callables capture in definition
   execution order; parameters, locals, forward names and member data remain live.
4. **Callables.** Native Nim procedures, lexical functions and ordered-signature
   dispatch. Validate supplied values at the callee. Preserve explicit lazy
   readers without per-call mode flags or Python reflection.
5. **One pop evaluator.** Shallow-copy a flat prepared expression in reverse.
   Pop ordinary operands through the next bound pipe or group end. Retain the
   accumulator for pipes.
6. **Native paths.** Ordinary reads/writes/deletes walk native containers; collection
   queries extend that walk and retain original mutation targets.

No bytecode, opcode format, second evaluator, active-stack repair, syntax revision
framework or global active evaluator. Getters and native calls use the same Scope
and explicit effect ownership. Binding never executes getters/functions or I/O.
Sophisticated techniques must simplify the whole model; stop for agreement before
adding materially different interpreter machinery.

### Calls and preparation

- Follow [Named calls, forwarding and public JSON](../plan/SPEC.md#named-calls-forwarding-and-public-json)
  in both runtimes. Bind named values in each candidate's parameter order.
  Share the grammar, `root.slip` and observable behavior. Preserve the native
  calling convention for ordinary positional calls and the existing Sig model.
- Statements are implicit groups. Read each ordinary operand once, left to right,
  before checking arity. Neither arity nor a live value changes a call boundary.
  `add 1 2 mul 3` fails with four arguments; `add 1 2 |mul 3` returns 9.
  Keep native supplied values intact. Preserve lazy controls and stack consumers.
- A bare callable before a bound pipe supplies the function itself. `clock |keep`
  passes the clock; `(clock) |keep` passes its result. Apply this to aliases,
  members and parameters. A pipe needs a left input except in its defined
  implicit-input contexts and alias definitions. `1 op 2` cannot become a pipe
  because a parameter holds a function; use `1 |op 2`.
- Completed groups supply callable results once: `make` and `(make)` agree;
  `call (make)` explicitly invokes the returned function.
- `call` only invokes. `to-path` constructs paths. Dynamic setters take exactly one
  already-evaluated value; deletion removes addressed entries without pruning.
- Definition assignment merges methods into generics; explicit setters and incoming
  values replace targets unchanged, preserving list and callable identity.
- Native callable identity survives capture. Extending the same generic remains
  visible; rebinding its name does not redirect previous captures.
- Apply `.meta.binds` only at actual calls, including after assignments and in
  pipelines. `keep foreach` introduces no names; `ignored: each {x} xs [none]`
  can introduce `x` when `each` is `foreach`. Affected captures inspect nearer invocation
  bindings and otherwise retain the original function. Preserve dynamic Sig forms,
  visibility after loops and isolation between calls without warm conversion.
- Share syntax and preparation until mutable exposure. Passing, returning and
  executing unexposed blocks must not recursively copy or compare them. Each
  literal evaluation and each explicit binding of raw Code owns independent
  edits. Preserve incoming Code identity, aliases and inserted native references.
  Saved rows can change again. Observe edits at the next execution boundary,
  including `core-execute`; reuse valid preparation in the same Scope. Preserve
  captures until an edit and never rewrite an active stack. Fresh definitions,
  `run` and `run-with` use the receiving context.
- `current-scope` is lexical even inside nested `run-with`; target assignments and
  caller-owned effects retain their distinct destinations.
- Guards and dispatch retain ordered parameters, prototype identity/specificity,
  exact versus rest arity, typed tiers and last-defined matching peers.
  Rank only competing matches. Never scan overloads to find an operand boundary.
- Resolve stable facts once and reuse them while valid. Avoid repeated subtree
  scans, discarded option binding, and warm parsing or preparation. Simple
  checks for prepared pipes and getters are sufficient. Keep dynamic reads live.

### Direct collection iteration

`foreach` visits current list positions in order. Read each item at its turn.
Changing the second item of `#[1, 2, 3]` to `9` during the first iteration
visits `1, 9, 3`. Appends can extend iteration. Iterate local mapping entries
directly. Observe updated values and fail safely on a size change. Same-size
key replacements may follow native behavior; do not maintain a key history.
Validate destructuring as each row arrives. A bad second row preserves the first
row's effects. Use constant traversal space, without snapshots or pre-scans.

Sources: [Python SPEC](../plan/SPEC.md), its
[six-concept pseudocode](../plan/interpreter_plan.py), current guides and
[native regressions](../tests/). The Python implementation is the behavioral
reference, except for the explicit native-platform differences above.

## Approved common-path allocation increment

The user approved the first eight performance candidates as one bounded increment:
ordinary-data assignment avoids old-value lookup; plain names prepare direct Scope
getters/single-entry setters; a sole eligible untyped, unguarded method dispatches
directly; Scopes avoid discarded effects owners and size initial metadata for three
entries; argument collection reserves bounded capacity; if uses fixed branch slots;
the historical foreach snapshot is superseded by direct collection iteration.

Preserve all language behavior and the reverse-copy/pop evaluator. Captured generic
identity, later method/guard changes, arity errors, local shadowing, dereferencing,
reserved metadata and incoming-value replacement remain observable. Caller effects
take precedence over parent effects. Foreach retains nested value identity and
empty-input behavior. Reserve
capacity without changing iteration or optional/rest/pipe argument boundaries.

Capture an immutable current-source baseline, then measure the assignment/name/call,
Scope, and argument/control groups against the same unchanged warm workloads. Use
matching native compiler/check settings, seven samples, checked values/state/effects,
source/binary fingerprints and saved-result verification. Simplicity and preserved
behavior are acceptance conditions; no speedup is presumed. Further optimizations
require separate selection. The subsequently approved borrowed-argument increment
is described below; positional consumption remains a proposal.

## Approved allocation profile and borrowed supplied arguments

The user approved profiling the optimized runtime, then implementing candidate 10
if supplied-argument allocations remain a material cost. Measure preloaded execution
of the unchanged workloads, separating temporary supplied arguments, reversed
expression copies and Scope construction. Native allocation counters in disposable
instrumented copies may establish attribution; uninstrumented builds establish
timings. Preserve real algorithms, default memory management and native checks.

If justified, `invoke` and argument readers accept native `openArray` supplied views,
and pipe/collection call sites use stack arrays. Argument readers still produce owned
sequences; `NativeFn` retains its existing owned-sequence convention. Supplied views
must not escape, including through lazy calls, retained native arguments or nested
calls that mutate their source. Preserve value identity, receiving arity, once-only
reads, pipe/lazy boundaries, returns, dispatch and the reverse-copy/pop evaluator.
That increment did not select positional consumption or the other candidates.

## Approved remaining local optimizations (except candidate 9)

The user subsequently selected all remaining small optimizations, including the
compiler-dependent candidates, explicitly excluding candidate 9. Keep the reversed
expression copy/pop evaluator; positional expression consumption is not authorized.

Candidates 11–19 cover assignment RHS ownership, literal hole-free i-strings,
native shallow table copies, known-capacity output sequences, removal of singleton
and emit-slice temporaries, direct composite-annotation specificity traversal,
native mapping keys, once-only repeated reads, and immediate pipe invocation without
a discarded wrapper. Also inspect trivial cross-module constructors/predicates,
integer exponentiation by squaring, and native lazy empty Scope binding storage.
The fallback-getter allocation was already removed by the first-eight increment.

Preserve independently replayed per-target pipe RHS expressions, editable symbolic
Code and retained preparation, i-string type/escaping/normalization, detached outer
mapping/Scope ownership with shared nested values and reference keys, fresh Scope
identity, metadata/prototype/effects links, local enumeration and incoming-value
replacement. Capacity reservation must not change callback iteration, snapshots,
validation order or logical lengths. Composite dispatch retains definition-time
prototype capture and live unresolved names. Pipe reads remain once-only and pipes
remain ordinary data outside immediate invocation. Integer power uses native
multiplication/build checks without an unnecessary final square or cross-build emulation.

Inspect generated code/native container behavior for ownership and compiler-dependent
items; avoid cosmetic changes where work is already eliminated. Capture a fresh
immutable baseline, meaningful regressions, full native debug/release and relocated
CLI checks, seven matched uninstrumented warm samples and native allocation counts.
Verify saved source/binary fingerprints and arithmetic. No speedup is presumed.

## Parser, library and execution boundary

Use external native Koine through `KOINE_NIM_PATH`, defaulting to `../../koine/nim`
relative to `nim/`. Koine consumes the shared grammars and returns a JSON-compatible
grammar AST. One direct conversion produces symbolic SLIP values. Interpolation
holes are parsed at that boundary and prepared with their enclosing definition.
Execution never reparses templates or classifies source AST terms.

Bootstrap the native primitive environment and execute the shared `slip/root.slip`.
Keep higher-level controls and composition there. The standalone executable runs
without Python; generated parser fixtures are comparison data, not execution.

### Parser lifetime and session isolation

Keep one Evaluator alive for repeated calls in a session. Reuse loaded grammars,
their pipeline fingerprint and unbound standard-library inputs in RAM across
sessions using the same parser. The fingerprint must identify the inputs actually
loaded. A grammar edit takes effect on explicit parser reload or process restart.
Keep existing content checks and invalidation for user files and modules.

Each session owns its bindings, editable Code, effects and resources. Bind the
standard library in the receiving environment. If one session redefines `add`,
another must still evaluate `add 1 2` as `3`. Closing either session must leave
the other usable.

Local execution is synchronous and run-to-completion. The host owns scheduling and
local state updates. External I/O belongs at an explicit native resource/job
boundary; it must not introduce implicit evaluator suspension. Local SLIP tasks,
sleep/continuations, resolver/this transaction authority, remote RPC and automatic
example-driven signature synthesis remain deferred as in Python 0.3.

## Approved functional completion

The user requested finishing the Nim port's functional work after the performance
checkpoint. Complete the nondeferred language/library and native embedding surface
against the current Python executable contracts and language guides. This includes
ordinary helpers and strings, symbolic printing/reflection and code construction,
typed binary literals, schemas/validation, refs/cells, explicit examples/testing,
resources/codecs/imports/unbound Code caching, host hydration/public commands,
source diagnostics and explicit externally owned I/O jobs. Fix the known multiline
common-indentation defect as part of the approved string contract.

Keep target-native integer/float/byte text semantics, callable identity/capture,
live operands, once-only metadata/arguments and original query targets. Extend the
existing symbolic values, Scopes, getters and ordinary native functions. Do not
replace the pop evaluator, add positional consumption, or move local SLIP execution
onto a background worker. Native resource creators own cleanup; injected resources
remain borrowed. Background jobs run external native I/O and expose pollable native
futures, with bounded work, immediate pending-result errors and owned shutdown.

Sources: Python SPEC's approved strings, synchronous I/O/opt-out, native composition,
file/HTTP/module/cache, binary, host-view and public-command contracts; current
`slip/*.py`, `slip/root.slip`, language guides and their focused executable tests.
Preserve their successful observable behavior while using native Nim facilities.
Use established native codec/network libraries rather than custom format parsers or
Python subprocesses. Stop for agreement if a capability requires materially different
interpreter machinery or an otherwise disproportionate design.

Acceptance requires an explicit supported-surface inventory, focused meaningful
behavior tests for each area, native debug/release compatibility and real relocated
CLI/public embedding checks, including disposable file/network boundaries, resource
ownership, warm preparation/capture and isolated runner state. Verify final saved
artifacts and update SPEC/PLAN/README. Prior performance reports remain historical;
Python publication and explicitly deferred language features retain their scope.

### Selected native host-object contract

Keep execution frames distinct from data. `scope p` marks and returns the same
mutable mapping. `p: #{hp: 3}; a: scope p; a.hp: 8; p.hp` returns 8.
`run-with` accepts ordinary mappings. `host-data`, `host-object` and `as-slip`
retain supplied native containers. No detached conversion, eager graph walk,
entity cache or replacement-following proxy. Saved references keep their original
objects; fresh reads see replacements. Preserve ordinary cycles and sharing.

Recognize runtime `meta` and versioned `__slip__` Scope markers at use, including
nested mappings. Arbitrary application metadata does not create a Scope. Resolve
named prototypes in the receiving lexical environment. Saved metadata stays
attached to its marker. Preserve local enumeration, inherited reads, membership,
reserved keys, dispatch, schema and public-command behavior. Reject cyclic
inheritance and terminate safely on malformed or mutated prototype chains.

### Native execution and I/O APIs

`Evaluator` owns the native environment/resources. `run`/`runCode` provide direct
values/exceptions; `handleScript` returns per-call results, errors and isolated
effects. Public modules generate JSON schemas from ordinary signatures and invoke
prepared functions directly. Source locations are Code metadata; diagnostic context
uses native exception causes, retaining original exception classes. Native checked
overflow stays native through direct calls and is captured by result/Outcome boundaries.

Background I/O defaults on; `backgroundIO = false` creates no worker and rejects
submission before target lookup/metadata. One owned native worker runs external
operations with cancellable Chronos Futures, 32 active slots and at most 128 pending
jobs. Native custom operations are gcsafe noncapturing async procedures over JSON
data. Code pointers and encoded I/O data cross native channels; interpreter Scopes,
ordinary callbacks and local SLIP execution stay on the owning host thread.
Custom operation failures cross as ValueError messages; HTTP keeps structured
protocol errors. Ordinary returned opaque values remain data and are never awaited
or closed by evaluation.

Host ticks may call `pollIO`; native host awaiting is explicit. Foreground resource
reads wait through native signalling, without pumping host callbacks during SLIP
execution. Owned foreground/background HTTP shares a session, cookies and reusable
connections. Borrowed synchronous clients retain their foreground behavior and are
not substituted for explicit background HTTP. Shutdown cancels/joins owned jobs and
closes owned transports/signals; injected clients and ordinary opaque values stay
caller-owned. Closed/foreign-thread entry fails before executing local metadata.

## Python-suite conformance and process/datastore interoperability

The user clarified the next objective: establish Nim SLIP's behavior against the
complete Python SLIP test suite, then deliver Python interoperability through a
separate persistent native process and pipes. Shared Etcher SQLite data must enable
the existing MUD/Domain use of live persistent containers and typed SLIP Scopes.

### Conformance acceptance and sequencing

Use the complete current executable Python suite, including parametrized/error,
documentation, legacy-ported, host/public/resource and persistence assertions.
Preserve meaningful behavior when construction depends on Python implementation
types; native executable equivalents must be traceable to the original assertions.
Ordinary shared pytest cases must actually execute Nim, not the Python reference.
Selected successful examples, export presence, test collection or Python-only
execution do not establish Nim conformance. Record exact executions, unresolved
failures, native equivalents and any specifically agreed behavioral differences.

Establish native runtime parity before production interoperability. Account for
real Etcher and process-dependent cases explicitly. They remain open until run
against the actual integrations. Never substitute in-memory passes for them.
Do not weaken tests, label missing work as a pass or silently remove cases.

### Separate-process Python API

The desired Python shape is `from slip_nim import ScriptRunner`, with ordinary
context management, repeated `handle_script` calls and recognizable results/errors/
effects. A Runner owns a persistent native child using the existing synchronous
Evaluator; definitions and prepared callables survive calls. Pipes carry explicit
messages/results. This selects process isolation rather than nimpy/CPython embedding
or GIL integration. It does not require serializing Python functions into SLIP.
Named host operations can serve the existing Domain lifecycle boundary when that
integration is implemented. Exact wire/API details remain execution-plan decisions.

### Shared Value and persistent datastore intent

Use one actual heterogeneous Nim data representation and common mapping/sequence
operations for ordinary and persistent containers. JSON/YAML/TOML, SLIP data and
native Etcher containers must participate directly; do not add an intermediate
Etcher-value graph requiring conversion/copying into a separate SLIP-value graph.
Storage scalar encoding/decoding and explicit pipe serialization remain ordinary
boundaries. Packaging of the common module and SLIP-specific value extensions is
to be settled before the value-layer refactor, without a speculative framework.

Native Etcher opens the same SQLite format as Python Etcher and supplies persistent
DB/RD/RL behavior. Reads retain persistent child references; normal mutations write
through and maintain references/orphan collection automatically. Preserve Etcher's
namespaces, persistent identity, shared/cyclic graphs, transaction protocol and
documented concurrency semantics. Use real databases for compatibility acceptance.
Etcher owns storage/GC; SLIP owns generic container access, Scope-marker hydration,
prototype resolution and typed dispatch over persistent bindings. Shared state must
not require serializing the entire world graph into each command or saving a
detached result graph afterward. The common Value representation does not imply
that executable functions, frames or arbitrary native objects are persistable.

The user also proposed script-level database opening, potentially in both Python
and Nim, so a script can select its SQLite database instead of relying solely on
host construction. This is an API proposal to settle during datastore planning;
no function name or automatic-opening/default-database behavior is selected yet.

Sources: [Python contracts](../plan/SPEC.md), current `tests/` and
`tests/legacy/INVENTORY.md`, Python `slip_embedding.py` live-container behavior,
[Etcher's storage/API contract](../../etcher/README.md), and the inspected
[Domain architecture](../../langscape-domain/SPEC.md) / `domain/slip_runner.py`
public-command, host-data and generic-primitive boundaries. Existing deferred
language features and protected release/consumer artifacts retain their scope.

## First rewrite acceptance and later integration

### Approved ordinary CLI and continuation

The user corrected the prototype interface and approved fixing it and continuing
the port. `slip filename.slip` executes that file; bare `slip` starts a persistent
line REPL. No root/evaluation flags or parser-development setup are required.
Bindings survive REPL inputs, errors report once and allow the next input, and
EOF/exit/Ctrl+C terminate cleanly. File failures return nonzero. Render ordinary
values and ordered stdout/stderr effects, never implicit callable invocation or
forced AST/JSON output. `-` remains an explicit stdin-program input.

Build the public executable as `slip`. Its bundled `grammar/` directory is resolved
relative to the executable; native Koine's shared library accompanies it. Embed
the shared root source at compile time. Keep the explicit parser-path API for
grammar tests. Verify a relocated bundle outside the checkout, persistent REPL,
effect/error ordering and exit behavior using the real executable.

After the CLI correction, continue with the next coherent path/library increment:
complete filtered/plucked/slice mutation against original targets and the ordinary
collection helpers those scripts need. Preserve once-only evaluation, definition
capture, native defaults and the one evaluator. Use source/behavior contracts and
focused debug/release cases, then neighboring suites; wider integration follows.

Read a query prefix and computed key once per step. Evaluate live slice bounds
once per receiver, in selection order. Filters retain both original addresses
and the values that passed. Reuse them for terminal reads, updates and deletion
results. Ordinary query RHS
evaluation happens once: scalar broadcast or exact-length elementwise lists, with
length validation before writes. Pipe updates execute per target in source order;
empty query selections skip the RHS. Explicit setter calls broadcast their one
already-produced value. Final unbranched list slices replace whole regions and may
resize; nonfinal slices retain original coordinates. Deletes use original sequence
indexes, keep empty ancestors and execute metadata once.

The selected helpers are `keys`, `values`, `items`, `sort`, `zip`, `update` and
`copy`. Mapping keys retain native types/reference ownership; Scope enumeration is
local. Update replaces values and returns the target. Copy is shallow, detaching
outer containers/local Scope bindings while retaining nested data and prototypes.

The user also approved correcting the shared grammar's computed lower-slice-bound
ambiguity at its source. Grouped bounds must remain slice expressions rather than
be consumed as assignments. Verify that correction through both Python and native
Koine/parser regressions; do not reinterpret malformed grammar ASTs in the runtime.

The approved first useful milestone is a fresh native core, shared-root bootstrap
and the unchanged three warm workloads. Exercise real native parsing, binding,
calls, scopes, dispatch and effects, with meaningful existing tests and new capture,
call-boundary, binder and Code regressions. Inspect retained lists and forbid warm
binding in mechanism checks. Verify byte text/native target behavior in debug and
release builds, and run the CLI independently of Python.

Measure actual preloaded release-build workloads against Python 0.3 with matching
inputs/results/state/effects, startup excluded, seven samples, build/source IDs and
saved-report verification. No performance multiplier is presumed.

Wider resource/host/public API, cache, full query/codec/schema/reflection and binary
integration follow this foundation. Record actual supported behavior and remaining
gaps; loading root definitions alone does not establish their complete execution.
