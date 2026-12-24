# SLIP v0.4.1 — Python interpreter bug fixes

- Assignments inside nested functions no longer change which callable an
  enclosing function captures. Inspecting editable Code preserves its last
  successfully prepared form.
- Plucks and filters now read references and cells like scalar paths. A
  predicate reuses the value it tested. Deleting a reference returns its
  value and removes only the addressed slot.
- Public commands no longer silently discard extra positional arguments
  when the host supplies the rest parameter.
- Resolver transactions preserve private aliases across link deletion.
  Removing a link does not grant write access through a retained alias.

The [interpreter walkthrough](<docs/Interpreter walkthrough.md>) traces
binding, execution, selection and dispatch in the Python runtime.

---

# SLIP v0.4.0 — local resolvers and named calls

## Local ownership

- Give related state one owner with `resolver`. Methods with a typed
  `this` receiver run in queue order. Ordinary calls wait; `submit`
  returns a job. Independent owners can progress concurrently.
- A request reads its pending changes through `this`. Successful requests
  publish them together. An escaping failure discards that owner's
  changes, while completed calls on other owners stand.
- Read a committed value with `::`. Selection happens before copying.
  Separate paths can straddle a commit. Root private writes at `this`;
  aliases do not grant write authority. `this` is reserved for transactions.
- Delivery retries reuse a UUID and share a result. These are local,
  in-memory queues. There is no durable recovery, remote RPC or general
  background SLIP task execution in this release.

See [SLIP Concurrency](<docs/05 SLIP Concurrency.md>) for practical examples.

## Calls and editable Code

- `call` accepts positional lists, named dictionaries or both. Each
  overload binds its own arguments. `wrap`, `partial` and public JSON
  commands preserve names and argument identity through forwarding.
- Typed inline guards can precede a return annotation. Function bodies
  reuse prepared expressions while retaining live parameters. Independent
  block evaluations isolate editable paths and signatures. Editing a
  saved row changes the next execution of that block.

## Embedding and compatibility

- Fresh `ScriptRunner` construction loads bundled `root.slip` through the existing
  persistent unbound-Code cache. Cache hits avoid stdlib parsing while retaining
  isolated editable syntax, per-runner execution/captures and `<stdlib>` diagnostics.
- `add`, `core-add`, and `+` share the same addition primitive, including appending
  a non-list element to a list without mutating the input containers.
- Native host-backed lists compare by contents and concatenate with literal or
  persistent lists in either operand order; concatenation makes a shallow list.
- Host gateways and `as-slip` retain native dict/list/RD/RL values. Saved child
  references keep their original objects after parent replacement; existing
  persistent objects link by UID rather than becoming wrapper values or copies.
- Scope typing, prototype lookup, dispatch, schemas and commands recognize mapping
  metadata directly, including nested persistent Scopes. `scope`/`create` produce
  native metadata-bearing mappings. Scope graph conversion and host container
  proxies are removed; existing stored `__slip__` markers remain supported.
- Restore bare callable pipeline inputs: `time |format` passes the function,
  while `(time) |format` passes its result. Both
  `take-method |command |public` and `command take-method |public` work.
  This corrects the overly broad expression-head rule shipped in 0.3.0; ordinary
  calls and standalone missing-argument errors retain their existing behavior.

---

# SLIP v0.3.0 — synchronous Python runtime

## Included

- One synchronous, run-to-completion evaluator over prepared callable references,
  live getters, native Scopes and editable symbolic Code. The old interpreter and
  its unused pystache dependency are removed.
- The public `slip.ScriptRunner` and CLI use this runtime. Use ordinary `with`,
  synchronous `handle_script`, `slip file.slip` or `python3 -m slip file.slip`.
- Explicit Runner-owned external I/O jobs return pollable native Futures. The
  default keeps one worker; `background_io=False` opts out while retaining
  foreground HTTP. Injected resources remain caller-owned.
- Native host views, prototypes/dispatch, public JSON commands and prepared
  hydration, file/HTTP resources, portable symbolic Code caches, schemas,
  refs/cells, examples/reflection and source diagnostics.
- Tests consolidated under normal `tests/` discovery. Original coupled test
  sources remain in `archive/reference-tests/`; `tests/legacy/INVENTORY.md`
  records public equivalents, approved adaptations, private mechanics and deferrals.
- Koine `>=0.11.2`, preserving native float representation and source round trips.

## Intentional changes and current scope

- Known callable bindings capture when a definition executes; data/member reads,
  parameters and nearer local binders remain live. Generic captures observe new
  methods on that same object. Explicit fresh Code execution observes source edits.
- A function at an expression head or pipe position invokes; missing arguments
  error. Function arguments remain values at every arity. Group nested calls:
  `f time` passes a function; `f (time)` passes its result. Completed grouped
  callable results stay data; `call` explicitly invokes them.
- `call` only invokes, including zero arguments when omitted. Use `to-path` for
  path construction and `core-function` for explicit callable aliases.
- Deletion removes only addressed entries; empty ancestors remain.
- Both quote styles decode escapes; single quotes do not interpolate. Multiline
  framing normalizes before decoding escapes.
- Local SLIP task/sleep suspension, resolver/this transaction authority, remote
  RPC and automatic example-driven signature/method synthesis remain deferred.
  Examples retain metadata and execute on request using explicit signatures.

## Release verification

Final source-matched suite, installed artifact/consumer checks and frozen warm
measurements are recorded on completion. Startup is excluded from performance
acceptance. Historical async-to-sync reports do not establish frozen-release speed.

## Distribution

Use this repository's GitHub release or Git dependency. Public PyPI's `slip` is an
unrelated project. The protected v0.2.1 artifacts and Domain pin remain separate.

---

# SLIP v0.2.1 — frozen Python runtime

This release preserves the tested Python runtime as a rollback baseline before
further callable-reference/accessor work.

## Included

- Binding-aware scope and operator lookup reuse, with live rebinding, shadowing,
  editable syntax, host reads, and independent call scopes preserved.
- A simpler flat expression reducer and invocation path, including early-return
  propagation and explicit separation of deferred work from awaitable data.
- Regression tests and the recorded Python overhead/reducer experiments.
- Installable wheels and source distributions containing `root.slip` and all
  three grammar files. Runner parsing, bare-evaluator bootstrapping, interpolation,
  imports, and compiled-code cache fingerprints use the packaged grammars.
- Koine `>=0.11.1`, including the upstream native-parser fixes.

The benchmark reports identify their measured source checkpoints. They are
historical measurements, not new release-performance or application-latency claims.

## Verification

Release checks use published Koine **0.11.1**, including its Linux native wheel.

- Full SLIP suite: **1,378 passed** on Python 3.12.
- Installed-wheel resource/runtime checks outside the checkout: **4 passed** on
  Python 3.13, covering runner parsing, bare evaluation, interpolation, public
  module invocation, and persistent compiled-code cache reuse.
- Focused lint and whitespace checks passed.
- Current `langscape-domain` working-tree compatibility: **150 passed** both with
  the editable baseline and with the installed wheel. Checks cover commands,
  schemas, prepared-runner isolation, live visibility, and Etcher integration.

## Distribution

Use this repository's GitHub release or a Git dependency on its release commit.
The `slip` project on public PyPI is a different project. The Domain dependency
uses the full release commit SHA so future SLIP checkout changes cannot affect it.
