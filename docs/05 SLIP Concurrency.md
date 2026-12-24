# SLIP Concurrency

**The Problem:** "I'm waiting for prices from two suppliers. Why wait
for the first to reply before asking the second?"

**The Solution:** Start both requests as **I/O jobs**. Then you can
keep working while you wait.

## Background I/O jobs

An ordinary HTTP read waits for the response. `submit` returns a job
handle instead. Quote the locator so SLIP passes an address rather than
reading it first. With a long-lived runner, start both requests now:

```slip
first: submit `https://example.test/first`
second: submit `https://example.test/second`
```

On a later host call, collect whichever quotes are ready. Polling
observes progress; it doesn't drive the requests.

```slip
if [job-done first] [quote-a: do [job-result first]]
if [job-done second] [quote-b: do [job-result second]]
```

`job-done` includes failure and cancellation. `do` lets you inspect
those outcomes. Calling `job-result` before completion raises immediately.

### Collect a job from Python

Submit an HTTP locator or a native async host function to receive a standard
`concurrent.futures.Future`. Submission returns immediately; poll with `done()`
and collect with `result()` after completion. Errors are raised on collection.

<!-- slip-test: fragment -->
```python
job = runner.submit("https://example.test/data")

# On a later host tick:
if job.done():
    value = job.result()
```

For native async operations, pass the function and an argument sequence:

<!-- slip-test: fragment -->
```python
job = runner.submit(host.fetch, ["id:item-1"])
```

If the host exposes an async method as `fetch`, submit its name and
arguments from SLIP in the same way:

<!-- slip-test: fragment -->
```slip
loaded: submit `fetch` #['id:item-1']
```

Changed your mind? Python's `job.cancel()` lets you request cancellation.
It can't undo something the supplier has already done.

### Who runs the work?

The runner has a worker for external I/O. Let it fetch the prices.
Back in your script, compare them and decide what to order.

Your script still runs from start to finish. Loops don't pause to let
other scripts run. The host takes care of timers and application ticks.
Use `with ScriptRunner()` so the worker shuts down when you're done.

### Disable background I/O

Background I/O is enabled by default. Use `background_io=False` for a Runner
without an I/O worker or its event loop:

```python
from slip import ScriptRunner


with ScriptRunner(background_io=False) as runner:
    result = runner.handle_script("10 + 20")
    assert result.status == "ok", result.error_message
    assert result.value == 30
```

### Takeaway

- Use an ordinary read if you need the answer right away.
- Use `submit` when you have other work to do. Disabling background I/O
  still lets you read a URL, but you can't submit it as a job.
- You can't submit arbitrary SLIP blocks. `task` and `sleep` aren't available.

---

## What does a resolver do for me?

**The Problem:** "Both suppliers accepted my orders. What if there's
only enough money for one?"

Start with the simple case. If one script handles all the purchases,
an ordinary function can check the balance:

```slip
withdraw: fn {account, amount} [
    if [amount <= 0] [fail `invalid-amount` amount]
    if [amount > account.balance] [fail `insufficient-funds` amount]
    account.balance: - amount
]
account: #{balance: 100}
withdraw account 70
-- => 30
```

Now two independent callers want 70 each. If both check before either
updates the account, both can see 100.

**The Solution:** Give the account one owner. A **resolver** queues
requests and runs one transaction at a time.

```slip
Bank: resolver #{balance: 100}
withdraw: fn {this: Bank, amount} [
    if [amount <= 0] [fail `invalid-amount` amount]
    if [amount > this.balance] [fail `insufficient-funds` amount]
    this.balance: - amount
]
Bank |withdraw 70
-- => 30
second: do [Bank |withdraw 70]
#[second.error.code, Bank.balance]
-- => #[`insufficient-funds`, 30]
```

We capitalize `Bank` because it names the service. A variable or parameter
that refers to it uses `kebab-case`, as in `customer-bank: Bank`. Both
names refer to the same account and queue.

`this: Bank` makes the first parameter the transaction receiver. Trusted
local code can define the method after Bank exists. The call looks like
any other typed free function. Writes to the owner's data must start
at `this`. An alias doesn't give permission to write.

Keep the check and the change in the **same** request. Two queued calls
are two turns: someone else can act between them.

### What if I want to call the method by name on Bank?

If several modules define a `balance` function, you can give Bank its
own name for the operation. You still pass Bank as the first argument:

```slip
Bank: resolver #{cash: 100}
Bank.balance: fn {this: Bank} [this.cash]
Bank |Bank.balance
-- => 100
```

### What if a later step fails?

Suppose the account must retain 20. Even if a check fails after a write,
an error that leaves the transaction rolls back that owner's changes.

```slip
Bank: resolver #{balance: 100}
reserve: fn {this: Bank, amount} [
    this.balance: - amount
    if [this.balance < 20] [fail `below-minimum` amount]
    this.balance
]
attempt: do [Bank |reserve 90]
#[attempt.status, Bank.balance]
-- => #[`err`, 100]
```

Here the **caller** uses `do`. Catching the failure inside the method and
returning normally would let the transaction commit.

### Can I keep a copy of a statement?

`.` can read a number like `Bank.balance`, but it won't give you a private
dictionary. Use `::` to select a value and make an independent copy.
Here the statement should still show 100 after a withdrawal:

```slip
Bank: resolver #{accounts: #{alice: 100}}

withdraw-if-funds-available: fn {this: Bank, account, amount, minimum-balance} [
    if [amount <= 0] [fail `invalid-amount` amount]
    next: this.accounts[account] - amount
    if [next < minimum-balance] [fail `insufficient-funds` amount]
    this.accounts[account]: next
]

before: Bank::accounts
Bank |withdraw-if-funds-available 'alice' 70 20
attempt: do [Bank |withdraw-if-funds-available 'alice' 15 20]
#[before.alice, Bank::accounts.alice, attempt.status = err]
-- => #[100, 30, true]
```

The first withdrawal leaves 30. The second would leave 15, so Bank refuses it.

`before` is an independent dictionary. Changing it cannot change Bank.
`.` follows references, so `Bank.accounts` would fail: it would hand out
a private dictionary. `::` finishes the path and deep-clones only its
result. `Bank::accounts.alice` reads one number without cloning the accounts.
You cannot write through `::`.

### Can a statement show half a transfer?

**The Problem:** Alice sends Bob 10. Between the debit and the credit,
does a reader see money missing?

**The Solution:** Bank keeps a **shadow** for the request. `this` reads
pending changes first and falls back to committed data. Reading through
`Bank` still shows the last committed balances.

```slip
Bank: resolver #{balances: #{alice: 100, bob: 50}}
transfer: fn {this: Bank, amount} [
    balances: this.balances
    before: balances.alice
    this.balances.alice: - amount
    during: Bank::balances
    this.balances.bob: + amount
    #[before, balances.alice, during.alice, during.bob]
]
receipt: Bank |transfer 10
statement: Bank::balances
#[receipt, statement.alice, statement.bob]
-- => #[#[100, 90, 100, 50], 90, 60]
```

`before` saves a number. `balances` refers to the working balances, so it
sees the debit, even in a helper. It gives no permission to write: keep
`this` on the left of each assignment. Success publishes both changes
together. An error escaping the request discards the shadow.

**Takeaway:** One `Bank::balances` read sees the whole statement before
or after publication, including any filtering and copying. Two separate
reads can straddle a transfer. Use one path or ask a queued method to
compute the answer.

### What happens to the original data?

```slip
row: #{balance: 100}
Bank: resolver #{accounts: #{alice: row}}
account: Bank::accounts.alice
account.balance: 0
row.balance: 50
#[row.balance, account.balance, Bank::accounts.alice.balance]
-- => #[50, 0, 100]
```

Construction, transaction arguments and results cross the boundary by
value. A queued job gets its arguments at submission. Assigning an outside
dictionary or list to `this` also copies it, even when the function reads
it directly from its definition scope:

```slip
shared: #{n: 1}
Bank: resolver #{}
attach: fn {this: Bank} [this.data: shared]
Bank |attach
shared.n: 2
#[shared.n, Bank.data.n]
-- => #[2, 1]
```

Editable Code, signatures and paths also cross by value. Editing a row
of `Bank::body`, for example, changes only the returned Code.

There is one subtlety if you insert a dictionary or list directly into
bound Code. The resolver copies that object. SLIP treats the replacement
as an edit, so the block binds again where you execute it. A function
name in that block can now select a different function. Pass changing
data as a separate argument when you want to keep the original captures.

Inside a transaction, `this` accesses the owner's actual data. Assigning
`this.link: this.data` keeps a link to that same private object. Service
references keep their identity. Ordinary `copy` is still shallow and
`clone` is still deep.

## Can I keep working while a transaction runs?

An ordinary resolver call waits. For a job, pass `submit` the function
and a list starting with the receiver. Both forms join the same queue:

```slip
Bank: resolver #{balance: 100}
deposit: fn {this: Bank, amount} [this.balance: + amount]
balance: fn {this: Bank} [this.balance]
job: submit deposit #[Bank, 10]
statement: Bank |balance
#[statement, job-result job]
-- => #[110, 110]
```

`balance` queues behind `deposit`, so the job has finished when the statement comes back.
Local resolvers have their own queues even with `background_io=False`.
Closing the runner waits for accepted work. A circular chain of waiting
calls fails instead of blocking both owners.

The runtime advances work even when the caller is idle. Polling only tells
you what happened. If you need the balance immediately after a withdrawal,
return it from that transaction: another request may finish before you poll.

### Try both purchases

Submit both withdrawals before collecting either result. A queued
balance check lets us know both requests have had their turn.

```slip
Bank: resolver #{balance: 100}
withdraw: fn {this: Bank, amount} [
    if [amount <= 0] [fail `invalid-amount` amount]
    if [amount > this.balance] [fail `insufficient-funds` amount]
    this.balance: - amount
]
balance: fn {this: Bank} [this.balance]
first: submit withdraw #[Bank, 70]
second: submit withdraw #[Bank, 70]
remaining: Bank |balance
refusal: do [job-result second]
#[job-result first, refusal.error.code, remaining]
-- => #[30, `insufficient-funds`, 30]
```

## What if payment succeeds but delivery fails?

Shop owns the order. Bank owns the balance. Shop cannot change
`Bank.balance` directly, so it asks Bank to charge the account.

```slip
Bank: resolver #{balance: 100}
Shop: resolver #{sold: 0}
charge: fn {this: Bank, price} [this.balance: - price]
buy: fn {this: Shop, price} [
    this.sold: + 1
    Bank |charge price
    fail `delivery-failed` price
]
sale: do [Shop |buy 10]
#[sale.error.code, Shop.sold, Bank.balance]
-- => #[`delivery-failed`, 0, 90]
```

Shop keeps its turn while waiting. Bank commits independently and can
serve its next customer. Shop's failure undoes the sale count but not
the charge. If both changes must succeed together, put them under one
owner. Otherwise the application decides whether to request a refund or
arrange another delivery.

## What if the reply is lost?

When the runtime retries delivery it reuses the request's UUID. Each
retry gets the same job, even if it already finished with a refusal.
Once delivery and execution are over, Bank can forget the request.
You can still collect the result if you kept the job.

Writing `Bank |charge 10` twice creates **two** requests. Neither a new
call nor an arbitrary HTTP server can infer that you meant a retry.

### What can I rely on?

| Need | Python's local resolvers | Limit |
|---|---|---|
| Ordered updates | One writer per owner, in queue order | No global order across owners |
| A consistent answer | Read one committed path or ask one queued method | Separate reads can straddle publication |
| Failure | An escaping error discards the owner's shadow | External effects and other owners' commits stand |
| Independent work | Different owners can progress concurrently | No general SLIP task scheduler or parallel speed guarantee |
| Duplicate delivery | One job across all delivery attempts | No recovery after process loss |

What if a request adds a new rule? `submit` looks up the function now,
so a new name is unavailable until published. For an existing function,
the owner selects the overload when the call gets its turn. It sees a
new rule only if the earlier request succeeded.

Persistent resolver recovery and remote `slip://` execution are planned.
For exact call and storage rules see the [resolver reference](<Appendix A - StdLib Reference.md#resolver-mapping>).
