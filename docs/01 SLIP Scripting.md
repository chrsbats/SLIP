# SLIP Scripting

This guide is a quick, hands-on introduction to SLIP.

By the end, you will be able to:
- Run a script from a file.
- Read JSON from `file://` or `http://`.
- Filter records and select fields with paths.
- Write transformed results back to disk.
- Handle errors gracefully.

---

## How do I write and run a SLIP script?

The first useful thing to know is that a SLIP script is just a sequence of expressions in a file.

Save this as `my-script.slip`. The colon assigns a value to a name;
`{{...}}` inserts a value into the message.

```slip
name: "Karl"
hp: 120

print "{{name}} has {{hp}} HP"

hp
```

This script:

- binds two names
- emits one line of output with `print`
- returns the value of the last expression

### Run a script file

```bash
uv run python3 slip.py my-script.slip
```

When you run a script file, SLIP evaluates the file from top to bottom.

### Start the REPL

```bash
uv run python3 slip.py
```

The REPL is useful when you want to try small expressions before writing a full script.

### What a script is made of

SLIP is intentionally small:

- everything is an expression
- there is no operator precedence
- control flow is mostly regular function calls over code blocks

Use `--` for a note to the end of a line, or `{-- ... --}` for a note
that spans lines. Neither becomes part of the result.

### Takeaway

To get started, think of a SLIP script as:

- a file full of expressions
- evaluated in order
- with the final expression becoming the script's result

## How do expressions evaluate?

Read a SLIP expression in the order it appears on the page.

SLIP evaluates infix operators strictly left-to-right.

```slip
-- Most languages evaluate the multiplication first, producing 20.

-- SLIP reads from left to right: 10 + 5 is 15, then 15 * 2 is 30.
10 + 5 * 2
-- => 30
```

Use parentheses `(...)` when you need a grouped sub-expression:

```slip
result: 10 + (5 * 2) -- 20
```

For a comparison, use `=` for equality and `!=` for inequality. The
result is a boolean (`true` or `false`). For example, to check whether stock has changed:

```slip
expected: 12
counted: 10
counted != expected
-- => true
```

You can also separate multiple expressions on one line with `;`:

```slip
a: 1; b: 2
```

### Takeaway

Read SLIP exactly in the order it appears on the page.

- no hidden precedence rules
- parentheses mean "do this first"
- semicolons let you put more than one expression on a line

---

## How do I work with values and data?

Most scripts start by binding some values, shaping a little data, and moving on.

### Numbers, booleans, none

```slip
count: 3
ratio: 0.75
enabled: true
missing: none
```

Use an integer (`int`) to count things and a `float` for a fractional
measurement. `false` is a boolean answer; `none` means there is no value.
For instance, a missing reading is different from a reading of zero.

### Strings

SLIP has two string types:

- **non-interpolated strings**: single quotes, type `string`: `'...'`
- **i-strings**: double quotes, evaluate `{{...}}` as SLIP expressions: `"Hello {{name}}"`

```slip
name: "Karl"

msg: "Hello {{name}}"
path: '/tmp/data.json'
```

Both quote styles recognize `\n` (newline), `\r` (carriage return), `\t` (tab),
`\\` (backslash), `\'` and `\"` (quotes). For example, `'a\nb'` contains two
lines. To write a literal backslash followed by `n`, use `'a\\nb'`.

Indent a long message to fit your code. SLIP removes the shared indent
and the first and last line breaks:

```slip
name: "Karl"
greeting: "
    Hello {{name}}!
    Welcome back.
"
-- => "Hello Karl!\nWelcome back."
```

Want those line breaks? Write them explicitly: `"\nHello.\n"`.

To calculate with a reading supplied as text, convert it first. Like
`print`, a conversion is a function: write its name before its input.
`to-int` and `to-float` return `none` for unrecognizable text.

```slip
reading: to-float '12.5'
reading + 1
-- => 13.5
to-int 'unknown'
-- => none
```

### Lists and dicts

The two most common data structures are lists and dicts.
Use a list for values in order, and a dictionary for fields you want
to look up by name. `#[...]` builds a list and `#{...}` builds a
dictionary. Each entry can hold a different type of value. Separate
entries with commas or newlines. Each entry evaluates to one value.

```slip
nums: #[ 10, 20, 30 ]
player: #{ name: "Karl", hp: 120 }

#[ nums[0], player.name ]
```

Indexes start at zero. A **path** such as `player.name` reads a field.
Use brackets if the field name comes from a variable. Test membership
before reading a field that might be absent:

```slip
packet: #{'sensor-id': 'A', reading: none}
field: 'sensor-id'
#[packet[field], 'reading' in packet, 'units' in packet]
-- => #['A', true, false]
```

You can also build the key when creating a dictionary. Use quotes
for names containing spaces and double quotes to insert a value:

```slip
unit: 'kg'
parcel: #{"weight in {{unit}}": 12}
parcel['weight in kg']
-- => 12
```

### Takeaway

For basic scripting, the values to reach for first are:

- numbers
- booleans
- strings
- lists
- dicts

With those basic values, you can call functions and use control flow.

---

## How do I call functions and use control flow?

Once you have values, the next question is how to do work with them.

### Function calls

Calls are space-separated (no commas):

```slip
-- The following returns 30
add 10 20
```

### The pipe `|`

The pipe passes the value on the left as the first argument:

```slip
-- Returns 30
10 |add 20
-- Also returns 30
10 |add 5 |mul 2
```

### Defining functions with `fn`

If several screens add the same ten-point bonus, give the rule a name.
You define a function using a signature `{...}` and a body `[...]`:

- `{...}` is a **sig literal**: it declares parameters rather than evaluating them
- `[...]` is a code block: the body runs when you call the new function

```slip
add-ten: fn {n} [
    n + 10
]
```

`n` is a name local to this call. The last expression supplies the
result, so passing 5 gives 15:

```slip
result: add-ten 5
```

A call takes everything up to the next pipe or the end of the group.
To use one call as an argument to another, put it in parentheses:

```slip
four: fn {a, b, c, d} [a + b + c + d]
twice: fn {x} [x * 2]
four 1 2 (twice 3) 4
-- => 13
1 |four 2 (twice 3) 4
-- => 13
```

Without parentheses, `mul` itself is an argument. So
`add 1 2 mul 3` gives `add` four arguments and fails. To multiply
the sum by three, write `add 1 2 |mul 3`. That gives 9.

Interpolation can call functions and read paths in the current scope:

```slip
display-name: fn {obj} [ obj.name ]
item: #{ name: 'brass key' }

"You take {{display-name item}}."
```

### Code blocks

A `[...]` block is a **code value** (unevaluated code). Control-flow functions decide when to run it.

### `if`

Suppose a status display needs one of two labels. `if` evaluates its
condition and runs only the selected block. Its result is the value of
that block. Without an alternative, a false condition gives `none`.

```slip
hp: 40

status: if [hp > 50] [
    "Healthy"
] [
    "Wounded"
]
```

### `while`

Use `while` when the next step depends on a value that changes. Here
the countdown ends when the condition becomes false:

```slip
i: 3
while [i > 0] [
    print i
    i: i - 1
]
```

An update like `i: - 1` uses the previous value of `i` on the left of
`-`. If you know the count, `for` supplies the index for you. It stops
before the end value:

```slip
total: 0
for {i} 1 4 [total: + i]
total
-- => 6
```

Just like a function parameter, `{i}` gives a name to the value
you'll use in the block. Here `i` takes the values 1, 2 and 3.

### `foreach`

Use `foreach` when you need each item rather than its position.
It takes a **sig literal** for the loop variable pattern.

This is the same idea as `fn {args} [...]`: the `{...}` part tells SLIP what names to bind, not what values to compute.

```slip
items: #[ "Sword", "Shield", "Potion" ]
foreach {item} items [
    print "You have a {{item}}"
]
```

To total the contents of a warehouse, use `{k, v}` to name each
dictionary key and its value. Use `{k}` for keys alone.

```slip
stock: #{bolts: 12, washers: 8}
total: 0
foreach {part, count} stock [total: + count]
total
-- => 20
```

### Guard a read

`and` stops at a false left side and `or` stops at a true one. Put the
cheap check first so an absent field is never read. Use `when` for a
single conditional action.

```slip
order: #{}
when [('rush' in order) and order.rush] [print 'Expedite']
not ('rush' in order)
-- => true
```

### Takeaway

The common pattern is:

- call functions with spaces
- pipe values when it reads more naturally
- use `fn` to define reusable behavior
- pass code blocks to control-flow functions like `if`, `while`, and `foreach`

---

## How do I query and update collections?

Path syntax lets you index, slice, filter, and “pluck” values from collections.

### Take part of a list

For a page of results, use `[start:end]`. The end is excluded. Omit
either bound to go to that edge of the list. A slice on the left replaces
that span, even if the replacement has a different length.

```slip
days: #['Mon', 'Tue', 'Wed', 'Thu']
days[1:3]
-- => #['Tue', 'Wed']
days[1:3]: #['closed']
days
-- => #['Mon', 'closed', 'Thu']
```

### Filtering lists with `[ ... ]`

To find everyone who needs treatment, keep only records that pass a test.
Inside a filter predicate:

- `.field` means “field on the current item”
- bare names are lexical variables from outside the list

```slip
players: #[
    #{ name: "Karl",  hp: 120 },
    #{ name: "Jaina", hp: 45  }
]

wounded: players[.hp < 50]
names: wounded.name
```

### Pluck (vectorized field access)

If you do `.name` on the list of dictionaries above, you get a new list of names:

```slip
names: players.name -- #["Karl", "Jaina"]
hps: players.hp     -- #[120, 45]
```

Note: for lists, filters and plucks return normal (eager) lists in the current interpreter.

If the selection rule already has a name, pipe each candidate into it.
Here the filter keeps the original orders, not the totals:

```slip
cost: fn {order} [order.units * order.price]
orders: #[#{units: 3, price: 4}, #{units: 1, price: 5}]
orders[|cost > 10].units
-- => #[3]
```

### Build new data vs update in place

When transforming records, you’ll usually use one of these patterns:

- **Build a new value** when you want a clean transformed result
- **Update in place** when you want to change the existing data directly

### Build a new list or dict

For a summary, count the matching records with `len` and pluck just
their names. Neither operation edits the originals.

```slip
players: #[
    #{ name: "Karl",  hp: 120 },
    #{ name: "Jaina", hp: 45  }
]

wounded: players[.hp < 50]

wounded-report: #{
    count: len wounded,
    names: wounded.name
}
```

### Update in place

If a query appears on the left side of an assignment, SLIP can update multiple items.

Assignment is an expression: it returns the value it wrote. For vectorized updates, it returns the list of new values written to the matched targets.
Supply a single value to set every selected field to the same reading.
Start with an operator to calculate a new value for each field instead.

Example: boost HP for players with HP < 50:

```slip
players: #[
    #{ name: "Karl",  hp: 120 },
    #{ name: "Jaina", hp: 45  }
]

-- Pluck every HP value.
players.hp
-- => #[120, 45]

-- Select HP values below 50.
players.hp[< 50]
-- => #[45]

-- Replace each selected value with itself times 1.1.
players.hp[< 50]: * 1.1
-- => #[49.5]

players.hp
-- => #[120, 49.5]
```

The “filter then pluck” version is equivalent:

```slip
players[.hp < 50].hp: * 1.1
```

To import a different reading for each sensor, supply a list in
selection order. Use a path on the left: assigning to a saved list of
numbers would only replace that list.

```slip
sensors: #[#{reading: 0}, #{reading: 0}]
old: sensors.reading
sensors.reading: #[12, 17]
#[old, sensors.reading]
-- => #[#[0, 0], #[12, 17]]
```

### Delete exactly the addressed entry

`~path` removes that entry, or the entries selected by a query. Deleting
the last field leaves the containing dictionary in place:

```slip
obj: #{child: #{hp: 10}}
~obj.child.hp
-- => 10
len obj.child
-- => 0
```

To discard several expired offers, delete the filtered selection:

```slip
offers: #[#{days: 0}, #{days: 3}, #{days: 0}]
~offers[.days = 0]
offers.days
-- => #[3]
```

### Takeaway

For collection work, the usual progression is:

- filter with `[...]`
- pluck with `.field`
- either build a new result or update matching values in place

---

## How do I read files and HTTP data?

This is the core scripting workflow: load data, reshape it, and save it again.

Save this roster as `input.json` beside the script:

```json
{"players": [{"name": "Karl", "hp": 120}, {"name": "Jaina", "hp": 45}]}
```

This script writes a report with just Jaina's name and a count of one:

```slip
-- Read JSON.
data: file://input.json

-- Filter and reshape it.
wounded: data.players[.hp < 50]
report: #{
    wounded-count: len wounded,
    names: wounded.name
}

-- Write JSON.
file://out.json: report
```

The following sections unpack each step.

### Read from a file (`file://`)

The file extension controls parsing for structured formats:

- `.json` → JSON
- `.yaml` / `.yml` → YAML
- `.toml` → TOML

```slip
data: file://input.json
```

### Query a scheme read directly

Read paths can continue into indexes, filters, and fields. The query is applied to the value after the file is loaded:

```slip
first-name: file://input.json['players'][0].name
```

Binding first is also useful when you reuse the data or want to make a longer transformation easier to read:

```slip
data: file://input.json
names: data.players.name
```

### Read from HTTP (`http://` / `https://`)

Suppose a team publishes the same roster as `input.json` at the
example address below. The response is a dictionary with a `players`
list. Replace the address with your service's URL to try this.

```slip
resp: http://api.example.com/players.json
resp.players.name
```

That gives both names, Karl and Jaina. To find only players above 100
HP, select the `players` field before filtering. The brackets mark the
end of the URL. SLIP downloads the response and filters it locally:

```slip
names: http://api.example.com/players.json['players'][.hp > 100].name
```

The result is `#['Karl']`. These are alternatives: each URL read sends
a request. Reuse `resp` for several queries on the same response.

### Write to a file

Write JSON by using a `.json` filename:

```slip
out: #{
    names: #[ "Karl", "Jaina" ]
}
file://out.json: out
```

### Takeaway

The standard pattern is:

1. read and query the data source directly, or bind it when that is clearer
2. transform the resulting value
3. write out the result if needed

---

## How do I report output, success, and failure?

Scripts usually need to do three things beyond pure calculation:

- report output
- signal success or failure
- recover from expected failure cases

SLIP scripts report output as **effects**.

- `emit` takes a topic and a message and appends an event to the script’s output log.
- A single dict or list message is preserved as structured data for the host.
- Your host (or CLI) decides what to do with emitted events (show them, save them, ignore them).
- `print` is a convenience that emits to the standard output topic.
- Use `stderr` for diagnostics so callers can separate warnings from output.

```slip
emit "debug" "starting script"
emit "event" #{ type: 'start', ok: true }
print "Hello, world"
```

You can emit from anywhere, including loops and functions:

```slip
count-down: fn {n} [
  i: n
  while [i > 0] [
    emit "debug" "i = {{i}}"
    i: i - 1
  ]
  emit "debug" "done"
]

count-down 3
```

### Handling failures and expected errors

There are two kinds of “things that go wrong”:

1) **Script errors** (type errors, missing paths, etc.) normally stop the script.
2) **Expected domain failure** is signaled with `fail`, optionally with a code and structured data.

Suppose you're looking up a player. Use `return` to give the caller
the player you found, and `fail` if there's no match.

How will the caller know *why* the lookup failed? Give the failure
a label. Backticks preserve a path like `` `not-found` `` as a value
instead of looking it up.

```slip
find-player: fn {players, player-id} [
    matches: players[.id = player-id]
    if [(len matches) = 0] [
        fail `not-found` #{ player-id: player-id }
    ]
    return matches[0]
]
```

`return` takes at most one value. Group a calculation, as in `return (n + 1)`.
With `fail data`, the code is always `` `error` ``. Use `fail code data`
when callers need to distinguish missing players from other failures.

### Capturing failures with `do`

`do` runs a block and returns an `Outcome` directly:

- `.status`: `ok` or `err`
- `.value`: the ordinary result on success
- `.error`: structured failure details on error
- `.effects`: effects emitted during the block

`ok` and `err` are names for the path values `` `ok` `` and `` `err` ``.

For a domain failure, `.error` includes `.kind`, `.code`, `.message`, and `.data`. Runtime and protocol failures use the same top-level `Outcome` shape.

For instance, an importer can reject a row but still tell the operator
which row it was processing. `do` captures the output in order. The
same output also reaches the host. `stderr` reports a diagnostic; only
`fail` stops the block here.

```slip
attempt: do [
    stderr 'Checking row 7'
    fail `missing-sku` #{row: 7}
]
#[attempt.status, attempt.error.code, attempt.error.data.row,
  attempt.effects[0].topics, attempt.effects[0].message]
-- => #[`err`, `missing-sku`, 7, #['stderr'], 'Checking row 7']
```

For an unexpected calculation error, the caller can use the same test:

```slip
log: do [
    10 / 0
]

if [log.status = err] [
    print "It failed: {{log.error.message}}"
] [
    print "It worked: {{log.value}}"
]
```

### HTTP failures and full responses

Suppose the roster service is temporarily unavailable. On success, save
both names. On an HTTP error such as 503, keep the previous file and
report the status. By default a non-2xx response signals a protocol
failure, which `do` captures:

```slip
request: do [ http://api.example.com/players.json ]

if [request.status = err] [
    print request.error.message
] [
    names: request.value.players.name
    file://out.json: #{ names: names }
]
```

The error's `protocol-status` is the HTTP status, or `none` if no
response arrived. Use `message` when either can happen.

Want the version of the roster too? Add an option with `#(...)`.
In full mode you get the headers, status and body even on an HTTP
error. This prints the version tag if the server sent one:

```slip
resp: http://api.example.com/players.json#(response-mode: `full`)
if ['etag' in resp.meta.headers] [print resp.meta.headers.etag]
if [(resp.status >= 200) and (resp.status < 300)] [
    print resp.value.players.name
] [
    print "Request failed with HTTP status {{resp.status}}"
]
```

Full mode changes how SLIP handles a response. A connection failure
still needs `do` because there is no response to inspect.

### Takeaway

For everyday scripting:

- use `print` or `emit` for output
- return ordinary values and use `fail` for failures
- use `do` when you want to capture a failure instead of stopping immediately

With these tools, you know enough SLIP to write useful self-contained scripts.

When several scripts need the same rules, continue with
[SLIP Programs](<02 SLIP Programs.md>).

---
