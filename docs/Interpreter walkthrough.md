# Reading the Python interpreter

Start with one question: **what can we decide now, and what must wait
until the next call?** The pseudocode below follows the production
functions. Names such as `read_local` describe operations, not extra
runtime objects.

## 1. Follow one closure

```text
make-adder: fn {n} [fn {x} [x + n]]
closed: make-adder 1
closed 4
```

When `make-adder 1` runs, its frame contains `n = 1`. The inner function
keeps that frame as its definition environment. It does not copy `n`
into its expression. Here is the ordinary path through
[`Lambda`, `Generic.select`, `Sig.frame` and `execute`](../slip/slip_core.py):

```text
define {x} [x + n] in the frame containing n:
    remember that frame
    save [Get(x), Pipe(add), Get(n)]

call closed with 4:
    match the signature
    make a frame with x = 4, parent = remembered frame, caller = current caller
    use the caller's effects list
    evaluate a shallow reversed copy of the saved row
```

`evaluate` pops `Get(x)` and obtains 4. The next pop is `Pipe(add)`.
`operands` starts with `[4]`, pops `Get(n)` and finds 1 in the parent.
Python receives `add(4, 1)`. A second call makes a fresh frame and working
list, but uses the same saved row. No parsing, binding or search for `+`
is needed. An explicit return exits at `Lambda.run`.

## 2. Binding: why can't we decide everything left to right?

Suppose `op` currently means addition and `ops` contains subtraction.

```text
before: [5 op 1]
foreach {op} ops [none]
do before
```

The block is **written before** the loop but **executed after** it.
`foreach` can put `op` in the invocation frame. Hard-wiring addition
would give 6 instead of 4. Looking up *every* operation on every call
would let later changes to unrelated definitions redirect saved code.

Read `bind_expressions` in [slip_core.py](../slip/slip_core.py) as three
questions. `pending` is temporary binding work, never evaluator input.

```text
bind a function body:
    1. Which names are local?
       start with parameters; collect destinations, including later writes
       visit groups, list entries, interpolation, indices and slice bounds
       check which call receives each literal block
       leave a known function constructor's body for its own definition
       include writes in blocks that can run here, such as do and if
       start a child frame for dictionary fields and predicates

    2. Which calls might introduce more names?
       discover each row, retaining resolved words and pipe boundaries
       skip destinations to find the prefix head
       distinguish a called head from a value passed into a pipe
       for each binder call, read its binds metadata and signature operand
       retain nested rows for the same analysis; never run a getter

    3. What should the evaluator receive?
       once all possible shadows are known, convert each retained row
       save the resulting lists on their blocks
```

| Source use | Save | At execution |
|---|---|---|
| `5` | `5` | Pass it through |
| `x` is a parameter, data or unresolved | Getter | Read the current value |
| `add` is a stable callable | The function itself | Use that object |
| Known `op` may be shadowed | Getter retaining the original callable | Search nearer bindings, otherwise use the retained object |
| `keep foreach` | `foreach` as an operand | Pass the function; it introduces no names here |
| `foreach {op} ...` | Binder call | The loop can install `op` |

For a dynamic binder or unknown signature, the set of introduced names
is unknown. That is why `binding_names` can put `_MISSING` in `shadowed`.
For a pipe, argument zero comes from the left. Only a bare left input
can supply a known signature without executing the preceding call.

`captured_value` checks the receiving frame even when explicitly executing
in the definition frame itself. In an ordinary call it stops **before**
looking up the name in the outer definition frame. It detects intervening
cycles. Top-level statements instead bind individually in execution order.

Suppose `op` means addition when `f` is defined:

```text
op: core-function `add`
f: fn {} [inner: fn {} [op: 0]; inner; op 10 3]
op: core-function `sub`
f
```

The result is **13**. `prefix_position` skips assignment destinations
both when identifying a function body and when preparing a call.
`frame_names` checks the constructor by callable identity, so an alias
of `fn` works too. The inner body stays symbolic
until `inner` is defined. Its assignment belongs to the inner call.
In contrast, `do [op: 0]` writes in the caller's frame.

### Possible shadows travel down, never back up

Which `op` does the final expression use? The list is empty, so the
predicate never runs. Its loop variable belongs to the predicate alone.

```text
rows: #[]
op: core-function `add`
here: current-scope
b: core-bind [rows[.hp = (foreach {op} #[1] [none])]; op 10 3] here
op: core-function `sub`
core-execute b here
```

The result is **13**, just as it would be without the filter. The outer
row holds the addition function itself. Replacing `op` in `here` costs
that row no lookup or conversion.

```text
discover a block:
    same frame -> share the current set of possible binders
    child frame -> keep references to enclosing sets and append a new set
    record binders only in the last set
    save the resolved rows and their sequence of sets in pending

after discovering all blocks:
    for each pending block:
        visible shadows = union of its sets
        emit the resolved rows using those shadows
```

An earlier child sees a later outer binder because the sets are shared
until discovery finishes. `frames` holds sets of names, not live Scopes.
Only a shadowable capture needs to search nearer bindings. Its getter
knows how many child frames separate it from the receiving frame. This
lets a predicate reach `here` during `core-execute` without searching
past an ordinary call frame into its definition.

Assignments follow the frame that runs them. Suppose an outer `op` is
a function returning 99. Each example starts in a fresh function call:

| Body | Result | Where `op: 0` writes |
|---|---:|---|
| `#[op: 0]; op` | 0 | Current frame |
| `"{{op: 0}}"; op` | 0 | Current frame |
| `#{op: 0}; op` | 99 | Dictionary's child frame |

## 3. Editable Code: which rows are authoritative?

Take two results of the same literal `[op 10 3]`, prepared when `op`
means addition. Replace the environment's `op` with subtraction.

| Action | First literal | Second literal |
|---|---:|---:|
| Execute without editing | 13 | 13 |
| Save the first literal's row and change `3` to `4` | 6 | 13 |
| Change `4` to `5` through that same saved row | 5 | 13 |

The alias to the row explains why marking a block dirty only when its
own setter runs would fail. Read `Code.literal`, `data`, `prepared` and
`_same_syntax` in [slip_core.py](../slip/slip_core.py).

```text
literal(prepared block):
    borrow the block as the snapshot
    remember the enclosing live names and possible shadows
    own no editable rows yet

expose rows:
    if still borrowed, copy the symbolic rows once
    retain native objects inserted into those rows
    return the same editable rows on subsequent accesses

prepare for execution in receiver:
    ordinary Code -> use its saved stacks, if any
    unexposed literal -> use its snapshot's stacks immediately
    exposed literal:
        if syntax still matches and preparation applies here, reuse it
        otherwise bind the visible rows with the saved binding inputs
        remember this preparation and a weak reference to the receiver
```

Original captures can travel between receivers. Work prepared after an
edit belongs to the receiving Scope. Replacing an inserted native list
with an equal but different list counts as a change. A resolver transfer
can do exactly that. On commit, row shadows publish the rows and
`publish_preparation` publishes the matching snapshot and receiver.

### Inspecting preparation is read-only

`Code.stacks` calls `prepared()` without a receiver. Change the saved
`3` to `4`: inspection returns `None` because the saved work no longer
matches. Restore `3` before execution and the original row still adds
to **13**, with or without inspection. A failed attempt to prepare an
invalid edit also leaves the last successful preparation intact.

```text
if saved work still applies: return it
if only inspecting: return no applicable work
otherwise: bind successfully, then replace the saved work
```

That keeps the old snapshot for comparison without executing stale work.

## 4. Scopes and persistence: where does `alice.hp` come from?

```text
read an ordinary field:
    try the receiver's own field
    if present, return it, even if it is none or false
    on a miss, follow one parent at a time:
        lexical frame -> its live parent
        marked data -> its prototype, resolving a name in the receiving environment
        reject a repeated identity
        return the first present field
    report the missing field
```

`Scope.lookup` reads its bindings directly. A `run-with` frame borrows
a receiver, so its local read uses
`member_value` to include the receiver's own prototype. Only a `KeyError`
starts `inherited_value`. It asks `scope_chain` for parents and tries the
same local read on each frame. A host override of `lookup` takes over the
search. A frame has Python identity; two persistent handles can identify
the same database record.

For `world.players.alice.hp: - 10`, locate Alice through the current host
links, read the old `hp` once, subtract 10 and store on Alice. If 100 came
from `Player`, Alice now owns 90; `Player.hp` stays 100. If `world.leader`
links to the same stored Alice, it sees 90 too. Replacing only the `alice`
link leaves `leader` pointing at the original record.

The cache in [slip_persistence.py](../slip/slip_persistence.py) answers
three different questions:

| Question | Where the fact belongs | What changes it |
|---|---|---|
| Which marker is linked? | Object record | Replacing or deleting `meta` or `__slip__` |
| Does that marker describe a Scope? | Shared marker record | Runtime `parent`/`type-id` or stored `version`/`type` edits |
| Which prototype is named? | Marker record | Editing `parent` or `prototype` |

Try valid runtime `meta` before stored `__slip__`. Invalid stored metadata
raises an error. `_field` reads directly when there is no cache. For an
Etcher record it remembers the field or its absence, never the caller's
default, the resolved lexical binding or `hp`. `metadata_field` tries
`prototype` only if `parent` is absent. Each edit invalidates the actual
field and any validation that depends on it, on that record alone.

## 5. Resolvers: follow one withdrawal

`this.accounts.alice.balance: - amount` has the same arithmetic as a
local update. The difference is **who can see the write, and when**.
Start with Alice at 100 and `amount` at 10.

| Observer | While the writer is paused after subtraction | After success | After rejection instead |
|---|---:|---:|---:|
| Helper reading the working account | 90 | Working reference expires | Working reference expires |
| External `Bank::accounts.alice.balance` | 100 | 90 | 100 |
| Next queued caller | Waiting | 90 | 100 |

Read `Generic.select` in [slip_core.py](../slip/slip_core.py), then
`Owner.dispatch`, `turn` and `commit` in
[slip_resolvers.py](../slip/slip_resolvers.py).

```text
route the call:
    transaction-only name -> queue before selecting an overload
    mixed name -> try ranked candidates until one wins or needs its owner
    copy submitted arguments together, preserving shared links
    in the owner's turn, match the published methods again
    skip ordinary guards already declined; substitute the working root for this

turn(operation):
    install the owner, services and metadata context
    try:
        working = view(committed root)
        answer = copy out the result of operation()
        commit()
        return answer
    always:
        restore the previous context and discard this turn's views and edits
```

If the operation or the result copy fails, execution skips `commit`.
The same `finally` block clears the turn on either exit.

### Why there are three different ways to handle an object

| Operation | Example | Result |
|---|---|---|
| `admit` | Store a caller's dictionary in Bank | Private copy, or the original link for data Bank already owns |
| `view` | Read an account through `this` | One working view per original, created on demand |
| `clone_data` | Return a dictionary or read it through `::` | Detached data; service handles retain identity |

Remember a copy or view **before** visiting its children. That preserves
both `a.child is b.child` and `child.self is child`. A working reference
allows reads; only a destination rooted at `this` authorizes a write.

```text
read a working slot:
    pending deletion -> missing
    pending replacement -> read that link
    otherwise -> read the committed link
    return the working view of the linked value

write a working slot:
    for a replacement:
        keep an internal link or copy incoming data into the owner
    buffer the replacement or deletion

commit:
    under the publication lock:
        wait for outstanding committed readers
        publish changed slots, reflected fields and Code preparation
```

A resizing list edit first makes one shallow copy with pending slot
writes applied. Deleting a link does not search the bank for other links.
If two slots point to Alice, deleting one leaves the other pointing to
the same account. Deleting both grants no write authority to a saved
alias. Python collects the account when unreachable, even if it refers
to itself.

External reads hold their reservations through computed keys, predicates
and the final copy. `walk` releases them on exceptional exits too.

### Why retrying does not withdraw twice

```text
request:
    choose one UUID
    for a synchronous wait, reject a dependency cycle before waiting
    retry delivery up to three times on connection or timeout errors
        accept(UUID) returns the existing Future or queues one turn
    return the Future for submission, otherwise obtain its result
    always end delivery and release wait dependencies
```

The result is obtained **outside** the retry loop. A timeout raised by
the method is an outcome, not a lost delivery. The request record is
released after both delivery and execution finish. This guarantee is
local to the running process. A nested Bank commit survives a later
failure of Shop's separate turn.

## 6. Paths: which slots change?

```text
players: #[#{hp: 10}, #{hp: 70}, #{hp: 40}]
players.hp[< 50]: + 10
players.hp
```

The update returns `[20, 50]`. The final read returns `[20, 70, 50]`.
How does the last update find the third player rather than the second?

Start at `convert_path` and `path_access` in
[slip_core.py](../slip/slip_core.py). Binding keeps the starting operation
and the kinds of the steps. It doesn't read the players. On a scalar path
like `players[0].hp`, `walk` follows the keys directly. A writer stops at
the last container and key. Neither needs a list of matches.

```text
walk the current receiver:
    for each step:
        resolve a computed key once
        on the first selection, expand this receiver and finish_many
        on the last write step, return the destination
        otherwise read the field and continue
    return the final value

finish_many:
    for each remaining step:
        resolve the key once for the whole stage, even if no hits remain
        for each location and tested value:
            use the tested value if present, otherwise read the slot
            expand_one into the next stage
    return locations for a write, values for a read
```

For `players.hp`, `expand_one` produces three locations, each with an
unread value. `value_of` reads those slots. `Query.matches` tests each
value with `.` bound to it. It keeps `(first.hp, 10)` and `(third.hp, 40)`.
`Write.__call__` gives `update_member` the tested numbers, so the addition
doesn't read either field again. `store` writes to the original slots.
Deletion visits selected slots in reverse so list indices stay valid.

Contrast `players[.hp < 50].hp`: the predicate keeps **players**, not
numbers. The final `.hp` asks for a new field read on each surviving player.

```text
n: 5
item: #{x: cell {} [emit 'read' n; n]}
rows: #[item]
n: 8
rows.x[> 0]
```

The result is `[8]` with one `read` effect. `read_derived` follows a
reference or cell before continuing the path. The predicate retains the
number, so returning it does not run the cell again. Writing through the
cell is an error. `::` copies only the final selection, using one copy
operation so shared references stay shared.

## 7. Dispatch: which function runs?

```text
route: fn {load} ['truck']
route: fn {load: int |where load <= 5} ['cycle']
#[route 2, route 9]
```

Both integers match both signatures. The typed method gets the first
chance. Its guard accepts 2 but declines 9, so the result is
`['cycle', 'truck']`.

`operands` has already evaluated the arguments. Follow `Generic.select`,
`Sig.match` and `Lambda.run` in [slip_core.py](../slip/slip_core.py):

```text
for each method:
    put named values in this signature's order
    discard count, name and type mismatches
    keep the scores, method and ordered values together
rank only if more than one method matched
for each candidate in rank order:
    try its guards in sequence; on false try the next candidate
    run the winner once in a fresh body frame and return
if none wins, forward to the wrapper handler or report the mismatch
```

`method_rank` prefers typed signatures, then fixed arity, then specificity
in parameter order (more fixed parameters for untyped signatures), then
guards. The newest method wins a tie. A single unguarded ordinary method
can run immediately after matching. Guards share a separate frame for
that candidate. A guard error propagates; only a false result declines.
For a resolver, selection in the queued turn uses the published methods
and skips ordinary guards that already declined, as in section 5.

For a public `show` with signature `{name, tags...}`, the client can
normally supply extra strings as `tags`. If the host supplies `tags`,
only `name` is visible. `visible_parameters` in
[slip_public.py](../slip/slip_public.py) gives schema generation and
source conversion the same answer. `show 'Ada' 'extra'` must then match
another visible form or fail. No argument disappears before dispatch.

## Check the model against the code

| Question to predict before running | Executable example |
|---|---|
| Can a later binder affect an earlier block? | [test_callable_pipelines.py](../tests/test_callable_pipelines.py) · `test_later_binder_can_shadow_an_alias_in_an_earlier_block` |
| Can a saved row change twice? | [test_bind_once.py](../tests/test_bind_once.py) · `test_saved_python_row_preserves_captures_until_edit_and_stays_live` |
| Does a warm prototype still follow a new binding? | [test_metadata_cache.py](../tests/test_metadata_cache.py) · `test_warm_prototype_uses_current_lexical_binding` |
| What survives deletion of a shared link? | [test_resolvers.py](../tests/test_resolvers.py) · `test_deleting_links_preserves_private_cycles_until_unreferenced` |
| Which result survives a lost reply? | [test_resolvers.py](../tests/test_resolvers.py) · `test_lost_success_and_rejection_reuse_uuid` |
| How many times is a selected cell read? | [test_interpreter_audit.py](../tests/test_interpreter_audit.py) · `test_selected_cell_is_read_once_per_result` |
| Which order do named arguments use after a guard declines? | [test_named_calls.py](../tests/test_named_calls.py) · `test_named_guard_fallback_reorders_each_candidate_through_wrappers` |
