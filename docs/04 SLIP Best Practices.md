# SLIP Best Practices

When several people maintain the same rules, a useful test is whether
someone can change one rule without having to trace the whole program.

## Keep The Common Path Simple

Prefer ordinary Part 1 and Part 2 style code when it is enough.

- plain functions before metaprogramming
- plain data before clever object structure
- direct path updates before elaborate helper layers

If a feature is powerful but makes the code harder to read on first pass, use it only when it earns its keep.

Good:

```slip
apply-damage: fn {state, target-id, amount} [
  state.hp[target-id]: state.hp[target-id] - amount
  return state.hp[target-id]
]
```

Only reach for the advanced machinery once the simpler form starts to fight the problem.

## Prefer Local Rebinding

Shadow, don't patch.

- adapt imported behavior locally
- use wrapper scopes when needed
- avoid changing shared definitions at a distance

This keeps changes local and makes mods safer.

```slip
combat: import `file://combat.slip`

better-combat: scope #{}
run-with [
  apply-damage: fn {state, target-id, amount} [
    combat.apply-damage state target-id (amount + 1)
  ]
] better-combat
```

## Keep a rule in one place

If two importers check orders, share the schema. If two screens display
the same total, share the calculation. For a sequential program, one
function can check a balance and update it. If callers can overlap, see
[how to coordinate independent requests](<05 SLIP Concurrency.md#what-does-a-resolver-do-for-me>).

## Use Dispatch For Rules, Not Cleverness

Dispatch is great for rules that naturally break into separate cases.

Examples:

- different behavior by prototype
- different damage kinds
- guarded rule variants

Avoid turning dispatch into a puzzle. If a simple `if` is clearer, keep the simple `if`.

Good use:

```slip
apply-damage: fn {state, target-id, amount, kind |where kind = `fire`} [
    state.hp[target-id]: state.hp[target-id] - (amount * 2)
    return state.hp[target-id]
]
```

For host-backed verbs, keep the call shape natural. Actor-first signatures are fine, and typed parameters can appear after untyped parameters.

Use single-quoted non-interpolated strings for IDs and other values intended for
`` `string` `` or `` `id` `` dispatch. Double-quoted strings are `` `i-string` ``
values. Both quote styles decode escapes such as `\n` and `\\`.

Bad use is when the reader has to reverse-engineer which of ten overlapping methods will run before they can understand the rule.

## Use `ref` And `cell` For Observation

When you want to observe world state without owning it:

- use `ref` to point at it
- use `cell` to derive from it

The display can change without changing the damage calculation.

```slip
p1-hp: ref `state.hp["p1"]`
p1-wounded?: cell {hp: p1-hp} [ hp < 50 ]
```

## Keep Host Boundaries Explicit

Use the host boundary tools intentionally:

- `host-object` for live dispatchable objects
- `host-data` for raw persisted data
- `as-slip` to check a selected object's Scope metadata without copying it
- `|command` for an explicit public boundary that represents prototype-typed parameters as `` `id` `` values

Both gateways retain the original data. Metadata determines which mappings
behave as Scopes, even inside another container.

```slip
Persona: scope #{}
Item: scope #{}
take-method: fn {actor: Persona, object: Item, original-text} [
  object.owner: actor
  object
]

take: command take-method |public
```

The mechanics stay typed. The command adapter is the visible declaration that external entity IDs should be hydrated before invocation. Keep `id:` as part of the canonical entity ID everywhere; the adapter recognizes the refinement but passes the complete value unchanged to `host-object`.

## Prefer `host-object` For Live Entities

Prefer `host-object` for a customer or item whose prototype you want
resolved at lookup.

Use `host-data` when you are manipulating persistence-shaped data directly.

## Keep Infrastructure In Python

SLIP is a strong fit for:

- shipping rates and order validation
- eligibility rules and approval policies
- game rules and moddable content

Python is usually a better fit for:

- networking
- process lifecycle
- database adapters
- deployment/runtime infrastructure
- admin and ops tooling

That split keeps SLIP focused on mechanics and rules.

For a MUD, this usually means:

- Python owns networking, sessions, persistence, process lifecycle
- SLIP owns combat, skills, items, AI rules, quests, and moddable world behavior

## Use Metaprogramming Sparingly

SLIP makes metaprogramming available without a separate macro language.

That is a strength, but it does not mean every problem should be solved that way.

Prefer this order:

1. plain function
2. closure or `partial` to remember values
3. scope/prototype composition
4. `wrap` to add behavior around a call, or `call` to pass arguments from data
5. `run`, `inject` and `splice` when you need to work with code itself

For example, you can [log calls to a combat rule](03%20SLIP%20Advanced.md#record-calls-with-wrap)
without editing the rule's signature or generating code.

## Write Modding Code For First-Read Clarity

If a modder or designer sees the code for the first time, they should be able to understand the rule without tracing hidden machinery.

Good modding code should:

- read like a rule
- keep host plumbing out of sight
- avoid unnecessary metaprogramming
- use explicit names
- use examples and tests for behavior

Succinctness is power, but only when the result is still readable.

## Final Rule

If you are choosing between two working SLIP designs, prefer the one that a modder can understand on first reading.

Next: [SLIP Concurrency](<05 SLIP Concurrency.md>).
