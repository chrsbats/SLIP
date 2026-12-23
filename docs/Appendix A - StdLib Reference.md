# Appendix A - StdLib Reference

Local execution is synchronous. Explicit background I/O uses Runner-owned jobs.
Local `task`/`sleep` suspension is deferred. Python resolvers run in memory.

This appendix is a practical reference for the current SLIP standard library surface.

It is not a tutorial. For a guided introduction, start with:

- [SLIP Scripting](<01 SLIP Scripting.md>)
- [SLIP Programs](<02 SLIP Programs.md>)
- [SLIP Advanced](<03 SLIP Advanced.md>)
- [SLIP Concurrency](<05 SLIP Concurrency.md>)

## Reading This Reference

- Call shapes are shown in normal SLIP syntax, not formal grammar.
- Many functions are generic and have multiple methods.
- Infix operators like `+` and `>` are aliases for piped core functions.
  They require a left input. Use `add` rather than `+` for prefix calls or
  function arguments. A group or bound pipe ends the argument list, not arity.
- Some names are implemented in `root.slip`, others are host primitives. Both are part of the user-facing stdlib.

### Categories

- [Statuses and operators](#outcome-statuses-and-operators)
- [Introspection and conversion](#core-introspection-and-conversion)
- [Output and effects](#output-and-effects)
- [Predicates and types](#predicates-and-type-helpers)
- [Strings and paths](#strings-and-paths)
- [Collections](#collections-and-sequence-helpers)
- [Control flow](#control-flow-helpers)
- [Functions and code](#functions-and-code)
- [Objects, scopes, and resolvers](#object-scope-and-resolver-helpers)
- [Schemas and validation](#schemas-and-validation)
- [Host command APIs](#host-command-apis)
- [Testing](#testing-helpers)
- [Resources and I/O](#resources-imports-and-external-io)
- [Tasks and time](#tasks-and-time)
- [Byte streams](#byte-stream-literals)
- [Common patterns](#frequently-used-patterns)

## Outcome Statuses And Operators

### Operators

- `+`, `-`, `*`, `/`, `**`
  - Arithmetic aliases for the core numeric operations.
  - Example: `10 + 5`

- `=`, `!=`, `>`, `>=`, `<`, `<=`
  - Comparison aliases.
  - Example: `hp > 0`

- `and`, `or`
  - Logical operators.
  - These short-circuit.
  - Example: `ready and has-target`

- `in`
  - Infix containment operator.
  - Delegates to the container's native `__contains__`, the same as Python `in`.
  - Example: `'id' in node`

- `not`
  - Boolean negation.
  - Example: `not done`

For prefix calls or function arguments use `add`, `sub`, `mul`, `div`,
`pow`, `eq`, `ne`, `gt`, `ge`, `lt`, `le` in the same order as the
arithmetic and comparison operators above. `div` uses true division.
`add list value` returns a new shallow list, extending it if the right
operand is a list and appending otherwise. `logical-and` and `logical-or`
are the short-circuit functions behind `and` and `or`. They return the
operand that determined the answer.

### Numeric helpers

| Call | Result |
|---|---|
| `to-int x`, `to-float x` | Numeric conversion; `none` on a type or value error |
| `abs x` | Magnitude |
| `floor x`, `ceil x`, `trunc x` | Integer toward negative infinity, positive infinity or zero |
| `round x`, `round x digits` | Nearest integer or rounded value at the requested decimal place; ties to even |
| `sqrt x` | Square root |
| `exp x`, `log x`, `log10 x` | Exponential base e, natural logarithm, base-10 logarithm |

### Outcome statuses

- `ok`
- `err`

These path literals appear in `Outcome.status`.

### Common failure codes

- `not-found`
- `invalid`

Failure codes are ordinary path literals. Applications can define codes that fit their own domain.

Example:

```slip
if [result.status = ok] [ result.value ]
```

## Core Introspection And Conversion

### `type-of value`

- Returns the SLIP type as a path literal.
- Results: `int`, `float`, `boolean`, `none`, `string`, `i-string`, `list`,
  `dict`, `scope`, `resolver`, `function`, `code`, `sig`, `path`.
  Bytes report `string`. `id` is a signature constraint on strings starting
  with `id:`, not a distinct result. Opaque host values such as Futures
  need not have a SLIP type; `type-of` raises for unknown types.
- Because the result is a path literal, type guards should compare with backticked literals such as `` `string` ``, not quoted strings.
- Single-quoted non-interpolated strings have type `` `string` ``; double-quoted interpolated strings have type `` `i-string` ``. Both decode escapes such as `\n` and `\\`.
- Both quote styles normalize physical line endings to LF. In multiline
  literals, common indentation and one opening and closing framing newline
  are removed before escape decoding. Escaped framing newlines survive.

Example:

```slip
#[
  type-of #[1, 2, 3],
  (type-of 'item-1') = `string`,
  (type-of "item-1") = `i-string`
]
```

### `to-str value`

- Converts a value to a string.
- Byte streams are decoded as UTF-8.

Example:

```slip
to-str u8#[65, 66, 67]
```

### `to format data`

- Serializes `data` to a text format.
- Current built-in formats: `` `json` ``, `` `yaml` ``, `` `toml` ``.
- `format` may be a path literal or a string.

Example:

```slip
to `json` #{ name: "Karl", hp: 120 }
```

### `from format text`

- Parses `text` into SLIP data.
- Current built-in formats: `` `json` ``, `` `yaml` ``, `` `toml` ``.
- `format` may be a path literal or a string.

Example:

```slip
from `json` '{"name": "Karl", "hp": 120}'
```

### `to-path value`

- Converts a non-interpolated string, interpolated string, or get-path literal to a path literal.
- URL-like and special path strings remain a single path segment; ordinary dotted or slash-separated strings become segmented paths.

Example:

```slip
#[
  to-path 'player.hp',
  to-path "Combat::hp",
  to-path `items[0]`
]
```

### `call func args`

- Supply a positional list, a dictionary of parameter names, or both.
- A callable value retains its target. A quoted get-path resolves in the call's current scope.

Example:

```slip
call add #[1, 2]
```

### `as-slip value`

- Validates the selected object's Scope metadata and resolves its named prototype.
- Returns the original value: dict/list and Etcher RD/RL retain their identities.
- Mappings with runtime Scope `meta` or version-1 `__slip__` Scope metadata already
  participate in typing, inheritance and dispatch, including nested values.
- Does not recursively copy, materialize or wrap the data graph.
- Runtime Scope metadata has fields such as `parent` or `type-id`;
  `meta.headers` alone does not qualify. Stored `__slip__` markers use
  `type: "scope"` and an optional prototype name. Lookup is lexical.
  Unknown names get a reusable prototype; a non-scope binding is an error.
  The host sets metadata before exposure. Afterwards change metadata
  through SLIP so cached lookups stay current.

Example:

```slip
obj: as-slip #{
  "__slip__": #{ type: "scope", prototype: "Character" },
  hp: 10
}
```

## Output And Effects

### `emit topics message...`

- Appends a side-effect event to the script log.
- `topics` may be a string or a list of topics.
- Topic lists are flat tags, not hierarchy. A common convention is `"self"` and `"others"` for audience targeting.
- A single structured message, such as a dict or list, is preserved as native data in the event `message`.
- Does not mutate program values.
- If called as `emit topics format data`, the payload is serialized first using `to`-style formatting rules for supported formats such as `` `json` ``, `` `yaml` ``, and `` `toml` ``.

Example:

```slip
emit "debug" "starting"
emit #["self", "others"] #{ msg_id: 'move.resolved', sentence: 'You move it.' }
emit "stdout" `json` #{ hp: 120, mana: 30 }
```

### `print msg`

- Convenience wrapper for `emit "stdout" msg`.

### `stderr msg`

- Convenience wrapper for `emit "stderr" msg`.

## Predicates And Type Helpers

### Predicates from `root.slip`

- `is-number x`
- `is-string x`
- `is-list x`
- `is-dict x`
- `is-scope x`
- `is-path x`
- `is-fn x`
- `is-code x`
- `is-boolean x`
- `is-none x`

These return booleans based on `type-of`.

Example:

```slip
#[ is-list #[], is-path `a.b`, is-code [1] ]
```

### Type unions used in stdlib signatures

- `ordered`
  - `{ code or list or dict or scope }`

- `mapping`
  - `{ dict or scope }`

- `number`
  - `{ int or float }`

Use these in annotations, for example `fn {x: number} [abs x]`.

## Strings And Paths

### Path forms

| Syntax | Operation |
|---|---|
| `x`, `x.y`, `x/y` | Lookup, then member access |
| `/x`, `./x`, `../x` | Start at root, current scope or parent |
| `data[key]`, `data(expr)`, `(expr).field` | Computed key or receiver |
| `xs[start:end]` | Slice; end excluded, either bound optional |
| `xs[.hp < n]`, `xs.hp[< n]` | Select records or plucked fields; bare names are lexical |
| `x: value`, `[a, b]: pair` | Assign; destructuring requires matching lengths |
| `xs.hp: + 1`, `xs.hp: values` | Update selected locations individually; a scalar broadcasts, a list supplies corresponding values |
| `~path` | Remove exactly the selected entries; list positions are removed in reverse order |
| `x::y` | Select first, deep-copy the result; no writes or deletes through this path |
| `x \|f`, `` `x.y` `` | Pipe to a callable, or quote a path as data |

Ordinary reads return eager selections. A filtered update reuses each
tested value. For a local deletion `~path#(...)`, options run once after
the deletion, not per match. Ordinary local reads and stores ignore options.

### `join xs sep`

- If `xs` is a list of strings, joins them with `sep`.

Example:

```slip
join #['a', 'b', 'c'] ', '
```

### `join first-path rest...`

- Path variant.
- Concatenates path values into one path.

Example:

```slip
join `a` `b.c`
```

### `split string sep`

- Splits a string into a list.

Example:

```slip
split 'a,b,c' ','
```

### `replace s old new`

- String replacement.

Example:

```slip
replace 'foo bar foo' 'foo' 'baz'
```

### `replace src old new`

- Ordered-sequence variant.
- Returns a modified copy with items equal to `old[0]` replaced by `new[0]`.

### `find haystack needle`
### `find haystack needle start`

- Returns the first matching index from the optional offset, or `none`.

### `indent string prefix`

- Prefixes each line with `prefix`.

### `dedent string`

- Removes common leading indentation.

## Collections And Sequence Helpers

### `len collection`

- Returns the length of a list, dict, scope, code block, string, or similar collection.

### `range end`
### `range start end`
### `range start end step`

- Returns a list of integers.
- Mirrors Python-style half-open ranges.

Example:

```slip
#[ range 3, range 1 4, range 1 5 2 ]
```

### `sort data`

- Returns a sorted list.

### `reverse sequence`

- Returns a reversed slice of a sequence, such as a list or string.

### `map func data-list`
### `map data-list func`

- Applies `func` to each item and returns a new list.
- Supports both function-first and data-first forms.

Example:

```slip
#[1, 2, 3] |map (fn {x} [ x + 1 ])
```

### `filter predicate data-list`
### `filter data-list predicate`

- Returns a new list of items for which `predicate` is truthy.

### `reduce reducer accumulator data-list`

- Folds a sequence into one value.

### `zip list-a list-b`

- Returns a list of pairs up to the shorter input length.

### `keys mapping`

- Returns the keys of a dict or scope as a list.

### `values mapping`

- Returns the values of a dict or scope as a list.

### `items mapping`

- Returns key/value pairs.

### `has container key`

- Returns `key in container`, using the container's native `__contains__`.
- Works for mappings, lists, strings, scopes, host containers, and Etcher `RD`/`RL` values.
- Mapping keys retain their types. A present value of `none` or `false` still counts as present.
- Scope lookup follows normal inherited bindings and key normalization. The reserved `meta` mapping is not a binding, so `has scope 'meta'` is false.
- Etcher `RD` membership checks do not fetch member values or take snapshots. Etcher `RL.__contains__` materializes its own snapshot by contract.
- Membership errors propagate. Values that do not support containment raise Python's `TypeError`.
- `in` is the infix spelling: `has container key` is equivalent to `key in container`.

```slip
data: #{name: none}
#[has data 'name', data |has 'missing', 'name' in data]
-- => #[true, false, true]
```

### `contains key container`

- Key-first form used by the `in` operator.
- Equivalent to `has container key`.
- Prefer `key in container` for direct checks and `has` when a function value is needed.

```slip
data: #{name: none}
contains 'name' data
-- => true
```

### `update target patch`

- Shallow-updates a dict or scope from another mapping.
- Mutates and returns `target`.

Example:

```slip
target: #{ hp: 100 }
update target #{ hp: 80, mana: 20 }
```

### `copy value`

- Shallow copy.

### `clone value`

- Deep copy.

Example:

```slip
orig: #{ nested: #[1, #{ z: 9 }] }
shallow: copy orig
deep: clone orig
```

## Control Flow Helpers

### `if [condition] [then]`
### `if [condition] [then] [else]`

- Evaluates the condition block.
- Runs the then block if truthy, else the else block.
- Returns `none` when falsey and no else block is provided.

### `when [condition] [then]`

- Shorthand for one-branch conditionals.
- Returns `none` when the condition is falsey.

### `while [condition] [body]`

- Repeats while the condition block is truthy.
- Returns the last body value, or `none` if it never runs.

### `foreach {vars} data [body]`

- Iterates lists, dicts, and scopes.
- `{x}` over dict/scope yields keys.
- `{k, v}` yields key/value pairs.

### `for {i} start end [body]`

- Counted loop.
- End-exclusive.
- Counts up or down automatically.
- Binds the loop variable in the current scope.
- Returns `none`.

Example:

```slip
for {i} 1 4 [ print i ]
```

### `loop [body]`

- Infinite loop helper.
- Equivalent to `while [true] [body]`.

### `cond clauses`

- Multi-branch conditional.
- `clauses` is a list of pairs: `#[ #[ [condition], result ], ... ]`
- Runs the first truthy condition.
- If `result` is a code block, it is run.
- If nothing matches, returns `none`.

## Functions And Code

### `fn {sig} [body]`

- Constructs a function.
- Functions are generic containers: multiple definitions with the same name add implementations.
- Captures known lexical callable bindings when the definition executes, in script order.
- Parameters, locals, and data/member operands remain live. Names not yet bound retain runtime lookup.
- Captures retain object identity: extending the same generic is visible; rebinding its name does not redirect an existing capture.
- Preparation does not invoke captured functions. Expression-head functions are called and missing arguments are errors. Function arguments stay values at every arity; use `(time)` to supply a zero-argument call's result.
- Ordinary operands evaluate once left to right. Bare functions before a
  pipe are inputs, not calls. A completed group never calls its result.
- Among matching methods, typed beats untyped, then fixed arity beats
  variadic. Typed specificity is compared in parameter order; nearer
  prototypes win. Untyped rest methods prefer more fixed parameters.
  Next prefer guards, then newest definitions. Guards run in separate
  frames and a false guard continues selection.

### `wrap target handler`
### `wrap target handler bound`

- Returns a function that calls `handler args names` with a fresh positional
  list and named dictionary. Values retain their identity. A dictionary
  passed positionally stays in the list.
- To forward, use `call target args names`. The target binds its parameters
  and checks its guards only when called. The handler may return directly.
- The optional list `bound` describes a prefix for signature reflection
  only. The handler is responsible for supplying those values.
- `wrap` and `partial` forward new arities added to the original generic.
  Rebuild `command` to project new signatures and their hydration steps.

### `partial function args...`

- Returns a function with `args` pre-supplied.
- Arguments passed to the returned function follow the pre-supplied arguments.
- Only methods compatible with the saved arguments contribute signatures.
  They expose the remaining parameters and rest name. The original function
  checks its guards with the complete arguments. Native functions without
  SLIP signatures and dynamic path targets keep positional forwarding.

### `compose functions...`

- Returns a function that applies `functions` from right to left.
- `compose f g h` produces a function equivalent to `f(g(h(value)))`.

### `call target`
### `call target args`
### `call target args names`

- Omitting arguments means a zero-argument call. A list supplies already
  evaluated positional values. For a SLIP function, a dictionary alone or
  after the list supplies values by name. Each candidate fills its parameters
  from the list first, then by key. Dictionary order has no effect.
- A rest name accepts a list unless positional values already fill the rest.
  Missing, duplicate and unknown arguments reject that candidate. Types,
  specificity and guards select among the remaining candidates as usual.
- Ordinary `f data` passes one value, even when `data` is a dictionary.
- String and quoted-path targets resolve at the call. Native set/delete paths
  retain their corresponding operations. Non-callable targets are errors.
- Always invokes, never constructs a path. Use `to-path` for construction.

### `where function condition`

- Appends a guard block to the method or to every method of a generic.
  Returns the function. In a signature use `{x: int |where x > 0}`; after a
  definition use `fn {x: int} [x] |where [x > 0]`.

### `core-function path`

- Returns the callable at a quoted path without invoking it.
- Useful when a function value is needed at an expression head, such as
  ``alias: core-function `module.function` ``. Ordinary function arguments already
  stay values; `return function` explicitly returns one.

### `return`
### `return value`

- Exits the current function early.
- Also works at top level.
- Accepts zero or one value. If the returned value is a call, comparison, or logical expression, wrap it in parentheses so it is passed as one value.

Examples:

```slip
sum: fn {} [ return (add 1 2) ]
storm?: fn {weather} [ return (weather = `storm`) ]
daytime?: fn {nighttime?} [ return (not nighttime?) ]

#[sum, storm? `storm`, daytime? false]
-- => #[3, true, true]
```

### `fail data`
### `fail code data`

- Signals a structured domain failure.
- With one argument, the code defaults to `error`.
- With two arguments, `code` is a path or string and `data` may be any value.
- A mapping without its own `message` uses the code as the error message.

Example:

```slip
fail `not-found` #{ item-id: "item-1" }
```

### `do code`

- Runs a code block and captures both effects and outcome.
- Returns an `Outcome` directly with `.status`, `.value`, `.error`, and `.effects`.

Behavior:

- normal completion sets `.status` to `ok` and `.value` to the block's ordinary value
- `fail` and runtime errors set `.status` to `err` and provide structured `.error` details
- `.effects` contains effects emitted while the block ran
- `return` passes through `do` and exits the surrounding function

### `run code`

- Executes code in a fresh scope that can see the root language environment.
- Caller values must be supplied with `inject` or `splice`.
- Local bindings stay there. This is not isolation from effects, host calls or shared mutable values.

### `run-with code target-scope`

- Executes code in the provided scope.
- Useful for configuration and controlled evaluation.

### `current-scope`

- Returns the current lexical scope.
- Inside `run-with`, this is the lexical scope rather than the write target.
  `meta.parent` links a call to the definition environment; `meta.caller`
  links it to the invoking scope. `.meta.binds` identifies the zero-based
  signature argument introducing local names.

### Binding and expansion

- `core-bind code scope` prepares Code for execution. An optional third
  signature declares local names. `core-execute code scope` runs it.
- `extract-simple-param signature` returns the sole parameter name;
  multiple parameters or a rest parameter are errors.
- `(inject value)` inserts a value into template Code. `(splice values)`
  inserts several terms or statements. Group calculations explicitly.
- Native aliases: `core-add`, `core-sub`, `core-mul`, `core-div`, `core-pow`,
  `core-eq`, `core-ne`, `core-neq`, `core-gt`, `core-ge`, `core-gte`,
  `core-lt`, `core-le`, `core-lte`, `core-abs`, `core-len`, `core-not`,
  `core-has`, `core-contains`. `str-join` aliases `join`; `str-replace`
  is string-only. `command-method` and `command-handler` are internal
  helpers for `command` in `root.slip`.

### `get-body function sig`

- Returns the code body for the implementation matching `sig`.
- Useful for advanced reflection and tooling.

### `get-sig function`

- Returns a detached copy of the function's `Sig`.
- The callable must have exactly one method.
- The returned Sig is dict-accessible. Its ordered `.parameters` are the canonical parameter representation, with `name` and, for typed parameters, `type`.
- Changing `parameter.type` changes that detached signature without changing the source function.
- `.positional`, `.keywords`, and `.param-order` are derived compatibility views.

### `sig value`

- Copies an existing `Sig`, detaching parameter records but retaining prototype identities.
- Also constructs a Sig from a mapping with `parameters`, `rest`, `return-annotation`, and `where` fields.
- A grouped call can provide a computed signature to `fn`.

Example:

```slip
description: get-sig source-method
description.parameters[0].type: `string`

adapter: fn (sig description) [
  -- The computed parameter names are bound in this call scope.
  current-scope
]
```

## Object, Scope, And Resolver Helpers

### `scope mapping`

- Adds Scope metadata to the supplied mutable mapping and returns that same object.
- Scope typing/dispatch uses metadata, including when the mapping is an Etcher RD.
- `create` makes a new native mapping with a prototype reference.

### `resolver mapping`

- Construction requires a native Python dict. Mutable state uses native
  dicts and lists, not arbitrary host mappings or persistent containers.
- Establishes a local authority root over native dictionary and list data.
  Use the first parameter `this: Owner` for transactions. Root writes at
  `this`, including writes through filters. `this` is reserved; a local
  alias inside a transaction does not grant write authority.
- Each instance processes one queued transaction at a time. An ordinary
  call waits; explicit `submit` requests a job. Trusted local functions
  dispatch on `this: Owner` without registration.
- `.` cannot return private dictionaries, lists, Code, signatures or paths.
  `::` selects first and
  deep-clones the result. Mutating that value is local. Writes through
  `::` fail. One external path, including selection and copying, sees
  one committed state. Separate reads can straddle publication.
  Compute a key that needs a queued call to the same owner before starting
  the path. Waiting for that owner inside the read would block publication
  and raises a circular-call error.
- `this` reads the request's shadow before committed data. Deleted keys
  stay hidden. Working references follow pending changes in helpers,
  but only `this` authorizes writes. Scalars retain their value at read
  time. A path starting at the service name reads committed data.
  Success publishes the changes together, including Code and methods.
- Native dictionaries, lists and editable syntax cross by value on construction, submission,
  assignment into private state and return. An outside object stays writable
  by its original caller. Repeated references within a value stay shared,
  as do links already private to the same owner. Resolver handles continue
  to address the same service.
- A failed transaction discards its owner's changes. Completed transactions
  on other owners stand. Delivery gets up to three attempts on connection
  or timeout errors with the same UUID. Body errors are final. Duplicate
  deliveries share a Future; separate calls get separate IDs. The owner
  releases its record after both delivery attempts and execution finish.
  Caller-held Futures remain usable. No durable history or remote RPC.
- Lookup at submission requires an existing name. The owner matches
  published overloads when the call reaches its turn. If an ordinary
  overload's guard already declined the call before it queued, the
  owner skips that overload without running its guard again.

### `inherit obj proto`

- Sets the parent prototype.
- The current contract allows inheritance to be set once.

### `create`
### `create prototype`
### `create prototype [config-block]`

- Canonical instance constructor.
- Returns a new scope, optionally inheriting from a prototype and applying a config block.

### `with obj [config]`
### `with obj mapping`

- Runs configuration in the context of `obj`, then returns `obj`.
- Useful for fluent object setup.

Example:

```slip
Player: scope #{}
p: create Player |with [ hp: 150 ]
p.hp
-- => 150
```

### `is-a obj proto`

- Checks whether `obj` is the same as or inherits from `proto`.

### `ref path`

- Creates a read-only reference to a path.

### `cell {inputs} [body]`

- Creates a derived value from refs or other inputs.
- Used for reactive/derived reads.

## Schemas And Validation

### `Schema`

- Base prototype for schemas.

### `schema config`

- Constructs a schema scope.

### `is-schema obj`

- True if `obj` is a schema.

### `default value`

- Marker for schema defaults.

### `optional type`

- Marker for optional schema fields.

### `validate data schema`

- Validates a mapping against a schema.
- Returns a new dictionary of declared fields only. Child fields override
  inherited fields. Nested schemas normalize recursively. Missing optional
  fields are omitted; missing defaulted fields receive the default.
  A default alone doesn't constrain the type of a supplied value.
- Signals an `invalid` failure with the errors as structured data when validation fails.

## Host Command APIs

### `public function`

- Marks a function or generic function as part of a host-visible public command API.
- Intended for command API modules that re-export only player-facing operations.
- Returns a marked callable value without mutating the imported function, so it works with the normal shadowing style.

Example:

```slip
movement: import `file://movement.slip`

take: public movement.take
put: public movement.put
```

### `command function`

- Adapts every method of a function to an entity-ID host command boundary.
- Prototype-typed parameters become `` `id` `` parameters in projected signatures.
- `` `id` `` matches strings beginning with `id:` and is more specific than `` `string` ``.
- Calls `host-object` with each complete ID unchanged before invoking the original generic function.
- The original generic performs typed dispatch and evaluates its `|where` guards after hydration.
- Is implemented in SLIP using `get-sig`, `sig`, closures, and `current-scope`.
- Prepares hydration closures in the original definition environment once; calls
  reuse bound code and invoke the original generic with hydrated argument values.
- Use `|public` separately to expose the adapter to a host.

```slip
take: command take-method |public
```

## Testing Helpers

### `example function { ... -> ... }`

- Attaches an example to a function implementation.
- Like other helpers, reads its function as an ordinary argument value. A function
  constructor/call result can also be piped to `example`.
- Records sample values/types for explicit `test`/`test-all` execution. The current
  Python interpreter retains the declared signature and method set; future typed
  optimization may use the samples as implicit signatures.

### `test function`

- Runs examples for one function.
- Returns the number of passing examples.
- Signals a structured `test-failed` failure when an example fails.

### `test-all`
### `test-all scope`

- Runs examples across the current scope or a provided scope.
- Returns a summary mapping when all examples pass.
- Signals `test-failed` with the summary as failure data when any function fails.

## Resources, Imports, And External I/O

### `import locator`

- Loads a module from a `file://`, `http://`, or code source.
- Returns a fresh shadow scope over the module exports.
- A runner caches completed modules by file, URL or Code identity;
  circular imports fail and failed loads can be retried.
- `ScriptRunner.handle_file` executes in the runner's working scope.
  File Code and bundled `root.slip` use a separate disk cache of unbound
  syntax. Each runner binds its own functions. `SLIP_CACHE_DIR` overrides
  the cache directory; an empty value disables disk caching.

### `host-object id`

- Loads a host-managed object by id.
- Entity IDs retain their canonical `id:` prefix and are looked up exactly as supplied.
- Returns the supplied native object and resolves its Scope metadata.
- Nested metadata-bearing mappings support dispatch without individual conversions.
- Saved references retain their original objects when parent entries are replaced.

### `host-data id`

- Loads host-managed data by id.
- Returns the raw dict/list/value storage shape untouched.
- Metadata-bearing mappings still behave as Scopes in SLIP; gateway choice does
  not change the same object's type or identity.

### `resource locator`

- Creates a reusable resource handle.
- Useful for fluent `get`/`put`/`post`/`del` workflows.

Example:

```slip
api: resource `http://example/items#(content-type: "application/json")`
get api
```

### `get target`
### `put target data`
### `post target data`
### `del target`

- Generic resource operations.
- Work with resource handles and compatible targets.

### Direct scheme paths

- `file://...`
  - Read files or directories.
  - Structured files such as `.json`, `.yaml`, `.yml`, and `.toml` are parsed automatically.
  - Writing serializes based on extension or explicit content type.
  - Reading a `.slip` file returns `code`, not the executed result.
  - A read may continue directly into bracket queries and field access, such as `file://players.json[0].name`.

- `http://...` and `https://...`
  - Direct GET by default.
  - A successful request returns the decoded body.
  - A non-2xx response signals a structured protocol failure.
  - A read may continue directly into bracket queries and field access.
  - Decoding uses the media type for JSON, YAML, TOML or XML (including
    XML-compatible HTML). Unknown types can be recognized by a JSON or
    XML prefix. JSON may fall back to YAML; failed decoding returns text.
    XML is an HTTP codec, not an additional `to`/`from` format.

- `http://...<- value`
  - Direct POST form.
- `http://...: value` sends PUT; `~http://...` sends DELETE. HTTPS
  supports the same operations. Use `#(...)` before the suffix for
  `params`, `headers`, `timeout`, `content-type`, `retries` (default 2)
  or `backoff` (default 0.2 seconds). Set `content-type` explicitly for
  structured request bodies. Transport retries can repeat a write.

### Full HTTP response mode

- The default is the decoded body on success or a structured protocol failure on non-2xx.
- Request full mode only when you need the HTTP response envelope:

```slip
http://api.example.com/data#(response-mode: `full`)
```

- Returns `#{ status: ..., value: ..., meta: #{ headers: ... } }`.
- Non-2xx responses are returned in the same full envelope for explicit handling.

## Tasks And Time

### Runner jobs

- By default one runner owns one I/O thread, event loop and HTTP client,
  with up to 32 active operations. Foreground HTTP waits on that same
  session. Files stay synchronous. Shutdown cancels pending I/O, waits
  for cleanup, closes owned resources and joins the worker.
- `background_io=False` uses synchronous HTTP and rejects I/O submissions.
  Injected synchronous clients stay caller-owned and preclude background
  HTTP. Resolver queues are independent of the I/O worker.
- A native async function must be submitted. The I/O worker cannot call
  back into the evaluator or blocking HTTP API. Python Futures support
  `cancel()`; Python `result()` may wait, unlike SLIP `job-result`.
- HTTP submission accepts a locator without a collection query. GET and
  DELETE take no payload. PUT and POST take one, e.g.
  `submit 'https://example.test/items<-' #[data]`. Request options
  and payload are evaluated once before delivery, including across retries.

- `submit operation` / `submit operation args`
  - `submit deposit #[Bank, 10]` queues a local transaction and returns
    a job. Supply the function as a value and its receiver first.
  - HTTP locators and native async host operations run on the Runner's I/O worker.
  - Both kinds of jobs return a native pollable Future. Arbitrary Code blocks are unsupported.
  - Quote I/O operation paths, such as ``submit `https://example.test/data` `` or
    ``submit `fetch` #['id:item-1']``. Args are supplied as a list.
- `job-done job`
  - Returns whether a submitted operation has finished, failed or been cancelled.
- `job-result job`
  - Returns the completed value or raises its error.
  - A pending job raises immediately; it does not wait or resume a script.

The Runner owns concurrency and cleanup. See
[SLIP Concurrency](<05 SLIP Concurrency.md#background-io-jobs>).

### `task [code]`

- Deferred. Raises an unsupported-operation error without running the body.
- Use host scheduling for gameplay clocks. Resolver queues advance automatically.

### `sleep seconds`

- Deferred. Raises an unsupported-operation error; the evaluator never suspends.

### `time`

- Returns the current time.

### `random`

- Returns a random float in the range `0 <= value < 1`.

### `random-int a b`

- Returns a random integer in the inclusive range `a` through `b`.

### `seed-random seed`

- Seeds the current runner's random number generator.
- The same seed reproduces the same sequence in the same runtime implementation.
- Each runner has isolated random state; imported modules share their runner's stream.
- Without an explicit seed, a runner starts nondeterministically.

```slip
seed-random 42
first: #[random, random-int 1 6]

seed-random 42
second: #[random, random-int 1 6]

first = second
-- => true
```

Do not depend on a particular numeric sequence across different SLIP runtime implementations unless a portable RNG algorithm is specified in the future.

## Byte-Stream Literals

SLIP supports typed binary constructors:

- `u8#[...]`, `u16#[...]`, `u32#[...]`, `u64#[...]`
- `i8#[...]`, `i16#[...]`, `i32#[...]`, `i64#[...]`
- `f32#[...]`, `f64#[...]`
- `b1#[...]`

Notes:

- integer and float streams use little-endian encoding for multi-byte values
- unsigned integers and `i8` wrap to width; wider signed overflows fail
- `b1#[...]` packs truth values high bit first, padding the low bits with zero
- these values can be written directly to files or converted with `to-str`

Example:

```slip
u8#[65, 66, 67]
```

## Frequently Used Patterns

### Read, transform, write

```slip
data: file://input.json
names: data.players.name
file://out.json: #{ names: names }
```

### Safe capture with `do`

```slip
probe: do [ risky-call ]
if [probe.status = err] [
  print probe.error.message
]
```

### Configure an object fluently

```slip
Player: scope #{}
p: create Player |with [ hp: 150 ]
p.hp
-- => 150
```

### Data-first collection piping

```slip
#[1, 2, 3] |map (fn {x} [ x + 1 ])
```
