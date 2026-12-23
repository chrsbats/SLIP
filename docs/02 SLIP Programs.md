# SLIP Programs

Suppose your script now handles combat, movement and a status display.
Changing how damage works shouldn't mean editing the display or hunting
through movement code. Start by giving each rule a home.

---

## How do I split code across files?

**The Problem:** "My script is 500 lines long and it's getting hard to find the logic I need."

**The Solution:** Split your code into modules and use `import`.

Save these definitions in `math.slip`:

```slip
add: fn {a, b} [a + b]
mul: fn {a, b} [a * b]
value: 7
```

In a second file in the same directory, write:

<!-- slip-test: setup=math-module -->
```slip
math: import `file://math.slip`
result: math.add 10 20
-- => 30
```

The first import runs the file. Later imports in the same runner reuse
its definitions. Each gets a **shadow scope**: a place to put your own
names that looks in the module for anything you haven't defined locally.
Shared nested objects are still shared, so replacing `math.value` is
different from editing a field inside a shared object.

That detail matters because it supports one of SLIP's core design ideas:

> **Shadow, don't patch.**
>
> If you want different behavior in a local context, rebind names in that local context. Do not rely on changing shared definitions at a distance.

For example, if you want a one-point bonus just in this file, define
a local `add` that calls the original:

<!-- slip-test: setup=math-module -->
```slip
math: import `file://math.slip`

-- Use it normally
result: math.add 10 20

-- Customize locally by shadowing (does not modify `math`)
add: fn {a, b} [ math.add a b + 1 ]

result2: add 10 20
-- => 31
```

### 1.1 Import forms

`import` accepts a **locator**, which tells SLIP where to find the module. You can provide this as:

- a **path literal** like `` `file://combat.slip` ``
- a **string** like `"file://combat.slip"` or `"https://..."`

```slip
combat: import `file://combat.slip`
spatial: import "file://spatial.slip"
```

Rule of thumb: use `file://...` to make imports relative to the current script or module directory.

If you already have a block of definitions, import the Code directly
to keep its names in a separate namespace:

```slip
pricing: import [rate: 3; price: fn {n} [n * rate]]
pricing.price 4
-- => 12
```

Tips:

- Bind imported modules to `kebab-case` names. They are namespaces, not types.
- Avoid cyclic imports. A common pattern is: `main.slip` imports `world.slip`, and `world.slip` imports subsystem modules.
- Keep module locators static unless you need to choose a module at runtime.

### 1.2 Customize locally

The point of shadowing is locality.

If you rebind a name in your current scope, that change applies in your current scope. It does not create hidden action at a distance.

This is true for ordinary local code too:

```slip
f: fn {x} [ 'global' ]

runner: fn {} [
  f: fn {x} [ 'local' ]
  f 10
]

#[ f 10, runner ]
-- => #['global', 'local']
```

The same idea makes imports composable:

<!-- slip-test: setup=math-module -->
```slip
math1: import `file://math.slip`
math2: import `file://math.slip`

math1.value: 100

#[ math1.value, math2.value ]
-- => #[100, 7]
```

Treat imported modules as providers of definitions. Adapt them by rebinding locally.

### When are function bindings chosen?

If you change a rule, what happens to functions that already use it?
`core-function` gets a function by its quoted name without calling it.
Here two reports capture different operations, but both read today's rate:

```slip
rate: 1
adjust: core-function `add`
first: fn {amount} [adjust amount rate]
adjust: core-function `sub`
second: fn {amount} [adjust amount rate]
rate: 2
#[first 10, second 10]
-- => #[12, 8]
```

Functions capture known function names and operators at definition time.
Replacing a name doesn't redirect existing captures. A name not yet defined
is looked up at execution, so a function can call itself or a later definition.

Parameters and data operands are read when the function runs. Member access reads
the current object, including a replacement object. Callable parameters use the
function supplied for that invocation:

```slip
apply: fn {operation, value} [operation value]
inc: fn {value} [value + 1]
dec: fn {value} [value - 1]

#[apply inc 10, apply dec 10]
-- => #[11, 9]
```

`apply inc 10` passes `inc` itself. `operation value` calls it.

### 1.3 A minimal project layout

A simple way to organize a small program:

- `main.slip` - entry point
- `world.slip` - wires modules together (your public program API)
- `combat.slip` - combat rules (functions)
- `spatial.slip` - movement rules (functions)

### 1.4 Example: Wiring modules through a `world` module

This example uses plain dict/list state and mutates it in place.

**File: `combat.slip`**

```slip
apply-damage: fn {state, target-id, amount} [
  state.hp[target-id]: state.hp[target-id] - amount
  state.hp[target-id]
]
```

**File: `world.slip`**

```slip
combat: import `file://combat.slip`

-- One place to re-export your program API
apply-damage: core-function `combat.apply-damage`
```

**File: `main.slip`**

<!-- slip-test: setup=three-file-module -->
```slip
world: import `file://world.slip`

state: #{
  hp: #{ "p1": 120 }
}

new-hp: world.apply-damage state "p1" 10

#[ new-hp, state.hp["p1"] ]
-- => #[110, 110]
```

That is enough to build multi-file programs today.

### Takeaway

Use modules to separate concerns, and customize imported behavior by shadowing locally rather than patching shared definitions.

---

## What if two modules need the same state?

Pass the same dictionary to both. Assignment keeps the object. Replacing
a field changes future reads of that field, but doesn't redirect an
earlier reference. Use `copy` for a separate outer container or `clone`
when an experiment must also have its own nested data.

```slip
state: #{hp: #{p1: 120}}
saved: state.hp
preview: clone state
shallow: copy state
shallow.hp.p1: 90
state.hp: #{p1: 50}
#[saved.p1, preview.hp.p1, state.hp.p1]
-- => #[90, 120, 50]
```

When only one branch needs a deep copy, use `::` in the path. It reads
the selected value first, then copies it. You can edit the copy but
can't use `::` in a write or deletion.

```slip
order: #{shipping: #{city: 'York'}, lines: #[1, 2]}
trial: order::shipping
trial.city: 'Leeds'
#[trial.city, order.shipping.city]
-- => #['Leeds', 'York']
```

If damage and healing both need the same limits, put the check in one
function. Use `do` when the caller can recover from a refusal. `do`
captures failures; it doesn't undo earlier writes.

```slip
damage: fn {state, id, amount} [
    if [amount <= 0] [fail `invalid` #{amount: amount}]
    next: state.hp[id] - amount
    if [next < 0] [next: 0]
    state.hp[id]: next
]
state: #{hp: #{p1: 20}}
bad: do [damage state 'p1' -5]
#[bad.error.code, state.hp.p1, damage state 'p1' 30]
-- => #[`invalid`, 20, 0]
```

---

## How do I share defaults and behavior?

**The Problem:** “I’m creating many player objects, and I'm copying the same default HP and helper functions into every single one.”

**The Solution:** Use **named scopes** and `inherit` to create prototypes.

### 2.1 Define a prototype

A **scope** holds named values and can supply defaults to other scopes.
`scope` adds metadata to the dictionary you give it. Use `create` for a
new object that looks up missing fields on its prototype.

```slip
Character: scope #{
  hp: 100
  stamina: 100
}
```

### 2.2 Create instances that inherit

Use `inherit` to link an existing scope to its parent once. Here a
player inherits from `Player`, which in turn inherits from `Character`.
`is-a` follows the chain.

```slip
Player: scope #{} |inherit Character

p: create Player
#[ p.hp, p.stamina, is-a p Character ]
```

The result is `#[100, 100, true]`. To see what a player has customized,
use `keys` for local fields. Membership and ordinary reads also see
inherited fields. Deleting a local override reveals the default again:

```slip
Character: scope #{hp: 100}
p: create Character
p.hp: 80
overrides: keys p
~p.hp
#[overrides, keys p, 'hp' in p, p.hp]
-- => #[#['hp'], #[], true, 100]
```

Setting `p.hp` shadows the inherited value. It doesn't change `Character.hp`.
Use `with` to configure an existing instance and get it back:

```slip
Character: scope #{hp: 100}
p: create Character
p |with [hp: 80]
#[p.hp, Character.hp, is-a p Character]
-- => #[80, 100, true]
```

### 2.3 Add behavior with free functions

As your program grows, you’ll want behavior that works differently for different prototypes. In SLIP, the usual pattern is:

- define **free functions**
- let dispatch select the right implementation based on the receiver’s prototype

This keeps data (prototypes/scopes) and behavior (functions) loosely coupled.

#### Example: behavior for `Player`

How do you keep `heal` from accepting just any object? Write
`p: Player` in the signature. Here the colon says what kind of
argument `p` accepts. It doesn't assign a value to `p`.

```slip
-- Prototype
Character: scope #{
  hp: 100
  stamina: 100
}

Player: scope #{} |inherit Character

-- Free function dispatching on the receiver type
heal: fn {p: Player, amount} [
  p.hp: p.hp + amount
  return p.hp
]

p: create Player
p |heal 10
-- => 110
```

Now suppose players heal twice as fast as other characters. Give `heal`
two implementations, called **methods**. Together they form a **generic
function**. Dispatch chooses the closest matching prototype. Adding a
method to the same function is visible even to callers that captured it.

```slip
Character: scope #{hp: 100}
Player: scope #{} |inherit Character

heal: fn {c: Character, amount} [
  c.hp: c.hp + amount
  return c.hp
]

heal: fn {p: Player, amount} [
  -- players heal 2x
  p.hp: p.hp + (amount * 2)
  return p.hp
]

c: create Character
p: create Player

#[ c |heal 10, p |heal 10 ]
-- => #[110, 120]
```

### 2.4 Configure an instance fluently

A common pattern is to create and configure in one expression:

```slip
p: create Player [ hp: 150 ]
p.hp
```

### 2.5 Customize with a wrapper scope

Once you are using scopes, a wrapper scope can customize one dependency while keeping the rest unchanged:

<!-- slip-test: setup=math-module -->
```slip
math: import `file://math.slip`

better-math: scope #{}
better-math.add: fn {a, b} [ math.add a b + 1 ]
better-math.mul: core-function `math.mul`

#[ better-math.add 2 3, better-math.mul 2 3 ]
-- => #[6, 6]
```

This is structured shadowing: reuse most of the imported module, but replace the names you need locally.

### Takeaway

Use prototypes when many values share the same defaults or behavior shape.

- `scope` defines the shared shape
- `inherit` links related prototypes
- free functions keep behavior separate from data while still dispatching cleanly

---

## How do I compute derived values?

**The Problem:** "I have a UI that needs to show if a player is 'wounded'. I'm currently calculating `hp < 50` every time I draw the screen. If I change the definition of wounded, I have to update the UI code."

**The Solution:** Use `ref` to point at state and `cell` to define pure, derived logic.

### 3.1 Step 1: follow a path with `ref`

```slip
state: #{hp: #{p1: 55}}
p1-hp: ref `state.hp["p1"]`
```

Reading `p1-hp` gives the current HP. There is no write-through.

`ref` can point at any readable path, including:

- ordinary local or nested paths like `` `d.user.hp` ``
- even code loaded from a `file://...` path

### 3.2 Step 2: derive a value with `cell`

```slip
p1-wounded?: cell {hp: p1-hp} [
  hp < 50
]
```

`cell` inputs may be:

- refs, like `p1-hp`
- path literals directly, like `` {hp: `state.hp["p1"]`} ``

### 3.3 Step 3: change the data, then read again

```slip
state: #{
  hp: #{
    "p1": 55
  }
}

apply-damage: fn {state, target-id, amount} [
  next: state.hp[target-id] - amount
  if [next < 0] [ next: 0 ]
  state.hp[target-id]: next
  return next
]

p1-hp: ref `state.hp["p1"]`
p1-wounded?: cell {hp: p1-hp} [ hp < 50 ]

p1-wounded?
-- => false

state |apply-damage "p1" 10

p1-wounded?
-- => true
```

### Takeaway

Use `ref` to read a path afresh and `cell` to recompute a result from its inputs.

That keeps observation separate from mutation.


---

## How do I replace `if` ladders with dispatch?

**The Problem:** "My `apply-damage` function is becoming a giant mess of `if` and `else` blocks to handle different damage types like fire, ice, and physical."

**The Solution:** Use multiple function definitions and let dispatch pick the right one.

### 4.1 Step 1: start with a plain fallback

```slip
apply-damage: fn {state, target-id, amount, kind} [
  state.hp[target-id]: state.hp[target-id] - amount
  return state.hp[target-id]
]
```

This is the general case. It matches any `kind`.

### 4.2 Step 2: add guarded variants with `|where`

A guard is a condition that must hold before the method can run.
Put `|where` inside the signature to test the damage kind:

```slip
apply-damage: fn {state, target-id, amount, kind |where kind = `physical`} [
    state.hp[target-id]: state.hp[target-id] - amount
    return state.hp[target-id]
]

apply-damage: fn {state, target-id, amount, kind |where kind = `fire`} [
    state.hp[target-id]: state.hp[target-id] - (amount * 2)
    return state.hp[target-id]
]
```

Try calling both on the same player. Starting at 120, physical damage
leaves 110 and fire damage leaves 90:

```slip
state: #{hp: #{p1: 120}}
#[
  state |apply-damage "p1" 10 `physical`,
  state |apply-damage "p1" 10 `fire`
]
```

When a guard passes, that guarded method can beat an unguarded fallback.

### 4.3 Step 3: keep overlapping rules separate

When several methods could apply, prefer distinct methods over nested conditionals.

```slip
apply-damage: fn {state, target-id, amount, kind |where kind = `fire`} [
    state.hp[target-id]: state.hp[target-id] - amount
    return state.hp[target-id]
]

apply-damage: fn {state, target-id, amount, kind |where (kind = `fire`) and (amount > 10)} [
    state.hp[target-id]: state.hp[target-id] - (amount * 3)
    return state.hp[target-id]
]
```

Start a fresh fight at 120. The first hit takes 10; the larger hit
matches both fire rules and the later one takes 60:

```slip
state: #{hp: #{p1: 120}}
#[
  state |apply-damage "p1" 10 `fire`,
  state |apply-damage "p1" 20 `fire`
]
```

If more than one guarded method passes within the same tier, the most recently defined one wins.
Keep guards free of side effects. A guard has its own local bindings,
but an effect or a change to a shared argument can outlive a failed test.

### 4.4 Typed methods beat untyped fallback methods

This is the most important dispatch rule for program design.

```slip
Character: scope #{}
Player: scope #{} |inherit Character

describe: fn {x: Player} [ "player" ]
describe: fn {x} [ "something else" ]

p: create Player

#[ describe p, describe 123 ]
-- => #["player", "something else"]
```

Even though the untyped method is broader, it is a fallback. It should not steal calls that match a typed method.

When more than one typed method matches, scope-specificity is compared left-to-right by declared parameter order. In other words, earlier typed parameters are the first tie-breakers, then later typed parameters.

### 4.5 Accept a variable number of arguments

Use a final name ending in `...` to collect remaining arguments in a
list. For example, a report can have any number of tags:

```slip
report: fn {title, tags...} [#{title: title, tags: tags}]
report 'Damage' 'combat' 'audit'
-- => #{title: 'Damage', tags: #['combat', 'audit']}
```

Among typed methods, a fixed-length one wins if it fits. The same
applies when comparing two untyped methods.

You can ask for a built-in type too. For example, `` x: `string` ``
asks for a non-interpolated string. Try the same message with and
without extra arguments:

```slip
format-msg: fn {x: `string`} [ "exact" ]
format-msg: fn {x: `string`, rest...} [ "variadic" ]

#[
  format-msg 'hello',
  format-msg 'hello' 1 2
]
-- => #["exact", "variadic"]
```

Primitive annotations participate in dispatch too. Remember that SLIP has two string types:

```slip
kind-of-arg: fn {x: `string`} [ "non-interpolated string" ]
kind-of-arg: fn {x: `i-string`} [ "i-string" ]

#[
    kind-of-arg 'item-1',
    kind-of-arg "item-1"
]
-- => #["non-interpolated string", "i-string"]
```

Use single quotes for canonical `id:` values that should match `` `string` ``. Use `` `i-string` `` when you intentionally want double-quoted interpolated strings.

If a call has too many arguments and no variadic method matches, dispatch fails with `No matching method`.

When dispatch cannot find a match, the error shows the runtime argument types, candidate signatures, and why each candidate did not match:

<!-- slip-test: runtime-error -->
```slip
choose: fn {x: `int`} [ "int" ]
choose: fn {x |where x = `fire`} [ "fire" ]

choose `ice`
```

```text
No matching method
args: (path)
candidates:
- {x: int}: argument count/type mismatch
- {x}: guard did not pass
```

### 4.6 What if more than one argument matters?

A courier can deliver a parcel by bicycle, but a pallet needs a truck.
Type both parameters to describe the combination. A guard narrows a
case further. If the guard fails, dispatch continues.

```slip
Bike: scope #{}
Parcel: scope #{}
route: fn {vehicle, load} ['use truck']
route: fn {vehicle: Bike, load: Parcel |where load.kg <= 5} ['cycle']
bike: create Bike
#[route bike (create Parcel [kg: 2]), route bike (create Parcel [kg: 9])]
-- => #['cycle', 'use truck']
```

The two-kilo parcel goes by bike. The nine-kilo parcel matches both
types too, but fails the weight check, so it goes by truck.

### 4.7 Design advice

Use dispatch when:

- the behavior differs by type
- the behavior differs by a small set of guarded conditions
- you want to replace brittle `if`/`else` ladders with separate named cases

### Takeaway

Use dispatch when the code wants to read like separate rules.

- typed methods handle the common shape
- guarded methods handle refinements
- fallbacks stay explicit

---

## How do I structure a tick loop?

**The Problem:** "I'm building a game loop. I need a clear order of operations so that I don't have 'glitches' where the UI shows old data while the combat logic is half-finished."

**The Solution:** Structure your program into a two-stage "Tick".

1. **Update Stage:** Apply rules to change state.
2. **Observe Stage:** Read `cells` and `refs` to update the UI or log events.

### 5.1 Logging conventions (topics and payload shape)

Pick a small set of topics and use them consistently:

- `"combat"` for combat events
- `"movement"` for spatial/movement events
- `"ui"` for user-facing narration
- `"debug"` for debug-only output

Topic lists are flat tags, not hierarchy. A common MUD-style convention is `"self"` and `"others"`; together they represent room-wide delivery.

Prefer structured payloads (dicts) for events you may want to test or replay:

```slip
emit "combat" #{ type: `damage`, target: "p1", amount: 10 }
emit #["self", "others"] #{
    msg_id: 'move.resolved',
    sentence: 'You move it.'
}
emit "ui" "You hit p1 for 10"
```

### 5.2 Record what changed

Record the new value where you calculate it, so the display doesn't have
to reconstruct what happened:

```slip
apply-damage: fn {state, target-id, amount} [
  next: state.hp[target-id] - amount
  if [next < 0] [ next: 0 ]
  state.hp[target-id]: next

  emit "combat" #{ type: `damage`, target: target-id, amount: amount, hp: next }

  return next
]
```

Because emitted events are data and are ordered, a host can persist them for audit. Complete events and deterministic handlers can also support replay.

### 5.3 Where emit fits: stage 1 vs stage 2

- Stage 1 (update): emits are typically “what happened” events (audit trail).
- Stage 2 (observe): emits are typically “what to show” events (UI/debug).

### 5.4 Step 1: update

```slip
state |apply-damage "p1" 10
```

### 5.5 Step 2: read derived values and emit UI output

```slip
if [p1-wounded?] [
  emit "ui" "Player p1 is wounded"
]
```

### 5.6 Example: one tick using the derived values above

Start the tick with 55 HP and the logging function from §5.2. Put the
update and display in one `do` to inspect their output together:

<!-- slip-test: setup=tick -->
```slip
state: #{hp: #{p1: 55}}
p1-wounded?: cell {hp: `state.hp.p1`} [hp < 50]
tick: do [
    state |apply-damage "p1" 10
    if [p1-wounded?] [emit "ui" "Player p1 is wounded"]
]
#[tick.effects[0].message.hp, tick.effects[1].message]
-- => #[45, 'Player p1 is wounded']
```

### 5.7 Testing and replay: assert on emitted events

Because emits are collected as data, tests can assert on them directly:

- assert the function returns the expected value
- assert a `"combat"` event was emitted with expected fields
- assert UI narration was emitted in order

### Takeaway

For game-like programs, a simple tick model works well:

1. apply state changes
2. observe derived values
3. emit audit or UI events

---

## How do I test my code?

**The Problem:** "I'm worried that my 'fix' for the math module broke something else. I need a way to verify my functions work as expected without running the whole game."

**The Solution:** Attach examples directly to your functions.

### 6.1 Add examples to functions

Attach examples with the ordinary call `example function { ... -> ... }`.

`->` separates the inputs from the expected result. An example records
a test; it doesn't change which method a call selects.

```slip
add: fn {x, y} [ x + y ]
example add { x: 2, y: 3 -> 5 }
test add
-- => 1
```

### 6.2 Run tests for one function: `test`

`test <function>` runs all attached examples:

- it returns the number of passing examples when all examples pass
- it signals a structured `test-failed` failure when any example fails

```slip
res: do [ test add ]

if [res.status = ok] [
  emit "test" "add passed {{res.value}} example(s)"
] [
  emit "test" "add failed"
  emit "debug" res.error.data
]
```

To locate a regression, inspect the first mismatch. Here a new fee
of 5 disagrees with the agreed fee of 4:

```slip
fee: fn {units} [units * 5]
example fee {units: 1 -> 4}
check: do [test fee]
mismatch: check.error.data[0]
#[check.error.code, mismatch.expected, mismatch.actual]
-- => #[`test-failed`, 4, 5]
```

### 6.3 Run tests for a whole module scope: `test-all`

`test-all <scope>` scans a scope for functions that have examples and runs tests for each one.

```slip
math-mod: scope #{}
math-mod.double: fn {x} [x * 2]
example math-mod.double {x: 3 -> 6}
summary: test-all math-mod
#[summary.scanned, summary.passed, summary.failed]
-- => #[1, 1, 0]
```

`test-all` scans local definitions, so run it inside the defining module
to test its exports. An import shadow doesn't contain the inherited
functions locally. If any function fails, `test-all` signals `test-failed`
with the summary in the failure data. Use `do` to inspect that failure.

### Takeaway

Attach examples close to the code they describe.

- use `test` for one function
- use `test-all` for a scope or module
- keep examples as both docs and verification

For validation, reusable rules, editable code and Python integration,
continue with [SLIP Advanced](<03 SLIP Advanced.md>).

---
