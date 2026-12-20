# Production interpreter: direct → minimal

[Before trace](execution_direct.trace) · [After trace](execution_minimal.trace) ·
[Before timings](execution_direct.json) · [After timings](execution_minimal.json)

[Binding before the rewrite](binding_before.trace) ·
[Binding after the rewrite](binding_minimal.trace)

The trees count every Python call in `slip_core` and `slip_library` by its
full path, folding repetitions. Counts beside each node are totals, not
multipliers. The headers and builtin counts cover `slip_core` only. The JSON
profiles also include library calls. Tracing was separate from timing. The
before tree was run from a copy checked against all 12 baseline runtime hashes.

## What executes

Rows below are in saved order. `get(x)` denotes a live getter, `lazy` and
`scope` the concrete implicit argument getters. Each statement pops a reversed
shallow copy. A scalar assignment consumes its existing remainder; it doesn't
copy the RHS. Binding collects local names before resolving references. It
finishes captures after discovering binders: a later `foreach {op}` can shadow
`op` in a previously prepared block. A local lookup can return a reference;
binding never follows it to decide whether it is a call.

`local_names` collects writes before capture. `convert` copies a row and
replaces lexical names in place, recording declarations from `binds`
metadata without inspecting signatures. It constructs nested code and
getters on this same walk. Collection and interpolation code each get one
isolated set of local names. No second traversal reconstructs that nesting.

`_prepare` keeps just `(block, local names)` for each block until all
declarations are known. The block already owns its source and output rows.
For `i: i + 1` the output at this point holds the destination path, a getter,
the shared alias and `1`. `prepare_row` finds the first non-destination and
works backwards, so inserting an implicit argument reader changes no pending
index. It uses the original symbol at that index for the spelling of a
capture or for a path still needing conversion. It never consumes a shared
stream of resolutions. Raw statements complete immediately.

This still scans the flat rows, including literals. It trades a temporary
reference per lexical occurrence for a pair per block. Sum, increment,
calls and traversal need 3, 1, 3 and 5 block pairs respectively. With the
outer `fn`, lexical selections / source terms stayed at 11/23, 3/7, 10/22
and 10/27. `test_isolated_blocks_discover_locals_once_and_see_later_binders`
exercises a list and an interpolated string in an earlier block. Local
scans went from 7 to 5 for five distinct blocks. Reversing block completion
in a separate check also gave `[4, "difference: 5"]` for both `op` and
`|op`, without inspecting the shadowed target's signature. In a
100-row test, 400 uses of one alias made 400 lookups, kept 400 references
to that same object and prepared just two targets across replacement.
The last row changed from `15` to `-13` without rebinding.

### Complete binding allocations

Before = shared iterator; after = block-local preparation. CPython 3.12,
median of seven complete `bind` calls per pre-parsed input, after twelve
warm-ups with a shared initialized library. Function bodies were bound with
their signatures. Each sample began with a full collection; automatic cycle
collection was disabled. A temporary C probe wrapped the Python MEM and OBJ
allocators around the call, counting malloc, calloc and realloc requests
(full requested sizes, not net growth). Separate `tracemalloc` samples
measured peak and current bytes with the result still held. These include
working storage, returned Code, and allocator free lists, not process RSS.

| Input | Requests | Bytes requested | Peak traced B | Traced B at return |
|---|---:|---:|---:|---:|
| `add 5 1` | 41 → 42 | 2680 → 2720 | 1472 → 1504 | 712 → 768 |
| `5 + 1` | 42 → 42 | 3200 → 3184 | 1536 → 1632 | 712 → 712 |
| `i: i + 1` | 77 → 77 | 5544 → 5376 | 2264 → 2352 | 1312 → 1312 |
| `i: 1` | 54 → 56 | 3376 → 3280 | 1800 → 2000 | 920 → 960 |
| `obj.name` | 54 → 58 | 3416 → 3440 | 1920 → 2176 | 1248 → 1344 |
| Shadowed alias | 181 → 186 | 12312 → 12328 | 4240 → 4440 | 3384 → 3504 |
| Sum | 300 → 304 | 21384 → 20752 | 5256 → 5392 | 4256 → 4376 |
| Increment | 52 → 53 | 4152 → 4200 | 1808 → 1904 | 984 → 984 |
| Calls | 286 → 290 | 19904 → 19272 | 4984 → 5176 | 3984 → 4104 |
| Traversal | 409 → 414 | 27704 → 26592 | 7528 → 8168 | 6520 → 6880 |
| `#[add 1 2, #[5 + 1, 2 + 3]]` | 155 → 138 | 11184 → 9752 | 3256 → 3672 | 2352 → 2376 |
| 100 literal rows | 928 → 931 | 55696 → 51856 | 11472 → 10040 | 10864 → 9320 |
| 100 updates | 5150 → 5037 | 403032 → 369824 | 49040 → 47560 | 46488 → 46488 |
| 100 `1 + 2 + 3 + 4 + 5` rows | 5251 → 4633 | 544064 → 479976 | 24600 → 16760 | 20640 → 15840 |
| `add` with 1000 literal operands | 3807 → 3531 | 284372 → 183236 | 10120 → 9488 | 9480 → 8752 |

The three workload bodies request 3–4% fewer bytes but make 4–5 more
allocator requests, with peak traced memory up 136–640 B. Dense peak
fell 32%, and the long literal row requested 36% fewer bytes. The long row
measures binding only. A forward completion pass needed a separate pass
over destinations for reader insertion and requested 21,592, 20,112 and
27,736 B on the three bodies. Backwards completion keeps insertion with
the feature that needs it.

The earlier recursive `block` closure
retained the definition scope and all its pending rows until cyclic GC.
Direct `_prepare` recursion removes that cycle. With GC disabled a weak
reference to a capture-free definition scope now clears immediately.

Counting `Get.__init__` calls and checking object identity in the saved
row gave two built, one retained → one built, one retained for each of
`i: i + 1`, `i |keep` and `box.x |keep`. Both addition spellings build
zero getters. A host can also insert the *same* already-selecting `Get`
as both a prefix and a bare input. That bare occurrence needs its own
value-only binding to avoid mutating the caller's getter. See
`test_bare_input_does_not_disable_a_shared_host_getter`. Moving the bare
decision to execution instead increased `callable` checks in the sum from
3,005 to 6,006; the production version retains the binding-time decision.

Two smaller-looking alternatives fail observable contracts. Finishing a
row immediately would freeze `op` in `before: [x op 1]; foreach {op} ops
[none]; do before`. Reconstructing boundaries from source in the second
pass was tried: the counted shadowable alias was classified twice and the
instrumented `pipe` mode compared three or four times instead of once.
The two stages answer different questions: which names can be bound, then
which functions will run. Preparing pipes in the first stage also failed:
an unused `op` with an inaccessible `__signature__` aborted binding even
when the loop would replace it with subtraction. Both `5 op 1` and
`5 |op 1` now yield `4` in that example. The regression tests raise on
inspection; `python -m benchmarks.binding_trace` counts inspections without
aborting so both versions can trace the whole execution. The count fell
from one to zero for each spelling. These are structural changes, not a
reduction in setup work:

| Binding or definition, core calls | Before binding rewrite | Shared iterator | Block-local |
|---|---:|---:|---:|
| `add 5 1` | 25 | 27 | 24 |
| `5 + 1` | 27 | 27 | 24 |
| `i: i + 1` | 38 | 43 | 35 |
| `increment 5` | 22 | 24 | 21 |
| Define `increment` | 67 | 72 | 64 |
| Define sum | 184 | 211 | 175 |
| Define calls | 175 | 201 | 168 |
| Define traversal | 231 | 261 | 222 |

Defining functions includes binding their nested blocks.
The binding traces run whole statements through `execute`; the warm
expression traces below start directly at `evaluate` on a saved row.
Binding `add 5 1` classifies the function once. Compared to the iterator
pass, the update adds four explicit `isinstance` checks (26 → 30).
Definition checks rose from 142 → 175, 137 → 169 and 183 → 210 for
sum, calls and traversal. For the two shadow examples setup went from
117 → 102 and 118 → 103
core calls. The six statement executions retained all
their core, `isinstance` and `callable` totals. The complete 11 warm
execution trees also match the iterator version byte for byte.

* `add 5 1` → `[add, 5, 1]` in both. Pop the original `add`, consume `5`
  then `1`, call `add(5, 1)` → `6`. `is_list` distinguishes addition from
  list extension. Neither signature discovery nor a context check occurs.
* `5 + 1` → `[5, Pipe(add), 1]` in both. Pop `5`; pop the alias; its
  ordinary operation seeds the argument list with `5`, consumes `1`, calls
  the same `add` → `6`. Operand reading only peeks for pipe boundaries.
  `pipe.apply` is `add` itself. It holds the same head as a prefix:
  the actual callable, its implicit argument reader, or a live `Get`.
  Two rows sharing the alias use the same prepared head. The regression
  `test_shared_alias_prepares_only_when_its_target_changes` counts one
  preparation across three uses in two definitions, then one more after
  replacement with a scope-taking function. Replacing a captured target
  clears its head until the next binding or call.
  A live reader takes precedence until removed.
  There is no selected invocation operation, partial or bound method.
  A stack-consuming replacement
  must affect already prepared rows on the next use, not the current call.
  `5 op (replace) op 3` exercises both in one row: addition completes
  with `6`, then the replacement reads `3` from the stack and returns `18`.
  A live `|op` reads its target only when popped. Copying the target
  out of the alias into the row would miss later replacements.
* `i: i + 1`: `[lazy, write(i), get(i), Pipe(add), 1]` becomes
  `[SetName('i'), get(i), Pipe(add), 1]`. Before, two
  `at_head` calls routed the write through `apply_context` and the read
  through `read_name → lookup → dereference`. Now the evaluator passes
  the current stack and scope directly to the write. It evaluates the
  remainder on that stack. `read_name` uses the same `dereference` loop
  as member paths after one lookup. The pipe takes the live `5` as data,
  returns `6`, and `store → bind_name` writes and returns `6`. A computed
  value can also be a lambda that extends an overload set, or an object
  needing a name. `i: 5` uses the same store. For `i: + 1`, `SetName`
  reads the destination as the implicit left input. Only a
  member `Write` needs to locate its receiver before evaluating the RHS,
  skip it on an empty selection or replay it on a vector update.
* `loop-sum 1000`: the host invokes the generic, which selects the lambda,
  binds `count` in a new definition-linked Scope and executes two initial
  writes. `while` receives two Code values once. Both trees have 1,001 tests
  `[get(i), Pipe(lt), get(count)]`, 1,000 pairs of writes as above (the
  first reads `total` and `i`), and a final `get(total)` → `499500`.
  There are 5,003 live lookups and 3,001 ordinary pipe calls; no conversion or
  signature discovery inside the loop. `execute` still checks Code at entry
  because edits must be observed at that boundary.
* `increment 5` → `[scope, Generic(increment), 5]`. The evaluator pops
  the original function. The scope reader consumes `5` and supplies the
  caller. `evaluate` calls the generic with those arguments. Previously
  dispatch consulted a copied arity and filled a score list even for an
  untyped method. The signature now checks the count and typed positions;
  matches are ranked but only competing matches are sorted. The selected
  signature builds one Scope from the parameter/value pairs, inheriting
  the definition directory and caller
  imports/effects. `[get(value), Pipe(add), 1]` returns `6`. In
  `function-calls` this replaces the sum RHS 1,000 times → `1000`.
  The extra frame cannot be shared: a closure or host can retain it.
  Competing overloads rank by typing, fixed/rest, specificity, guards and
  definition order. Guards get separate frames so their writes don't leak.
* `traverse-objects` uses `foreach` over 40 rows. Before, each iterator
  binding used destructuring and mapping update. Now a single sequence item
  binds directly in a native dictionary frame. `if` reads 40 condition
  blocks and only the 26 selected bodies. `obj.visible` and
  `obj.stats.weight` make 66 walks, 92 member reads. Previously all 92
  entered metadata resolution; now unmarked dictionaries use native indexing.
  A live receiver may still be a list (pluck), marked prototype or host.
  Computed keys are classified once; only selections collect locations.
  The 52 scalar writes and final two list entries yield `[26, 533]`.

## Counts and timings

Core calls / `isinstance` operations, including work inside helpers:

| Warm operation | Before | After |
|---|---:|---:|
| `add 5 1` | 4 / 6 | 4 / 5 |
| `5 + 1` | 5 / 6 | 4 / 5 |
| `i: i + 1` | 16 / 9 | 11 / 7 |
| `increment 5` | 23 / 10 | 21 / 10 |
| Sum | 49,051 / 25,017 | 37,045 / 20,020 |
| Calls | 61,051 / 29,017 | 49,045 / 25,020 |
| Traversal | 2,125 / 1,159 | 1,607 / 885 |

There is no `Reference` or `Call` hierarchy and no `at_head` dispatch.
`evaluate` reads a `Get` or calls a destination with the remaining stack.
The table counts explicit `isinstance` calls, not Python class patterns;
the new evaluator uses `match` for getters and writes. Only the final
`total` can select a function. The 3,001 names to the left of a pipe
supply data even if callable. All use the same `Get` as a host path;
`op 3` binds to `[Get(partial(read_name, 'op'), selects_function=True), 3]`.
Sharing `dereference` adds one call per lookup rather than duplicating
reference handling. There is one
lookup, no nested getter and no `StackGet` around a destination.

Prefixes start with `[]`, pipes with `[last]`. Both reach the same
`head(*operands(args, stack, scope))`. A live pipe uses `invoke`, just
like a live prefix. Readers never invoke. Opcode tracing of `evaluate`
counted one `CALL_FUNCTION_EX 0` and no dict building for each spelling
of addition. The directly bound sum counted 3,001 such calls; only
`while` required a keyword call, one `BUILD_MAP` and one `DICT_MERGE`.

Compared with the [separate positional invocation trees](execution_positional.trace),
the [current trees](execution_minimal.trace) no longer contain `positional`
or `with_keywords`. The sum loses 3,001 and 2 calls respectively, the call
workload 3,001 and 1,002, traversal 52 and 42. The shared head dispatch
adds one builtin `callable` test per pipe: sum 4 → 3,005, calls 1,004 →
4,005, traversal 85 → 137. No signature or context lookup occurs there.
Compared with the version before the binding rewrite, warm core call totals
are unchanged. `Generic.__call__` constructs the selected frame before
`Lambda.run`, rather than having `Lambda.run` construct it internally.

### What the shared head removes

Previously a pipe stored a target, a reader, a context and a prepared
head. The evaluator checked for a missing head, fetched the reader twice
and invoked the live target in a separate branch. Now a pipe stores the
target and the head. `reader` and `context` expose the corresponding head
without maintaining parallel state. Changing `target` while a reader is
active changes what will be used once the reader is cleared.

The evaluator takes `[]` or `[last]` into one match on that head. For a
live pipe, the left argument means the result of the read must be invoked.
For a prefix, only a name or member read can select a function. Binding
marks the getter in place once its following boundary is known. A bare
input is a value read.
The live alias and explicit-pipe examples went from 47 → 45 and 46 → 44
core calls. The 11 warm trees were byte-identical across this change;
the profiler does not count class patterns or argument-list allocation.

After getters, writes and ordinary functions, `evaluate`
distinguishes an implicit input from literal data and rejects a pipe without
a left value. The implicit-input branch runs once for `while` in the sum
and 1,001 times in the calls workload. There are no such checks on reads,
assignments or ordinary prefix calls. No `lazy_arguments` run in the sum.
Disabling the signature table, context discovery, `Pipe.bind` and the lazy reader
after binding still gives `499500`.

Seven-sample unprofiled medians in µs, `python_overhead.py`:

| Workload | Python before → after | SLIP before → after | SLIP change |
|---|---:|---:|---:|
| Sum | 35.28 → 35.26 | 5,348.43 → 5,070.27 | −5.2% |
| Calls | 60.05 → 57.87 | 8,713.33 → 8,212.19 | −5.8% |
| Traversal | 1.60 → 1.46 | 400.68 → 298.57 | −25.5% |

The preceding iterator binder measured 5,049.44, 8,256.46 and 304.75 µs.
Changes of +0.4%, −0.5% and −2.0% in warm measurements do not measure
binding: definitions are prepared outside the timed batches. The profiler
recorded identical runtime call counts on each workload.

Both reports have matching harness, workload hashes, environment and settings.
Results, unchanged inputs and empty effects were checked. Baseline SHA-256:
`ad42460fe7a6d114866c3f6bd49c58955bb05ea8177a4d017e1fe70e75bf4b6b`.

## Where the time goes

Separate rotating seven-sample batches (`python -m benchmarks.execution_layers`),
µs before → after. These are matched stages, not additive profiler estimates.

| Driver and reduction | Sum | Traversal |
|---|---:|---:|
| Python | 37.53 → 35.32 | 1.47 → 1.47 |
| Resolved minimal reducer | 1,030.97 → 976.04 | 27.08 → 26.54 |
| Production pop, same dict, getters and operators | 1,985.92 → 2,131.00 | 46.81 → 52.71 |
| Bound SLIP reads, paths and arithmetic | 3,422.27 → 3,454.99 | 184.15 → 150.50 |
| Interpreted writes, Python while | 5,121.46 → 4,678.38 | — |
| Whole SLIP function | 5,848.30 → 5,011.09 | 426.20 → 295.36 |

The reducer indexes alternating binary terms; it does not pop a copy,
consume arbitrary arguments, or distinguish callable data from calls.
The first four rows use Python control and stores. The Scope driver also
assigns the shared namespace to the frame on each reduction. The last sum
step includes Code execution, frame and call overhead as well as control.
For traversal the last step includes both stores and lazy control.

Holding the interpreted call loop fixed, native increment took 5,174.13 →
4,535.81 µs, a SLIP lambda 8,413.64 → 7,564.07, and that lambda through
its generic 8,999.68 → 8,072.54. Most of the extra cost is context, frame
and body execution, not overload ranking.
