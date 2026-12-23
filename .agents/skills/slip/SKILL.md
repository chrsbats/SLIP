---
name: slip
description: Write idiomatic SLIP with synchronous calls, native data, explicit I/O jobs and local resolvers.
---

# SKILL.md

This file teaches an LLM how to write good SLIP for this repository.

It is not a full language reference. It is a compact authoring guide.

Read these first if you need more detail:

- `docs/01 SLIP Scripting.md`
- `docs/02 SLIP Programs.md`
- `docs/03 SLIP Advanced.md`
- `docs/04 SLIP Best Practices.md`
- `docs/05 SLIP Concurrency.md`
- `docs/Appendix A - StdLib Reference.md`
- `docs/Appendix B - SLIP Style Guide.md`

## 1. What SLIP optimizes for

SLIP is designed for:

- direct, readable scripting
- left-to-right evaluation
- path-based access and updates
- local rebinding instead of mutation-at-a-distance
- simple function calls instead of many special forms
- host embedding and domain-specific scripting

When generating SLIP, optimize for:

- simple direct code
- locality
- explicit data flow
- small surface area

Do not generate clever code just because metaprogramming exists.

## 2. Core execution model

Important mental model:

- everything is an expression
- infix evaluation is left-to-right
- parentheses change order or group a call, comparison, or logical expression as one argument
- `[...]` is code data, not immediate execution
- `{...}` is a sig literal used for parameter declarations and other metadata-like binding patterns
- statements are separated by newlines or `;`
- commas separate list, dict, and signature items, not calls or statements
- ordinary calls take all operands through the end of the group or up to a pipe;
  the callee checks the supplied arguments after evaluation
- function arguments stay values at every arity: `f time` passes the function,
  while `f (time)` passes its result
- bare callable inputs before explicit `|` or bound infix aliases stay values: `time |format` passes the
  function, while `(time) |format` passes its result
- operators need a left input. Write `mul 2 3` or `2 * 3`, not `* 2 3`.
  Pass `mul`, not `*`, to `f: fn {op} [1 |op 2]`. A live value never regroups a call.

Examples:

```slip
10 + 5 * 2
-- => 30

10 + (5 * 2)
-- => 20
```

## 3. Prefer normal calls first

Default to ordinary function calls and pipes.

```slip
add 10 20
10 |add 20
players |map (fn {player} [player.name])
```

Use `call` when the target is selected at runtime or the arguments arrive
as data. An ordinary call passes a list or dictionary as one value. Only
`call` unpacks it, filling positional parameters first, then matching names.

```slip
hit: fn {damage, hp} [hp - damage]
call hit #[3, 10]
-- => 7
call hit #{hp: 10, damage: 3}
-- => 7
call hit #[3] #{hp: 10}
-- => 7
```

## 4. Paths are central

SLIP uses paths for:

- reading values
- writing values
- deleting values
- piping values into functions

Common forms:

- `x`
- `player.hp`
- `x:`
- `~x`
- `|map`

Use `to-path` when converting a string into path data. Do not rely on implicit string/path coercion.

When you need to update data, prefer path updates over rebuilding whole structures manually.

## 5. Assignment and update patterns

Assignment is an expression.

- `x: 10` writes and returns `10`
- update patterns like `x: + 1` are idiomatic
- vectorized updates are preferred when changing matching fields in collections

Examples:

```slip
counter: 0
counter: + 1

players.hp[< 50]: * 1.1
```

When writing collection code, prefer SLIP's query/update forms over hand-written loops if the query is simple.

## 6. Queries and collection style

For reading:

- use filters with `[...]`
- use pluck with `.field`
- compose them directly

Examples:

```slip
players[.hp > 100]
players[.class = 'Warrior'].name
players.hp[< 50]
```

For writing:

```slip
players[.hp < 50].hp: * 1.1
players.hp[< 50]: * 1.1
```

Use the clearest form for the task. Do not introduce extra temporaries unless readability improves.

## 7. Function style

Use `fn {args} [body]`.

Known lexical functions/operators are captured when the definition executes, in
script order. Later rebinding affects new definitions. Parameters, local bindings,
and data/member reads remain live; callable parameters select behavior per call.
`op: |target` captures the callable target and pipe mode. Use an explicit quoted
path with `call` when name lookup must remain late-bound. Capture does not invoke
zero-argument functions; they execute at call heads or in explicit groups,
and stay values in argument and bare pipeline-input positions. Use `return function` to return a callable
value and ``alias: core-function `function` `` to look one up without calling it.
Extending the same generic object remains visible through its captured references.

Preferred style:

- `kebab-case` for functions, variables and parameters, including service references like `customer-bank: Bank`
- `PascalCase` for prototypes, schemas, type aliases and named resolver services like `Bank` in `this: Bank`
- keep simple functions short
- use explicit `return` in longer multi-line bodies when it improves clarity

Examples:

```slip
add-ten: fn {n} [ n + 10 ]

apply-damage: fn {state, target-id, amount} [
    state.hp[target-id]: state.hp[target-id] - amount
    state.hp[target-id]
]
```

### Adapting an existing function

Use `partial` to save leading arguments. Use `wrap` to add behavior around
a call. Its handler receives a fresh positional list and named dictionary
before the target binds parameters. Forward both with `call target args names`
so each overload can match names in its own order if a guard fails.

```slip
trace: fn {target} [
    wrap target (fn {args, names} [
        emit 'audit' #[args, names]
        call target args names
    ])
]

hit: fn {damage, hp} [hp - damage]
trap: partial hit 3
logged-trap: trace trap
logged-trap 10
-- => 7
call logged-trap #{hp: 10}
-- => 7
```

The first call gives `trace`'s handler `#[10]` and `#{}`. The second gives
it `#[]` and `#{hp: 10}`. In both cases `trap` supplies the saved `3`.
Don't rebuild arguments from `current-scope` or edit a Sig to forward a
call. Reserve signature reflection for inspecting or changing an interface.

## 8. Dispatch rules to follow

Use `fn {x: int |where x > 0} [x]` for a typed, guarded method.
You can also attach the guard after the body: `fn {x: int} [x] |where [x > 0]`.

Current dispatch model:

- typed methods are considered before untyped methods
- untyped methods are fallback-only
- exact arity beats variadic
- scope specificity is compared in declared parameter order
- `` `id` `` is more specific than `` `string` `` for canonical `id:` values
- guards refine ties within a tier
- last-defined wins among matching peers

Describe dispatch only in terms of the current simple contract.

Good use cases for dispatch:

- behavior differs by prototype/type
- behavior differs by a small guarded condition set
- replacing brittle `if` ladders with separate methods

Example:

```slip
describe: fn {x: Character} [ "character" ]
describe: fn {x} [ "other" ]
```

## 9. Shadow, don't patch

This is a core design principle.

When adapting behavior:

- prefer local rebinding
- prefer wrapper scopes
- prefer composition over mutation of shared definitions

Especially with imports:

- treat imported modules as providers of definitions
- customize locally by shadowing names
- avoid action at a distance
- delete only the addressed entry with `~path`; empty ancestor Scopes remain

Example:

```slip
math: import `file://math.slip`
add: fn {a, b} [ math.add a b + 1 ]
```

Do not generate code that relies on mutating shared imported definitions as the default technique.

## 10. Program structure patterns

Use these as the default building blocks:

- plain dict/list state for local or temporary data
- `scope` for objects/prototypes
- `create` for instances
- `inherit` for prototype linkage
- `with` for fluent configuration
- `resolver` for local, owner-rooted transactional writes in Python
- `ref` and `cell` for derived/observed values

Use this rule of thumb:

- plain dict/list when the data is local and does not need ownership rules
- `scope`/prototype when many values share defaults or behavior shape
- use `this: Owner` first and root all writes to private data at `this`

Example:

```slip
Character: scope #{ hp: 100 }
Player: scope #{} |inherit Character

p: create Player |with [ hp: 150 ]
```

For sequential rules use ordinary functions. Use `schema` and `validate`
for record shape, defaults and optional fields. When callers can race,
put the check and update in one transaction:

```slip
Combat: resolver #{
    hp: #{ 'id:player-1': 120, 'id:goblin-1': 35 }
}

apply-damage: fn {this: Combat, target-id, amount} [
    next: this.hp[target-id] - amount
    if [next < 0] [ next: 0 ]
    this.hp[target-id]: next
    next
]
```

Keep the check and write in one `this: Owner`
method. Trusted local code can add methods by ordinary multidispatch.
The runtime queues transactions per owner. `.` follows references; requesting
private lists, dictionaries, Code, signatures or paths that way fails.
`::` is read-only and deep-clones
only the final result. A saved value is independent. `this` and references
obtained through it see the request's shadow. Only `this` authorizes writes.
Success publishes changes together; failure discards them. External reads
see committed data one path at a time. For several fields use one path or
a queued method. Construction,
arguments, writes of outside data into `this` and results isolate native
dicts, lists and editable syntax. Links within one owner and service handles stay shared. Independent
owners commit separately. The caller decides how to compensate.

Lookup at submission requires a published name. Queued calls select
overloads in their turn, including earlier committed extensions.
Request UUIDs deduplicate delivery, not repeated calls. The owner releases
the record once delivery and execution finish; retained jobs still work.

Typed table views, persistent resolver recovery and remote `slip://` queries
are future work. Ordinary list filters and plucks return eager lists today.

## 11. Outcomes and effects

Return ordinary values on success. Use `fail` for failures and `do` when the caller needs to inspect one.

- final expression for ordinary success
- `return value` for early success
- `fail value` uses code `error`; use `fail code value` for a specific code
- `do [ ... ]` to capture a failure and effects as an Outcome

Use `print` for standard output.
Use `emit` when you want structured side-effect topics.

Example:

```slip
probe: do [ risky-call ]
if [probe.status = err] [
    print probe.error.message
]
```

An Outcome exposes `.status`, `.value`, `.error`, and `.effects` directly. `return` passes through `do` and exits the enclosing function.

For public host commands, keep mechanics typed and adapt the boundary explicitly:

```slip
take-method: fn {actor: Persona, object: Item, original-text} [
    #[actor, object, original-text]
]

take: command take-method |public
```

The equivalent pipeline form is `take: take-method |command |public`; the bare
method is passed into `command` without being invoked.

`command` is implemented in SLIP. It projects prototype-typed parameters to the `` `id` `` refinement and hydrates them through `host-object`; `|public` only marks the resulting callable for exposure. The `id:` prefix is part of the canonical entity ID and is passed unchanged to exact host lookup. Overloaded methods remain overloaded after projection.

### Signature reflection

Use `get-sig` to obtain a detached signature and `sig` to validate or copy one. Ordered `.parameters` are the canonical representation; each parameter has `.name` and an optional SLIP-facing `.type`.

```slip
description: get-sig take-method
description.parameters[1].type: `id`

adapter: fn (sig description) [
    #[actor, object, original-text]
]
```

Python internals call the corresponding field `Parameter.annotation`. `.positional`, `.keywords`, and `.param-order` are derived views, not independent storage. Prefer `.parameters` in new SLIP metaprogramming.

## 12. Host integration

Use host integration when the script needs to cross into Python-managed state or behavior.

Patterns:

- mapping-style host objects for path reads/writes
- top-level exposed host methods in `kebab-case`
- gateway functions like `host-object 'id:player-1'` and `host-data 'id:player-1'`

Native dict/list and Etcher RD/RL values retain their objects and references.
Replacing a parent member does not retarget an already saved child reference.
Scopes are mappings with metadata, recognized for typing/dispatch whether native
or persistent, including nested values. No per-child hydration is required.

For embedded applications, prefer a long-lived `ScriptRunner` that preloads SLIP functions once and then calls into that environment repeatedly.

Default embedded pattern:

1. create one long-lived `ScriptRunner`
2. preload mechanics/modules into its scope once
3. expose host methods and gateway functions
4. call preloaded SLIP functions repeatedly from Python

Conceptually:

<!-- slip-test: fragment -->
```python
with ScriptRunner(host_data=load_from_db) as runner:

    runner.handle_script("""
    attack: fn {attacker, target} [
        target.hp: target.hp - 10
    ]
    """)

    runner.handle_script(
        "attack (host-object 'id:player-1') (host-object 'id:goblin-1')"
    )
```

Prefer a narrow gateway over exposing a large host graph directly.

## 13. `as-slip` for checking Scope metadata

`as-slip` validates Scope metadata and resolves the selected object's named
prototype. It retains the original dict/list/RD/RL; it does not copy or walk the
data graph. Nested mappings with Scope metadata are recognized when used.

Current contract:

- recognizes runtime Scope `meta` fields or stored `__slip__` metadata
- version 1 supports `scope`
- optional `prototype` is resolved by name
- unknown prototype names create and reuse a generated prototype in the current runner

Example shape:

```json
{
  "__slip__": {
    "type": "scope",
    "prototype": "Character"
  },
  "hp": 77
}
```

Example usage:

```slip
obj: as-slip (host-data 'id:player-1')
describe obj
```

Scope typing and dispatch follow metadata, not Python class identity or gateway
choice. `as-slip` is an explicit validation point, not a required conversion step.

When the data comes from the host persistence boundary, prefer:

- `host-object` for live, dispatchable objects
- `host-data` for raw storage-shaped data

## 14. Background work

Local evaluation is synchronous and runs to completion. The host owns gameplay
timers. Use `submit` for external I/O and poll its
native Future; collect a completed result before applying local changes.

<!-- slip-test: fragment -->
```slip
job: submit `https://example.test/data`
if [job-done job] [data: job-result job]
```

Each Runner owns one I/O worker by default; `ScriptRunner(background_io=False)` opts
out and rejects I/O submission while retaining foreground HTTP. Use `with` in Python, or
call `runner.close()` at host shutdown. Native async functions must be submitted
explicitly. Local SLIP `task`/`sleep` suspension remains deferred.

Ordinary resolver calls wait. For a job use
`submit apply-damage #[Combat, 'id:player-1', 10]`.
The owner processes its queue automatically, independently of background I/O.
Retries reuse the request UUID; writing the call twice creates two requests.

### Randomness

Random state belongs to the current runner. Use `seed-random` when a script, simulation, or test needs a repeatable sequence.

```slip
seed-random 42
roll: random-int 1 6
chance: random
```

- `random` returns a float from 0 inclusive to 1 exclusive
- `random-int a b` includes both bounds
- imported modules share the runner's stream
- separate runners do not interfere
- do not assume the same seed produces identical numbers across different runtime implementations

## 15. Metaprogramming rules

Use metaprogramming only when normal functions, closures, scopes, or imports are not enough.

Use:

- `run` to execute code in a fresh root sandbox; use `inject` or `splice` for caller values
- `run-with` to execute code against a target scope
- `inject` to insert one value into code
- `splice` to insert many values or statements
- `call` for runtime-selected targets or arguments supplied as data

`call` always invokes; omitted args mean zero args. Construct paths with `to-path`.
`(inject function)` inserts a callable value; group a call explicitly when its
result is wanted, such as `(inject (add 1 2))`.

Prefer the smallest powerful tool:

- closure before metaprogramming
- ordinary calls when the target and arguments are written directly
- ordinary module composition before runtime code assembly

## 16. Style defaults

Follow the style guide.

Important defaults:

- 4-space indentation
- no space before `:` in assignments
- whitespace before `|`, none after it
- Egyptian-style multi-line blocks
- comments use `--`
- use `-- => value` only for executable documented results
- use sig literals for declarative binding arguments like `fn {args}`, `foreach {x}`, `for {i}`

## 17. Common mistakes LLMs make

Avoid these:

- assuming operator precedence exists
- using `run-with` to pass named arguments (`run-with` executes Code in a scope)
- explaining dispatch in a way that is more complicated than the current contract
- mutating imported modules instead of shadowing locally
- using complex metaprogramming when closures or functions are enough
- forgetting that `[...]` is code, not an eager list literal
- forgetting that `#{...}` and `#[...]` are data constructors while `dict [...]` and `list [...]` are function forms
- expecting unmarked dicts to have Scope typing, or requiring `as-slip` for
  metadata-bearing Scopes that are already directly usable
- calling async host operations directly instead of explicitly submitting I/O

## 18. Good defaults checklist

When asked to write SLIP, prefer this order of thought:

1. Can this be a plain function?
2. Can this be a local scope/prototype design?
3. Can this be expressed as a path/query/update directly?
4. Can I solve this with local rebinding instead of patching shared state?
5. Do I really need dynamic code or runtime-selected paths?
6. Does host/db data carry Scope metadata, and which environment resolves its prototype?

If you follow those defaults, the generated SLIP will usually match the language well.
