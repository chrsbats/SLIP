# Python SLIP teaching audit

Read the tables in chapter order. Each row identifies the lesson by its
heading or worked example, the decision it teaches and what distinguishes
the result from the tempting alternative. This is a manual review of the
numbered guides, not a word-count test.

`test_documentation_examples.py` parses the fences and executes the `-- =>`
checks, selected workflows and Python examples. A result below can also be
explained in prose or verified by a focused runtime test. In particular,
the scheduling and lost-reply cases need controlled callers; the two
withdrawals alone demonstrate queue order, not simultaneous execution.

## 01 — from a script to a report

Compared `grammar/slip_grammar.yaml`, `slip_path.yaml`, `slip_sig.yaml`,
`slip_syntax.py`, `slip_core.py` and `slip_resources.py` with the examples.
Behavior checks: `test_strings`, `test_argument_consumption`, `test_pop_core`,
`test_membership`, `test_file_resources`, `test_http_resources`.

| Lesson | Problem and choice | Observable result |
|---|---|---|
| Script file / REPL | Bind names with `:`, annotate with comments, display a value and return another | Karl's message is output; the final HP is 120 |
| Expressions | Group a calculation or sequence statements with `;` | Left-to-right gives 30; grouping gives 20; unequal counts give true |
| Numbers, booleans, none | Count with `int`, measure with `float`, distinguish `boolean` false from `none` | A missing reading isn't zero; converting invalid text produces none |
| Strings | Keep a literal path (`string`) or interpolate a greeting (`i-string`); control escapes and indentation | Two lines with Karl's name and no framing blank lines; a converted reading gives 13.5 |
| Lists and dicts | Choose positional `list` or keyed `dict`; index, compute a key and test membership | First item 10, sensor A, present reading even though none, absent units; generated weight key gives 12 |
| Function calls / pipe / `fn` | Name a reusable bonus rule; declare parameters with a `sig` and defer the body as `code` | Bonus raises 5 to 15; grouped prefix and piped calls both give 13; ungrouped extra operands fail |
| `if` / Guard a read | Select one block, or use `when` and short-circuit `and`/`or` before looking up an optional field | 40 HP selects Wounded; missing rush flag causes no read error |
| `while` / `for` | Stop on changing state or count a known range with an implicit-left update | Countdown stops at zero; 1 through 3 total 6 |
| `foreach` | Visit items or unpack key/value pairs | Bolts and washers total 20 |
| Take part of a list | Read a page or replace a span | Two days become one closure; Thursday survives |
| Filtering / pluck | Select by relative field, implicit comparison or named pipe; project fields | Jaina alone qualifies; cost filter returns original order units, not costs |
| Build vs update | Keep a summary or write through a selection, broadcasting, matching values or computing per target | 45 becomes 49.5; sensor fields become 12 and 17 while saved readings stay zero |
| Delete exactly | Remove a leaf or filtered rows | Removed HP is 10, empty parent survives; only the three-day offer remains |
| File report | Read by extension, continue a path, reshape and write | First player Karl; saved report counts one wounded player |
| HTTP read | Reuse a decoded roster or query it directly | Same object as the file; both names vs only Karl above 100 HP |
| Effects / failures | Separate output, diagnostics and structured events from `return`; quote a `path` as a domain label | Row 7 survives in both the failure data and the captured diagnostic |
| `do` / HTTP failures | Recover from domain, calculation or protocol errors; request full mode for headers | Division fails inside the block; 503 preserves the old file; full mode exposes the ETag and status |

The first script explains assignment and interpolation inline. Grouping
precedes nested calls; the `fn` parameter pattern precedes loop patterns.
Fields and membership precede short-circuit reads. Filtering precedes
file queries. Backticks and `do` precede the full-response example.

## 02 — sharing rules in a sequential program

Compared `slip_core.py`, `root.slip` and `slip_library.py` with
`test_bind_once`, `test_scope_functions`, `test_dispatch_precedence`,
`test_schema_refs_examples` and `test_runtime_http_and_import`.

| Lesson | Problem and choice | Observable result |
|---|---|---|
| 1.1–1.2 | Import a file or block into a namespace; shadow rather than patch | Math gives 30, the local wrapper 31; separate imports see 100 and 7 |
| Function bindings | Capture a known function with `core-function`, read live operands or pass a `function` parameter | Reports use the same new rate but give 12 and 8; supplied operations give 11 and 9 |
| 1.3–1.4 | Re-export a rule through a world module | Caller and combat module both see 110 |
| Shared state | Save a reference, shallow copy, deep clone or select just one branch with `::` | Saved, cloned and replaced HP are 90, 120 and 50; Leeds doesn't replace York |
| Shared limits | Check before changing state; catch a refusal outside the rule | Invalid damage leaves 20, valid damage stops at zero; `do` isn't rollback |
| 2.1–2.2 | Turn a dict into a `scope`, link defaults with `inherit`, instantiate with `create`, inspect ancestry with `is-a` | Deleting a local override reveals inherited 100; membership sees it, local keys don't |
| 2.3 | Type a parameter, then extend a generic for a more specific prototype | The same heal call yields 110 or 120 |
| 2.2, 2.4–2.5 | Configure with `with` or override one imported operation in a wrapper | Instance gets 80 without changing 100; customized add and re-exported multiply both give 6 |
| 3.1–3.3 | Follow HP with `ref`, derive a display flag with `cell` | A hit changes the next read from false to true |
| 4.1–4.3 | Replace branching with fallback, guarded methods and overlapping cases | Physical then fire leave 90; later matching large-fire rule takes 60 |
| 4.4–4.6 | Dispatch on prototype, primitive or multiple parameters; collect rest arguments | Player beats fallback, string types differ, extra tags select variadic form, unmatched ice reports candidates |
| 5.1–5.7 | Update before observing; tag events for listeners | Combat event contains 45 before the UI reports the wound |
| 6.1–6.3 | Attach examples and run one rule or a local scope | One pass; mismatch reports expected 4 vs actual 5; module summary 1/1/0 |

The import explains a shadow before relying on one. Copying is shown on
plain dicts before inheritance. A typed parameter precedes competing methods.
Cells and effects precede the tick. Neither 01 nor 02 requires a service.

## 03 — specialized problems and embedding

Compared the same grammar and library with `slip_embedding.py`, `slip_public.py`
and `slip_resources.py`. Focused checks include `test_value_operations`,
`test_remaining_values`, `test_named_calls`, `test_callable_pipelines`,
`test_explicit_execution`, `test_interpreter_audit`, `test_source_printing`,
`test_native_scopes`, `test_metadata_cache`, `test_host_views` and `test_public_api`.

| Lesson | Problem and choice | Observable result |
|---|---|---|
| Incoming order | Reuse a schema and validate instead of converting blindly | Extra source field drops out; text quantity reports `invalid` at quantity |
| Find a bad field | Inspect with `type-of` or a category predicate | A single dict becomes a batch of one |
| Missing information | Distinguish optional, defaulted and explicitly supplied fields | Rush defaults false; note stays absent |
| Reuse a schema | Nest an address, then inherit and specialize an order | Country defaults GB; express overrides rush to true |
| Accept more than one type | Compose constraints with `or`, `and`, `id` and named unions | Numeric and text SKUs work; only prefixed key qualifies; dict and scope share a label rule |
| Transform a batch | Split and destructure a row; replace, join, find and indent text | A7 and 12; Depot starts at index 10; both note lines get a prefix |
| Pair names with counts | Zip columns, unpack pairs, inspect and update fields | Stock keys A7/B2 retain order, counts become 12/6 |
| Ranked counts / depot | Add, sort, reverse or replace items in a new list | Original counts and route survive the alternative presentation |
| Apply the same rule | Filter, map, then reduce; choose rounding or powers and roots | Complete packs total 8; five items need three boxes; distance is 5 |
| Choose a rate | Order lazy alternatives with `cond` | Eight boxes cost 16 |
| Simulation | Seed random sampling and step a range | Replaying the seed repeats both draws; indexes 0, 2, 4 |
| Exchange data | Decode, encode or serialize an effect rather than pass a native record | JSON to TOML round trip retains quantity 3 |
| Pack binary data | Choose signed/unsigned, floating or bit packing for a device | Little-endian bytes 2 and 1, text ABC, switch mask 160 |
| Destination / directory | Retain a resource handle, put/get/delete, or read a directory as bytes | Preview yields A7; binary file decodes to AB |
| HTTP request | Set content type and retry policy on a POST; read XML by media type | Mock order 42 and nested stock SKU A7 |
| Pass behavior | Pass a clock, group a call, bind an infix alias or pipe through a parameter | Same clock answers true/false; bare clock stays callable, grouped clock gives 42 |
| Closure / partial / compose | Retain a setting, save a prefix or reuse a chain | Surcharge gives 17; trap can run twice; double then ceil gives 3 |
| Call / wrap | Replay positional, named, mixed and named-rest values; log and forward | All three hits leave 7; tags stay a list; wrapper keeps names separate |
| Inspect a rule | Read copied `get-sig`, result annotation and scope metadata | Units and declared result are inspectable without charging; prototype has a positive identity |
| Modified interface | Edit a detached signature or construct one from fields with `sig` | Estimate accepts 1.5 while original rejects it; generated charge returns 12 |
| Rule body | Inspect methods, print symbolic Code, clone and edit a row | Two forms; changing the rate on a copy gives 8 alongside original 6 |
| `run` / `run-with` | Isolate temporary names or target a particular scope | Temporary x disappears; target keeps a=10 while result is 20 |
| Caller / local name | Follow `current-scope`, bind and execute caller Code, declare a binding argument | Two steps increment twice; chosen column is visible in the body and afterwards |
| Saved row | Edit the same exposed Code twice | Subsequent runs give 30 then 40 |
| Stop in a loop / constructors | Return mid-search; build data from code with `list` and `dict` | First large value 12; generated list 1/2/3 and field 6 |
| Dynamic invocation | Build or join a path, choose root/current/parent or compute key and receiver | Late action doubles 6, shadow comparison gives 5/3/6, both bin reads give C |
| Dynamic writes / deletion | Invoke set/delete paths; evaluate deletion options once after a batch | Clearing returns A7; one audit message reports one remaining offer |
| Inject / splice | Insert one value, expand arguments or supply statements in a loaded template | Single insertion gives 15, expanded call 5, file template 32 |
| Python integration | Run source or preload files, expose indexed data and marked methods, reuse a runner | One script returns 30; later calls can use loaded definitions and live host data |
| Persisted data | Choose host lookup or raw data, recognize metadata and resolve a named prototype with `as-slip` | Stored location room-1 remains readable; marked Character selects typed rule |
| Typed commands | Adapt IDs with `command`, expose with `public`, discover forms and supply trusted host arguments | Only public names appear; taking the apple links its owner to the original Ada object |
| Command schema / source | Validate JSON, run calls in order or translate one literal call without running it | Shortcut yields the same take envelope without actor or original text from the client |

Schema defaults build on 02's prototypes, failure handling on 01's `do`.
Batch callbacks use the earlier `apply` example. Reflection starts with a
known signature before editing it. Code execution precedes expansion.
The host registry and typed dispatch precede ID translation and public JSON.

## 04–05 — choosing a design and coordinating independent callers

Compared `slip_jobs.py`, `slip_embedding.py` and `slip_resolvers.py` with
`test_io_jobs`, `test_resolvers` and the best-practices workflow tests.

| Lesson | Problem and choice | Observable result |
|---|---|---|
| 04 common path / local rebinding | Customize one rule without patching shared code | Wrapper adds one point of damage locally |
| 04 dispatch / observation / host boundaries | Keep policy, derived display and infrastructure separate | Fire doubles damage; a live display follows HP without changing the rule |
| 05 background I/O | Submit both suppliers before collecting; poll SLIP jobs or Python Futures | Requests can overlap while the host continues; premature `job-result` fails |
| Worker / opt-out | Choose synchronous reads or external async operations and close the runner | Foreground reads still work with background I/O off; jobs aren't arbitrary SLIP tasks |
| Resolver | Start with one ordinary withdrawal, then put competing checks and changes in one owner turn | First 70 leaves 30; second is refused; a named Bank method also queues |
| Later failure | Let failure escape the transaction, catch it at the caller | Below-minimum withdrawal restores 100 |
| Statement / original data | Distinguish working references from committed path reads and selected copies | During transfer the working balance is 90 and the statement still shows 100 and 50; after publication it shows 90 and 60. Editing outside inputs doesn't edit Bank |
| Submitted transactions | Submit with the receiver and queue a balance check | Deposit and read both give 110; two purchases produce one refusal and 30 left |
| Independent owners | Decide what must commit together | Failed delivery restores Shop's count but leaves Bank at 90 |
| Lost reply | Distinguish retransmission from a new purchase | Retries share one outcome, two calls charge twice; saved jobs survive record cleanup |

04 applies earlier rules. 05 relies on 03's runner for polling, then
reintroduces the sequential withdrawal before adding competing callers.
It distinguishes copying from consistency and separates local guarantees
from planned restart recovery and remote execution.

Prefix operators and their infix aliases, `core-*` primitive spellings,
predicate siblings, numeric widths and codec variants share lessons.
`command-method` and `command-handler` implement `command`; they aren't
additional application workflows. Cache configuration, worker limits and
full method ranking belong in Appendix A. Neither planned typed tables
nor unsupported `task`/`sleep` are counted as working capabilities.
