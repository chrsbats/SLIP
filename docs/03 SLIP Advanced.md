# SLIP Advanced

## How do I check an incoming order?

**The Problem:** "Orders come in from a file, a web form and a partner's API. Do I have to check the same fields in three different places?"

**The Solution:** Describe a valid order once with a **schema**. Use `validate` to check each order and get back just the fields you asked for.

```slip
Order: schema #{sku: `string`, quantity: `int`}
received: #{sku: 'A7', quantity: 3, source: 'web'}
validate received Order
-- => #{sku: 'A7', quantity: 3}
```

### Find a bad field

Validation checks types. It doesn't turn the text `'3'` into the number
`3`. Capture the failure to show a customer which fields need attention:

```slip
Order: schema #{sku: `string`, quantity: `int`}
check: do [validate #{sku: 'A7', quantity: '3'} Order]
#[check.error.code, check.error.data.field]
-- => #[`invalid`, #['quantity']]
```

Once the record has the right shape, a separate rule can check whether
the quantity is positive or the warehouse has enough stock.

For an importer that accepts either one record or a batch, use a
predicate before choosing the validation rule:

```slip
batch: fn {input} [
    if [is-list input] [return input]
    if [is-dict input] [return #[input]]
    fail `bad-order` (type-of input)
]
batch #{sku: 'A7'}
-- => #[#{sku: 'A7'}]
```

`type-of` gives the type as a path literal. If all you need is a yes or
no, use a predicate like `is-list`. For example, `is-number` accepts
both integers and floats.

### Handle missing information

Some orders have a note. Others don't. An `optional` field is checked
when present and omitted when absent. Use `default` when downstream code
needs a value even if the sender didn't supply one.

```slip
Order: schema #{sku: `string`, note: optional `string`, rush: default false}
order: validate #{sku: 'A7'} Order
#[order.rush, 'note' in order]
-- => #[false, false]
```

`none` is a supplied value, not an absent field. A default fills an
omission; it doesn't impose the default's type on supplied values.

### Reuse a schema

When a shipping address has rules of its own, give it a schema too.
Use that schema as the type of the `destination` field:

```slip
Address: schema #{city: `string`, country: default 'GB'}
Order: schema #{sku: `string`, destination: Address}
order: validate #{sku: 'A7', destination: #{city: 'York'}} Order
order.destination.country
-- => 'GB'
```

What if express orders are marked as rush orders by default? A schema
is a scope derived from `Schema`, so you can inherit the ordinary
fields and override just the default:

```slip
Address: schema #{city: `string`, country: default 'GB'}
Order: schema #{sku: `string`, destination: Address, rush: default false}
Express: create Order [rush: default true]
validate #{sku: 'A7', destination: #{city: 'York'}} Express
-- => #{sku: 'A7', rush: true, destination: #{city: 'York', country: 'GB'}}
```

### Accept more than one type

If two suppliers use different product codes, name the allowed alternatives
once. This **signature** is a type constraint, not a list of parameters:

```slip
ProductCode: {int or string}
label: fn {sku: ProductCode} [to-str sku]
#[label 42, label 'A7', type-of ProductCode]
-- => #['42', 'A7', `sig`]
```

Use `or` to accept either type and `and` to require both. For example,
`id` refines a string by requiring the prefix `id:`. Add `string` if
the identifier must also be non-interpolated:

```slip
lookup: fn {key: string and id} ['identifier']
lookup: fn {key} ['other']
#[lookup 'id:42', lookup '42']
-- => #['identifier', 'other']
```

Group mixed conditions explicitly, such as `key: int or (string and id)`.

Some combinations already have names. Use `number` for a measurement
that might be an integer or a float. Use `mapping` to read a field
from either a plain dict or a scope:

```slip
shipping-label: fn {order: mapping} [order.sku]
#[shipping-label #{sku: 'A7'}, shipping-label (scope #{sku: 'B2'})]
-- => #['A7', 'B2']
```

If all you need is a count, `ordered` lets one rule handle lists,
dicts, scopes and even the expressions in a block:

```slip
size: fn {data: ordered} [len data]
#[size #['A', 'B'], size #{sku: 'A7'}, size [pack; ship]]
-- => #[2, 1, 2]
```

### Takeaway

- Use a schema to check the shape of the data.
- Use `optional` when you can do without a field and `default` when you need a value.
- Keep questions like “Do we have enough stock?” in your ordinary functions.

---

## How do I transform a batch?

The warehouse exports comma-separated rows. Split a row, then give its
two parts names with a **destructuring assignment**. The number of values
must match the number of destinations.

```slip
[sku, count]: split 'A7,12' ','
#[sku, to-int count]
-- => #['A7', 12]
```

### Work with text

For a shipping label, replace obsolete names and join fields with the
printer's separator. `find` returns the first matching index or `none`.

```slip
city: replace 'York HQ' 'HQ' 'Depot'
label: join #['A7', city] ' / '
#[label, find label 'Depot']
-- => #['A7 / York Depot', 10]
```

Use `dedent` to remove common indentation from imported text and
`indent` to add a prefix when including it in a report.

```slip
note: '  Fragile\n  Keep dry'
indent (dedent note) '> '
-- => '> Fragile\n> Keep dry'
```

### Pair names with counts

`zip` stops at the shorter input. `foreach` can unpack each pair directly.
Use `keys`, `values` or `items` to get a dictionary's names, values or pairs.

```slip
stock: #{}
foreach {sku, count} (zip #['A7', 'B2'] #[12, 5]) [
    stock[sku]: count
]
update stock #{B2: 6}
#[keys stock, values stock, has stock 'B2']
-- => #[#['A7', 'B2'], #[12, 6], true]
```

`update` writes the supplied fields into the existing dictionary.
For a list, `add` returns a new list: it appends one value or joins
two lists. Use `sort` and `reverse` to change presentation order.

```slip
counts: #[5, 12]
ranked: add counts 8 |sort |reverse
#[counts, ranked]
-- => #[#[5, 12], #[12, 8, 5]]
```

What if depot B is closed? Use `replace` to try a different route
without changing the original. For a list, put the old and new stops
in one-item lists:

```slip
route: #['A', 'B', 'B']
changed: replace route #['B'] #['C']
#[route, changed]
-- => #[#['A', 'B', 'B'], #['A', 'C', 'C']]
```

### Apply the same rule to each value

Use a path like `orders[.quantity > 0].quantity` for a simple selection.
When you already have a named rule, pass it to `filter` to select values,
or `map` to transform each one. `reduce` combines them into one answer
starting with the supplied initial value.

```slip
available?: fn {n} [n > 0]
pairs: fn {n} [floor (n / 2)]
counts: #[0, 5, 12]
packs: counts |filter available? |map pairs
#[packs, reduce add 0 packs]
-- => #[#[2, 6], 8]
```

`floor` counts complete packs. Use `ceil` instead for boxes needed to
ship **all** items. `trunc` drops the fraction toward zero. For a
measurement report, `abs` gives the size of a difference and `round`
controls the number of decimal places.

For example, how many boxes do you need for five items if each
box holds two? How many places will be empty?

```slip
boxes: ceil (5 / 2)
#[boxes, (boxes * 2) - 5]
-- => #[3, 1]
```

For a delivery estimate, use `**` to square the distances east and
north, then `sqrt` for the straight-line distance:

```slip
distance: fn {east, north} [sqrt ((east ** 2) + (north ** 2))]
distance 3 4
-- => 5.0
```

`pow east 2` is the prefix form of `east ** 2`. For growth models,
`exp` raises e to a power and `log` reverses it. `log10` measures
orders of magnitude: `log10 1000` gives `3.0`.

### Choose a rate

Use `cond` for a short, ordered decision inside one rule. Each pair
contains a test block and its result. Put a calculation in a block so
it only runs when selected. The first true test wins.

```slip
boxes: 8
cond #[
    #[[boxes = 0], 0]
    #[[boxes < 5], [boxes * 3]]
    #[[true], [boxes * 2]]
]
-- => 16
```

### Repeat a simulation

For a reproducible sample, seed the runner's random stream. `random-int`
includes both ends; `random` returns a fraction from zero up to, but not
including, one. `range` supplies indexes with an excluded end.

```slip
seed-random 42
sample: #[random-int 1 6, random]
seed-random 42
sample = #[random-int 1 6, random]
-- => true
range 0 6 2
-- => #[0, 2, 4]
```

## How do I exchange data with another system?

Use `from` when the data is already text, and `to` when a client needs
text back. Both take a format name (`json`, `yaml` or `toml`).

```slip
order: from `json` '{"sku":"A7","quantity":3}'
encoded: to `toml` order
(from `toml` encoded).quantity
-- => 3
```

Decoding is best effort: JSON can fall back to YAML and undecodable
input can come back as text. Check the shape with `is-dict` before
calling `validate`. For structured logs, `emit 'orders' order` preserves
the record. Supply a format to serialize it:

```slip
emit 'orders' `json` #{sku: 'A7', quantity: 3}
```

### Pack binary data

A device might expect a two-byte little-endian length followed by text.
A byte-stream literal packs values into bytes, not a list of numbers.
For example, 258 is `2 + (1 * 256)`:

```slip
header: u16#[258]
#[header[0], header[1], to-str u8#[65, 66, 67]]
-- => #[2, 1, 'ABC']
```

Pick the format the device expects. For example, use `i16` for a
temperature that can go below zero, `f32` for fractional readings,
or `b1` to fit eight switches into a byte. The first switch is the high bit:

```slip
switches: b1#[true, false, true]
switches[0]
-- => 160
```

`type-of` reports bytes as `string`. Use `to-str` to read UTF-8 text.
Writing bytes to a file saves them as they are.

### Reuse a destination

When the path comes from configuration, create a `resource` handle
instead of repeating a literal. This example creates and removes a
scratch file in the script directory:

```slip
out: resource 'file://order-preview.json'
put out #{sku: 'A7'}
preview: get out
del out
preview.sku
-- => 'A7'
```

### How do I read a whole directory?

Suppose a device leaves a file for each reading. Reading the directory
gives you a dict of file names and their bytes. Here's a small example
you can try in an empty directory:

```slip
file://readings/a.bin: u8#[65, 66]
files: file://readings
to-str files['a.bin']
-- => 'AB'
```

For a single text file, use `#(encoding: 'utf-8')` if you want the
original text instead of the value SLIP would normally decode.

### Send an HTTP request

`get`, `put` and `del` also work with HTTP. Use `post` when the server
creates a new order. `#(...)` supplies request settings, such as headers,
query `params`, timeout or response mode. Here `retries: 0` avoids
resending an order after an uncertain delivery.

```slip
api: resource `https://example.test/orders#(content-type: 'application/json'; retries: 0)`
post api #{sku: 'A7', quantity: 3}
```

The content type tells SLIP to send JSON. Separate options with
semicolons. If the server replies with `{"order": 42}`, the result is
a dict and you can read its `order` field.

What if the supplier uses XML? For a response like
`<stock><sku>A7</sku></stock>`, SLIP keeps the outer `stock` field:

```slip
reply: https://example.test/stock
reply.stock.sku
```

That gives `'A7'`. To replace a listing use `put`; to remove it use
`del`. Check the supplier's API before retrying a write. Losing the
reply doesn't mean the supplier didn't receive the order.

## How do I pass behavior to a function?

To test a shipping deadline, you might pass a clock into a rule. In
production it should read the current time. In a test it should always
give the same answer. Pass the function when the rule should decide
when to read the clock; pass a timestamp to freeze the reading now.

Here the test clock says it's 42 seconds past midnight:

```slip
late?: fn {clock, deadline} [(clock) > deadline]
test-clock: fn {} [42]
#[late? test-clock 30, late? test-clock 60]
-- => #[true, false]
```

Notice the difference between passing `test-clock` and calling `(clock)`.
The same thing works with the real clock:

```slip
keep: fn {value} [return value]
clock: keep time
is-fn clock
-- => true
```

`time` alone calls the clock; `keep time` passes the function, while `keep (time)`
passes its result. Likewise, `add 1 (sub 1 2)` evaluates the subtraction first.
`add 1 sub 1 2` passes the function `sub` as an argument to `add` and fails.
Use `return function` when returning a callable value from a function body.

`time` returns the current Unix time in seconds. `time |keep` passes
the clock function, while `(time) |keep` passes its result. To give a
pipe a shorter name, assign it to a word. The same input rule applies:

```slip
clock: fn {} [42]
keep: fn {value} [return value]
via: |keep
is-fn (clock |keep)
-- => true
is-fn (clock via)
-- => true
(clock) via
-- => 42
```

`*` is an alias for `|mul`. Both need a left input. Write `mul 2 3` for a
prefix call, not `* 2 3`. Pass the function `mul`, not `*` or `(|mul)`, as
an argument. Use `|op` to pipe into a function parameter:

```slip
f: fn {op} [1 |op 2]
f mul
-- => 2
```

SLIP recognizes aliases when binding. A parameter or field cannot change
where the call ends at runtime. An update such as `i: + 1` uses the existing
`i` as its input. In `players.hp[< 50]`, each candidate supplies the input.

An alias retains its original target even if that name changes:

```slip
target: core-function `core-add`
op: |target
target: core-function `core-sub`
10 op 3
-- => 13
```

A completed group supplies its result once, even when the result is a function.
Use `call` to invoke that result explicitly:

```slip
make: fn {} [fn {} [7]]
#[is-fn (make), is-fn ((make)), call (make)]
-- => #[true, true, 7]
```

### Remember a setting with a closure

If every estimate for a region carries the same surcharge, make a
function that remembers that amount. This is a **closure**:

```slip
make-adder: fn {n} [
  fn {x} [ x + n ]
]

add-10: make-adder 10
add-10 7
-- => 17
```

The returned function remembers `n` after `make-adder` has finished.

## How do I adapt an existing function?

The closure above remembers a number and adds it later. If you already have
the function, `partial` can remember the first argument for you:

```slip
add-ten: partial add 10
add-ten 7
-- => 17
```

### Give a common call a name

Suppose a trap deals 3 damage every time it fires. You know the damage
when you set the trap. You only know the player's health when they step on it.

```slip
hit: fn {damage, hp} [hp - damage]
trap: partial hit 3

trap 10
-- => 7
trap 20
-- => 17
```

`trap 10` calls `hit 3 10`. The saved `3` is still there for the next call.

For a chain of single-input rules, `compose` saves the whole chain.
The rightmost rule runs first:

```slip
double: fn {x} [x * 2]
estimate: compose ceil double
estimate 1.2
-- => 3
```

### Use `call` when the arguments arrive as data

What if a combat log already contains the arguments? You can replay the hit
without picking the values out of the log yourself.

```slip
hit: fn {damage, hp} [hp - damage]
record: #{hp: 10, damage: 3}

call hit record
-- => 7
call hit #[3, 10]
-- => 7
call hit #[3] #{hp: 10}
-- => 7
```

`hit record` would pass one dictionary. `call hit record` supplies two
arguments by name, so the order of the keys doesn't matter. With both a
list and a dictionary, the list fills the first parameters and the names
fill the rest.

What if the log has a list of tags? Pass the whole list under the rest
parameter's name. Don't supply the same tags positionally as well.

```slip
record-hit: fn {damage, tags...} [#[damage, tags]]
call record-hit #[3] #{tags: #['trap', 'fire']}
-- => #[3, #['trap', 'fire']]
```

That works with the trap too. You've already supplied `damage`, so the
only name you need is `hp`:

```slip
hit: fn {damage, hp} [hp - damage]
trap: partial hit 3

call trap #{hp: 10}
-- => 7
```

### Record calls with `wrap`

Now suppose you want to *write* that log. You could put `emit` inside
`hit`, but then every hit would produce a log entry. Instead, make a
version that records its calls and use it only where you need it.

```slip
trace: fn {target} [
  wrap target (fn {args, names} [
    emit 'audit' #[args, names]
    call target args names
  ])
]

hit: fn {damage, hp} [hp - damage]
logged-hit: trace hit

logged-hit 3 10
-- => 7
call logged-hit #[3] #{hp: 10}
-- => 7
```

Both hits leave 7 health. Can you predict how the log entries differ?

| Call | `args` | `names` |
| --- | --- | --- |
| `logged-hit 3 10` | `#[3, 10]` | `#{}` |
| `call logged-hit #[3] #{hp: 10}` | `#[3]` | `#{hp: 10}` |

`wrap` gives the inner function exactly what the caller supplied. The
last line, `call target args names`, passes both collections on. That's
why `trace` works without knowing the names `damage` or `hp`. Even if a
guard fails, the next method can still match the arguments by name.

### Takeaway

- Use `partial` to save the first few arguments.
- Use `call` to supply arguments you already have as data.
- Use `wrap` to add behavior around a call. Forward both `args` and `names`.

---

## How can I inspect a rule without running it?

A form builder needs the names and types of the inputs to a rule.
`get-sig` returns a detached signature for a single-method function.
`->` describes the result here; it doesn't convert or enforce it.

```slip
fee: fn {units: int -> `int`} [units * 3]
description: get-sig fee
#[description.parameters[0].name, description.return-annotation]
-- => #['units', `int`]
```

For a catalog of record types, store explanatory text in the scope's
reserved `meta` mapping. `name` is useful for display; `type-id` identifies
the prototype even when another scope has the same fields.

```slip
Product: scope #{}
Product.meta.doc: 'One catalog item'
#[Product.meta.name, Product.meta.doc, Product.meta.type-id > 0]
-- => #['Product', 'One catalog item', true]
```

### Give a new function a modified interface

Change the copied parameter and use `sig` to make the new signature.
The old function keeps its own signature.

```slip
fee: fn {units: int} [units * 3]
description: get-sig fee
description.parameters[0].type: `number`
estimate: fn (sig description) [units * 3]
#[estimate 1.5, (do [fee 1.5]).status]
-- => #[4.5, `err`]
```

If the form already describes the fields, `sig` can build the signature
from a dict instead:

```slip
fields: #[#{name: 'units', type: `int`}]
charge: fn (sig #{parameters: fields}) [units * 3]
charge 4
-- => 12
```

### What does the rule actually do?

Suppose you're checking a price list. How many versions of the fee
rule do you have?

```slip
fee: fn {units: int} [units * 3]
fee: fn {units: float} [ceil units |mul 3]
len fee.methods
-- => 2
```

Now suppose you want to try a higher rate for whole units.
`get-body` retrieves that method's Code. Each row is an expression.
Here the third term in the first row is the rate. Try changing it on
a **clone** so you can compare both fees:

```slip
fee: fn {units: int} [units * 3]
trial: clone (get-body fee {units: int})
to-str trial
-- => '[units * 3]'
trial[0][2]: 4
proposed: fn {units: int} trial
#[fee 2, proposed 2]
-- => #[6, 8]
```

## How do I write my own control flow?

Suppose a simulation needs to repeat a step supplied by someone else.
Pass the step as a block. Your function can choose where to run it and
how many times.

### Start with code as data

In SLIP, `[...]` creates a first-class `code` value.

```slip
c: [
  y: 5
  y + 7
]

#[ is-code c, run c ]
-- => #[true, 12]
```

Important: a code value is unevaluated until something runs it.

### Use `run`

`run` executes Code in a fresh scope with access to the root language
environment. It returns the final value. Local names stay in that
scope; shared objects and effects can still change.

```slip
res: run [
  x: 1
  x + 2
]
-- => 3
```

To see whether the temporary name escaped, try reading it afterwards:

```slip
res: run [x: 1; x + 2]
probe: do [ x ]
#[ res, probe.status = err ]
-- => #[3, true]
```

### Use `run-with`

`run-with` executes code in a specific target scope.

```slip
s: scope #{}

out: run-with [
  a: 10
  a * 2
] s

#[ out, s.a ]
-- => #[20, 10]
```

Use `run-with` when you want controlled writes into an object, module scope, or temporary working scope.

### Watch `current-scope`

What if you want to change a name in the function that called you?
Use `current-scope` to get your own scope. From there:

- `meta.parent` takes you to where your function was defined.
- `meta.caller` takes you to where it was called.

### Run a block in its caller

To repeat the simulation step twice, `core-bind` prepares
the block in the caller's environment; `core-execute` runs that prepared
value there. Both updates must reach the caller's `count`:

```slip
twice: fn {body} [
    here: current-scope
    caller: here.meta.caller
    step: core-bind body caller
    core-execute step caller
    core-execute step caller
]
count: 0
twice [count: + 1]
count
-- => 2
```

The prepared value keeps its captures until you edit it. Changing a
saved row affects the next execution of that value. It doesn't change
an independently evaluated block.

For example, an editor can keep a row while the user tries different
prices. Row zero is the first expression; term two is its third term:

```slip
quote: [10 * 2]
row: quote[0]
row[2]: 3
run quote
-- => 30
row[2]: 4
run quote
-- => 40
```

### Give a block a local name

Suppose a report writer wants to choose the name of a column. Accept
the name as a signature, like `foreach`. `extract-simple-param` requires
one name. Pass the signature to `core-bind` so the body can read the new
binding even if an outer function has the same name.

```slip
with-column: fn {column, value, body} [
    name: extract-simple-param column
    here: current-scope
    caller: here.meta.caller
    prepared: core-bind body caller column
    caller[name]: value
    core-execute prepared caller
]
with-column.meta.binds: 0
with-column {total} 25 [total * 2]
-- => 50
total
-- => 25
```

`with-column.meta.binds: 0` tells SLIP the first argument introduces
names. The binding stays in the caller after the block, just like a loop index.

### Stop in the middle of a loop

If the stopping condition occurs inside a step, `loop` repeats until
control leaves, for example with `return` from the surrounding function.
There is no automatic pause between iterations.

```slip
first-large: fn {xs} [
    i: 0
    loop [
        if [i >= (len xs)] [return none]
        if [xs[i] > 10] [return xs[i]]
        i: + 1
    ]
]
first-large #[4, 12, 20]
-- => 12
```

### Constructor functions help here too

The advanced forms `list [ ... ]` and `dict [ ... ]` are useful when you want to construct values from generated code.

```slip
xs: list [
  1
  1 + 1
  3
]

d: dict [
  a: 10
  b: 5 + 1
]
#[xs, d.b]
-- => #[#[1, 2, 3], 6]
```

## How do I build and run code dynamically?

So far the function was known in advance. Sometimes the name of the
operation comes from data too. Start with `call` before building new code.

### Use `call` for dynamic invocation

```slip
call add #[1, 2]
-- => 3
call 'add' #[1, 2]
-- => 3
```

The first call receives the function. The second looks up `add` by name
when the call runs. If you omit the arguments, `call` invokes the target
with no arguments. To construct a path for later use, use `to-path`:

```slip
p: to-path 'a.b'
eq p `a.b`
```

Use `join` to extend a path without converting it to text. A path is
data until something uses it. Here the action is selected at call time:

```slip
rules: #{}
rules.double: fn {n} [n * 2]
action: join `rules` `double`
call action #[6]
-- => 12
```

### Choose where lookup starts

When a local name hides an outer one, `./` starts here, `../` moves
to the parent and `/` starts at the root. A slash also separates path
components, so `rules/double` and `rules.double` name the same field.

```slip
rate: 3
compare: fn {rate} [#[./rate, ../rate, /add rate 1]]
compare 5
-- => #[5, 3, 6]
```

### Compute a key or a receiver

Use a grouped key when a calculation must produce **one index**.
Inside brackets an ungrouped multi-term expression can instead be a
filter. A group at the start of a path lets you read the result of a
call directly:

```slip
bins: #['A', 'B', 'C']
offset: 1
#[bins(offset + 1), (reverse bins)[0]]
-- => #['C', 'C']
```

The path can also name a write or a deletion. For example, a form
can supply the action for filling in a field or clearing it:

```slip
shipment: #{}
call 'shipment.sku:' #['A7']
call '~shipment.sku' #[]
-- => 'A7'
```

### How do I log a batch deletion?

Suppose you want one audit entry after removing all expired offers.
On a deletion, SLIP evaluates the `#(...)` options once, after the
change. Here the message is the number of offers left:

```slip
offers: #[0, 3, 0]
log: do [~offers[< 1]#(remaining: (emit 'audit' (len offers)))]
#[offers, len log.effects, log.effects[0].message]
-- => #[#[3], 1, 1]
```

### Use `inject` and `splice`

What if the part that changes is a whole expression or a series of
statements? `inject` and `splice` let you build code from surrounding values.

#### `inject`

`inject` inserts one value into a code block.

Its argument follows the ordinary value rule: `(inject add)` inserts the function,
while `(inject (add 1 2))` inserts the result. Group nested expressions explicitly.

```slip
my-var: 10

run [
  result: (add (inject my-var) 5)
  result
]
-- => 15
```

You can inject:

- plain values
- path literals
- function objects

```slip
op: `add`
v1: 2
v2: 3

code: [ call (inject op) #[(inject v1), (inject v2)] ]
run code
```

#### `splice`

`splice` inserts multiple values or statements.

```slip
args: #[2, 3]

run [
  add (splice args)
]
-- => 5
```

`splice` is also useful for statement-level expansion when you load code from a file and want to fill in pieces from the caller.

### Load code from files and fill it in

One of the most powerful advanced workflows is:

1. load a `.slip` file as code
2. provide caller values
3. expand it with `inject` and `splice`
4. run it with `run` or `run-with`

That gives you configurable code templates without inventing a separate macro system.

Put the reusable template in `mod.slip`:

```slip
x: (inject module-x)
(splice extra-stmts)
result: add (splice args)
x + result + z
```

Then load and expand it from the caller:

```slip
module-x: 5
args: #[3, 4]
extra-stmts: [ y: 10; z: y * 2 ]

code: file://./mod.slip
run code
```

Use this when code must be assembled from reusable pieces at runtime. For static composition, normal modules are easier.

### Takeaway

This layer is for the cases where static code is not enough.

- use `call` when the target is dynamic
- use `inject` and `splice` when code must be assembled
- prefer static composition whenever it is still clear enough

---

## How do I integrate with Python?

SLIP is designed to be embedded in a Python application.

For example, a Python application can load an order and save it while
SLIP decides which shipping rate applies.

The Python examples use the synchronous public package. The context manager owns
cleanup; long-lived applications can instead call `runner.close()` at shutdown.

### Run one script

Start with a `ScriptRunner` and inspect its result:

```python
from slip import ScriptRunner


with ScriptRunner() as runner:
    result = runner.handle_script("10 + 20")

if result.status == "ok":
    print(result.value)
else:
    print(result.error_message)
```

Every execution returns an `ExecutionResult`. Its main fields are `status`, `value`, `error`, `error_message`, and `side_effects`.

If the rules are already in a file, use `runner.handle_file("mechanics.slip")`.
Later scripts in the same runner can call the functions it defines.

### Expose host objects as data

If a Python object implements `__getitem__`, `__setitem__`, and `__delitem__`, SLIP can use path access against it.

```python
from slip import ScriptRunner, SLIPHost, slip_api_method


class CharacterHost(SLIPHost):
    def __init__(self):
        super().__init__()
        self._data = {"hp": 100}

    def __getitem__(self, key):
        return self._data[key]

    def __setitem__(self, key, value):
        self._data[key] = value

    def __delitem__(self, key):
        del self._data[key]

    @slip_api_method
    def take_damage(self, amount: int):
        self._data["hp"] -= amount


host = CharacterHost()
with ScriptRunner(host_object=host) as runner:
    runner.root_scope["obj"] = host
    result = runner.handle_script("obj.hp: 80; take-damage 3; obj.hp")
```

From SLIP, that object looks like ordinary path-accessible data:

```slip
obj.hp: 80
obj.hp
```

### Expose host methods deliberately

Mark only the methods scripts should be allowed to call. The decorator
exposes a method; it doesn't restrict what that method can do.

Methods decorated with `@slip_api_method` are exposed automatically under `kebab-case` names when the runner uses that host:

<!-- slip-test: fragment -->
```python
runner = ScriptRunner(host_object=host)
```

Then call them from SLIP like any other function:

```slip
take-damage 3
```

### Keep a long-lived runner

For embedded applications, a common pattern is to keep one `ScriptRunner` alive, preload functions into its environment, and then call into that environment repeatedly from Python.

```python
from slip import ScriptRunner


registry = {
    "id:p1": {"name": "Player"},
    "id:goblin-1": {"name": "Goblin"},
}
with ScriptRunner(host_data=registry.__getitem__) as runner:
    runner.handle_script("""
attack: fn {attacker, target} [
    print "attack!"
    return none
]
    """)

    result = runner.handle_script(
        "attack (host-object 'id:p1') (host-object 'id:goblin-1')"
    )
```

This pattern keeps loaded SLIP mechanics available while Python manages the surrounding application.

If the registry changes, the next lookup sees the new data. Replacing
the lookup function itself is different. As with any other function,
[existing definitions keep the one they captured](<02 SLIP Programs.md#when-are-function-bindings-chosen>).

### Takeaway

The usual embedded split is:

- Python owns infrastructure
- SLIP owns rules and mechanics
- one long-lived `ScriptRunner` holds the loaded SLIP environment
- host objects and methods are exposed explicitly

---

## How do I work with host and persisted data?

The preferred host boundary has two entry points:

- `host-object id` returns the native object and resolves the selected object's Scope metadata
- `host-data id` returns the stored dict/list/value unchanged

Both retain the actual Python dict/list or Etcher RD/RL. Scope recognition follows
metadata, not the gateway: marked values support typing and dispatch in either
case, including values nested inside ordinary dicts/lists or persistent containers.
There is no recursive container conversion or replacement-following proxy.

Ordinary assignment keeps references. If `saved: obj.child` reads an RD and the
host later replaces `obj.child`, `saved` still refers to the original persistent
object. Fresh reads of `obj.child` see the replacement. Assigning an existing RD/RL
elsewhere links that object; inserting a new plain dict/list lets Etcher ingest it.

### Use `host-object` for live entities

```slip
person: host-object 'id:player-1'
target: host-object 'id:goblin-1'

attack person target
```

Game logic now receives live typed objects that participate in normal dispatch.

### Use `host-data` for raw stored values

```slip
raw: host-data 'id:player-1'
raw.location
```

Use this form to inspect or manipulate the stored shape directly.

### Use `as-slip` outside the host boundary

`as-slip` validates Scope metadata and resolves the selected object's named
prototype. It returns the original value without copying or walking the graph.
Nested Scopes already participate in dispatch when encountered; they do not need
individual hydration calls.

```slip
obj: as-slip (host-data 'id:player-1')
```

### Serialized shape

How does SLIP know a saved player is a `Character`? The record carries
the name of its prototype:

```json
{
  "__slip__": {
    "type": "scope",
    "prototype": "Character"
  },
  "hp": 77
}
```

### Dispatch example

```slip
Character: scope #{}

describe: fn {x: Character} [ "typed" ]
describe: fn {x} [ "fallback" ]

obj: host-object 'id:player-1'
describe obj
```

Use `as-slip` directly when the data comes from some other boundary, such as raw file, HTTP, or manually assembled dict/list values.

### Takeaway

Use the host boundary deliberately:

- `host-object` for live runtime objects
- `host-data` for raw storage data
- `as-slip` to validate metadata outside that boundary

---

## How do I expose typed commands?

Typed parameters do not have to be first. This is useful for host-backed game verbs where the actor id naturally comes first:

<!-- slip-test: setup=item-host -->
```slip
Item: scope #{}

take: fn {actor-id, obj: Item} [
    #[ `typed`, actor-id, obj.id ]
]

take: fn {actor-id, object-id |where (type-of object-id) = `string`} [
    take actor-id (host-object object-id)
]

#[
    take 'id:actor-1' (host-object 'id:item-1'),
    take 'id:actor-1' 'id:item-1'
]
-- => #[
--   #[`typed`, "id:actor-1", "id:item-1"],
--   #[`typed`, "id:actor-1", "id:item-1"]
-- ]
```

In the first method, `obj: Item` is checked against the second call argument because that is where it appears in the signature.

The wrapper guard uses `type-of`, which returns a path literal. Compare it with a backticked literal like `` `string` ``, not with `'string'` or `"string"`.

### Expose a public command API to Python

Writing a second method for every ID gets repetitive. `command` does
that translation for prototype-typed parameters. `public` makes the
result discoverable by the host.

Save this small example as `command-api.slip` for the Python calls below.
The host supplies the actor and the original text. The client chooses
the item. The result tells the host who took what.

```slip
Persona: scope #{}
Item: scope #{}
take-method: fn {actor: Persona, object: Item, original-text} [
    object.owner: actor
    #[actor.name, object.name, original-text]
]

take: command take-method |public
```

`command` looks up the actor and item with `host-object` each time you
call `take`. The rule still works with the actual objects.

For a larger program with existing `movement.slip` and `combat.slip`
modules, the API file can instead select just the commands to expose:

```slip
-- command-api.slip
movement: import `file://movement.slip`
combat: import `file://combat.slip`

take: command movement.take |public
put: command movement.put |public
attack: command combat.attack |public
```

Only names marked with `|public` become host-visible. Internal helpers stay inside their modules. An `` `id` `` is a string beginning with `id:` and is more specific than `` `string` `` during dispatch. Overloaded methods remain overloaded at the command boundary, and the original generic still performs typed dispatch and evaluates its `|where` guards after hydration.

### Generate the command schema

Import the module from Python and generate JSON Schema for the host-facing command format:

<!-- slip-test: setup=command-module -->
```python
from slip import ScriptRunner


with ScriptRunner() as runner:
    commands = runner.import_public_module("file://command-api.slip")
    schema = commands.json_schema(
        host_parameters={"actor", "original-text"},
    )
```

The schema describes one public call. By default, every JSON-compatible
function parameter appears in the schema. Use `commands.commands_schema()`
for a list of calls and `commands.run_json_commands(payloads)` to run
them in order. Each call has its own result.

For execution, keep the runner open and give it a registry. Here is a
complete call using the small `command-api.slip` above:

<!-- slip-test: setup=command-module -->
```python
from slip import ScriptRunner


registry = {
    "id:persona.1": {
        "__slip__": {"type": "scope", "prototype": "Persona"},
        "name": "Ada",
    },
    "id:item.apple.1": {
        "__slip__": {"type": "scope", "prototype": "Item"},
        "name": "apple",
    },
}
payload = {
    "function": "take",
    "arguments": {
        "object": "id:item.apple.1",
    },
}

with ScriptRunner(host_data=registry.__getitem__) as runner:
    commands = runner.import_public_module("file://command-api.slip")
    context = {"actor": "id:persona.1", "original-text": "take the apple"}
    commands.validate_json_command(payload, host_parameters=context.keys())
    result = commands.run_json_command(payload, host_arguments=context)
    assert result.status == "ok", result.error_message
    assert result.value == ["Ada", "apple", "take the apple"]
    assert registry["id:item.apple.1"]["owner"] is registry["id:persona.1"]
```

`run_json_command` accepts decoded JSON or a JSON string. It checks the
envelope and the selected command's forms, then invokes the function directly.
It doesn't need to generate a schema for unrelated commands or build source.

A trusted shortcut or UI adapter can start with one literal SLIP call instead.
`json_command_from_source` parses that call without executing it and returns the
same JSON envelope:

<!-- slip-test: setup=command-module -->
```python
from slip import ScriptRunner


with ScriptRunner() as runner:
    commands = runner.import_public_module("file://command-api.slip")
    payload = commands.json_command_from_source(
        "take 'id:item.apple.1'",
        host_parameters={"actor", "original-text"},
    )
    assert payload == {
        "function": "take",
        "arguments": {"object": "id:item.apple.1"},
    }
```

The source must contain exactly one public function call with literal arguments.
Variables, paths, blocks, multiple expressions, and private functions are
rejected. Refined `id:` values participate in overload selection, so an ID and
an ordinary string can select different public forms.

Some parameters come from trusted host context rather than JSON. The host chooses those names when generating the schema and supplies their values during execution. Host parameters are omitted from the generated schema. A `|command` adapter applies the same signature-driven hydration to IDs supplied by the host and IDs supplied by JSON.

### Keep entity IDs unchanged

The `id:` prefix is part of the canonical entity ID, not a boundary encoding. JSON, host arguments, entity `.id` fields, and registry keys use the same complete value. `|command` passes that value unchanged to `host-object`, which performs an exact lookup. Ordinary strings and lifecycle identifiers such as ULIDs are unaffected.

### Expose command execution to SLIP

A domain host can expose that utility back to SLIP as `run-json-command`. For example, a game host may treat the current actor as trusted context:

<!-- slip-test: fragment -->
```python
from slip import SLIPHost, slip_api_method


class WorldHost(SLIPHost):
    ...

    @slip_api_method
    def run_json_command(self, actor, command_json):
        result = self.commands.run_json_command(
            command_json,
            host_arguments={
                "actor": actor["id"],
                "original-text": command_json,
            },
        )
        if result.status == "err":
            raise RuntimeError(result.error_message)
        return result.slip_result
```

Then SLIP can use the host bridge normally:

```slip
actor |run-json-command command-json
```

If a public function has multiple JSON-compatible call shapes, its arguments schema uses `anyOf`. Methods that differ only by `|where` collapse to the same public shape; guards remain runtime dispatch details and are not exposed in the schema.

For advice on choosing among these tools, see
[SLIP Best Practices](<04 SLIP Best Practices.md>). To overlap requests
or coordinate independent callers, see [SLIP Concurrency](<05 SLIP Concurrency.md>).
