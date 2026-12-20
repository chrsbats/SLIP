# Nim port plan

## Python and Nim interoperability

### Objective and current status

Gate A established [native parity](HISTORY.md#native-parity-and-performance).
The [position-based stack](HISTORY.md#native-position-based-stack) is in use.
Process and datastore cases still need their real dependencies. Follow
[SPEC.md](SPEC.md) “Python-suite conformance and process/datastore interoperability”.
See [verification](README.md#verification) for the commands to rerun Gate A.

### B. Deliver the persistent Python-to-Nim process bridge

After Gate A, turn the proven test transport into a small supported process API.
Recommended shape, with exact executable mode/wire fields settled before coding:

- `from slip_nim import ScriptRunner`; the context manager owns one long-lived
  native child, sends source/public JSON calls and exposes familiar result fields.
  Repeated calls retain the same Evaluator, definitions and prepared functions.
- Use framed JSON over stdin/stdout, initially one outstanding call per runner.
  Reserve stdout for protocol messages; return ordered script effects as data and
  handle process diagnostics separately. Define bytes, large integers, path/error
  enums and unsupported/native-reference results explicitly; never stringify away
  a type distinction just to make a test pass.
- Reuse the same evaluator/public-command APIs. Keep ordinary file/REPL behavior.
  Python functions are not serialized into the child; native callbacks stay native.
  Application-owned operations, when needed, use explicit named messages in D.
- Implement clean EOF/shutdown, idempotent close, child-exit/error reporting and
  cleanup when either side fails. A lost response must not silently restart and
  replay a potentially mutating request.

**Gate B:** pytest uses the public Python wrapper and a real relocated native
bundle outside the checkout. Verify multi-call state, isolated results/effects,
multiline source, syntax/runtime errors, binary/integer boundaries, independent
runners, stderr handling, EOF, unexpected child death and cleanup. No nimpy/CPython
extension or shared GIL management is required.

### C. Add the shared persistent datastore interface

1. **C1: Establish the common Value/container boundary.** Use one actual
   heterogeneous Nim data representation and common mapping/sequence operations
   for in-memory data and persistent RD/RL. JSON/YAML/TOML and literals continue to
   produce that representation. Etcher reads produce it directly: no independent
   Etcher-value graph converted to a SLIP-value graph and no per-call world snapshot.
   Retain SLIP executable/Scope/prototype capabilities while keeping persistence
   encoding confined to Etcher. Settle the smallest shared module/package ownership
   and how SLIP-specific values coexist before refactoring; a Value rename alone
   does not create an interoperable storage boundary.
2. **C2: Native Etcher in the Etcher project.** Implement SQLite-compatible DB/RD/RL
   over that data interface. Pin the target storage/library version first: this
   checkout locks Etcher 0.2.0, Domain requires >=0.2.1 and the inspected Etcher
   checkout is 0.2.3. Verify actual format compatibility rather than assuming it.
   Preserve namespaces/UIDs, scalar encoding, shared links, repeated-parent links,
   root reachability/orphan-cycle cleanup and the documented transaction protocol.
   Native dict/list syntax operations persist through container methods without
   application save/flush steps. Native memory cleanup and persisted-graph GC retain
   their separate ownership. Implement the needed SQLite path first; additional
   backends or standalone-library features require an observed need.
3. **C3: Live SLIP container/Scope use.** Route container reads/writes/deletes,
   membership, length and iteration through the shared operations, including paths,
   query/slice mutation and collection helpers currently accessing concrete tables
   or sequences. Hydrate marked mappings into Scopes retaining persistent bindings;
   nested access stays live and prototypes resolve in the receiving evaluator.
   Preserve `as-slip` identity, sharing/cycles, once-only reads and runner
   isolation. Saved references keep the original object across replacement.
4. **C4: Decide the language entry API.** The user suggested letting a SLIP script
   explicitly select/open the SQLite database instead of requiring constructor-only
   host injection. Proposed for both Python and Nim SLIP; exact API/name and initial
   rollout need agreement before implementation. Define path/namespace selection,
   connection ownership, borrowed stores and close behavior. Avoid an implicit
   database or implicit persistence of executable functions/frames.

**Gate C:** real disposable cross-process tests: Python writes -> Nim reads and
mutates -> Python observes; Nim writes -> Python reads; reopen both ways; shared
children/cycles; nested Scope dispatch and mutation; deletes/GC; isolated namespaces;
transaction conflicts and failed/abandoned batches. Exercise the reference cases
from `test_host_views.py` and `legacy/test_persistent_data.py`. Preserve Etcher's
documented concurrency guarantees rather than assuming read-modify-write atomicity.
Close every A case blocked on the datastore before claiming full conformance.

### D. Prove the MUD/Domain interoperability boundary

- Reuse Domain's existing public/internal JSON command APIs, authenticated actor
  arguments, live `contents` root and temporary internal context. Attach the shared
  database/namespace/root reference instead of shipping the persistent world graph.
- Carry Python-owned primitives such as create/delete, movement/reparenting and
  queue/effect operations as named request/response messages. Define synchronous
  servicing without same-runner reentry. Avoid holding a datastore write transaction
  while waiting for a Python primitive that needs to write that store.
- Preserve Domain's lifecycle and authority: Python orders Actions and generic host
  commits; SLIP resolves mechanics and factual emissions. Shared SQLite is storage,
  not another scheduler, deferred-write lifecycle or mechanics engine.
- Use disposable consumer environments and databases. Do not change Domain's frozen
  SLIP pin, live stores or release artifacts as a side effect of bridge development.

**Gate D:** one preloaded child executes a real public command, hydrates persisted
typed entities, calls a named host primitive, observes its committed change in the
same resolution and returns ordered factual effects. Python observes persistent
state and records the normal Action/Event outcome. Verify isolation, close/reopen,
failure propagation and existing locale ordering; repeat the full conformance and
native debug/release gates after the value/storage changes. Save/read back consumer
and final source-matched evidence; update this plan and public API examples.

### Boundaries and decisions still open

- Close each blocked case against its real dependency at B or C.
  Confirm any new semantic conflicts explicitly.
- Select the common Value module packaging and the script-level datastore-opening
  API at C; assistant examples in discussion are proposals, not implemented APIs.
- Keep local task/sleep suspension, resolver/this authority, inferred signatures,
  and general remote `slip://` execution outside this work.
  A local pipe process boundary does not reopen those features.
- Etcher-repository changes, the production bridge, Domain migration and
  publication need a subsequent execution instruction.
