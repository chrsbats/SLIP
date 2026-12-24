"""Local transactions, including the synchronous resolver authority contracts."""

import gc
import weakref
from concurrent.futures import ThreadPoolExecutor
from threading import Event
from uuid import UUID

import pytest

from slip import ScriptRunner
from slip.slip_core import Failure
from slip.slip_resolvers import Owner


@pytest.fixture(scope="module")
def shared_runner():
    with ScriptRunner(background_io=False) as runner:
        yield runner


@pytest.fixture
def shutdown_runner():
    with ScriptRunner(background_io=False) as runner:
        yield runner


def run(runner, source):
    result = runner.handle_script(source)
    assert result.status == "ok", result.error_message
    return result.value


def test_ordinary_execution_never_enters_resolver_code(runner):
    import sys
    from slip import slip_resolvers

    calls = []

    def record(frame, event, arg):
        if event == "call" and frame.f_globals is vars(slip_resolvers):
            calls.append(frame.f_code.co_name)

    previous = sys.getprofile()
    try:
        sys.setprofile(record)
        result = run(runner, """
            obj: #{n: 0, rows: #[1, 2, 3]}
            step: fn {x} [obj.n: + x; obj.rows]
            exercise: fn {n} [foreach {i} (range n) [step 1]]
            exercise 1000
            #[obj.n, obj.rows]
        """)
    finally:
        sys.setprofile(previous)
    assert result == [1000, [1, 2, 3]]
    assert runner.services is None
    assert not calls, set(calls)


def test_idle_owner_adds_no_calls_or_lock_to_prepared_work(runner, monkeypatch):
    import sys
    from collections import Counter
    from slip import slip_resolvers
    from slip.slip_core import invoke

    run(runner, """
        obj: #{n: 0, rows: #[#{hp: 1}, #{hp: 2}]}
        step: fn {obj} [obj.n: + 1; obj.rows.hp: + 1; obj.rows.hp]
    """)
    step, obj = runner.scope["step"], runner.scope["obj"]

    def exercise():
        calls = Counter()

        def record(frame, event, arg):
            if event == "call" and frame.f_globals["__name__"].startswith("slip."):
                calls[frame.f_code] += 1

        previous = sys.getprofile()
        with monkeypatch.context() as patch:
            if runner.services:
                patch.setattr(runner.services, "lock", None)
            try:
                sys.setprofile(record)
                result = runner._run(lambda frame: invoke(step, [obj], frame))
            finally:
                sys.setprofile(previous)
        assert result.status == "ok", result.error_message
        assert result.value == [obj["n"] + 1, obj["n"] + 2]
        assert not any(code.co_filename == slip_resolvers.__file__ for code in calls)
        return calls

    plain = exercise()
    bank = run(runner, "Bank: resolver #{n: 0}")
    assert exercise() == plain
    run(runner, "deposit: fn {this: Bank} [this.n: + 1]; Bank |deposit")
    assert exercise() == plain
    assert bank["n"] == 1 and obj["n"] == 3


def test_transaction_assignment_copies_captured_data_without_claiming_it(runner):
    bank = run(runner, """
        shared: #{n: 1}
        Bank: resolver #{}
        attach: fn {this: Bank} [this.data: shared]
        Bank |attach
        Bank
    """)
    assert run(runner, "shared.n: 2; #[shared.n, Bank.data.n]") == [2, 1]
    assert type(runner.scope["shared"]) is dict
    assert bank["data"] is not runner.scope["shared"]
    assert run(runner, "type-of shared = `dict`")


def test_transaction_ingress_keeps_cycles_and_internal_links(runner):
    row = {"n": 1}
    row["self"] = row
    runner.scope["rows"] = [row, row]
    bank = run(runner, """
        Bank: resolver #{items: #[]}
        attach: fn {this: Bank} [
            this.items[0:0]: rows
            this.link: this.items[0]
            this.link.n: + 1
        ]
        Bank |attach
        Bank
    """)
    assert bank["items"][0] is bank["items"][1] is bank["link"]
    assert bank["link"]["self"] is bank["link"] and bank["link"] is not row
    assert run(runner, "rows[0].n: 3; rows[1]: none; Bank.link.n") == 2
    result = run(runner, "Bank::items")
    assert type(result) is list and type(result[0]) is dict
    assert result[0] is result[1] is result[0]["self"]


def test_vector_assignment_copies_one_graph_per_assignment(runner):
    assert run(runner, """
        shared: #{n: 1}
        Bank: resolver #{rows: #[#{}, #{}]}
        attach: fn {this: Bank} [
            this.rows.data: shared
            this.rows[0].data.n: 2
            this.rows.other: #[shared, shared]
            this.rows[0].other.n: 3
        ]
        Bank |attach
        #[shared.n, Bank.rows[1].data.n, Bank.rows[1].other.n]
    """) == [1, 2, 3]


def test_vector_method_definitions_have_independent_dispatch(runner):
    assert run(runner, """
        Bank: resolver #{rows: #[#{}, #{}, #{}]}
        install: fn {this: Bank} [
            this.rows.op: #[fn {x} [x + 1], fn {x} [x + 2], fn {x} [x + 3]]
        ]
        Bank |install
        #[Bank.rows[0].op 10, Bank.rows[1].op 10, Bank.rows[2].op 10]
    """) == [11, 12, 13]
    rows = runner.scope["Bank"]["rows"]
    assert len({id(row["op"].methods) for row in rows}) == 3


def test_resolver_metadata_does_not_turn_a_scope_into_a_service(runner):
    assert run(runner, """
        obj: scope #{n: 1}
        obj.meta.resolver: true
        obj.n: + 1
        #[type-of obj = `scope`, obj.n]
    """) == [True, 2]


def test_prepared_paths_observe_first_resolver_in_same_script(runner):
    assert run(runner, """
        read: fn {obj} [obj.rows]
        change: fn {obj} [obj.rows[0]: 7]
        snapshot: fn {obj} [obj::rows]
        ordinary: #{rows: #[0]}
        change ordinary
        Bank: resolver ordinary
        denied-read: do [read Bank]
        denied-write: do [change Bank]
        #[read ordinary, snapshot Bank, denied-read.status = err, denied-write.status = err]
    """) == [[7], [7], True, True]
    for source in ("read Bank", "change Bank"):
        assert "resolver" in runner.handle_script(source).error_message
    assert run(runner, "Bank::rows") == [7]


def test_late_methods_dispatch_by_owner_and_keep_local_authority(runner):
    assert run(runner, """
        A: resolver #{hp: 10}
        B: resolver #{hp: 20}
        #[A.meta.resolver, (type-of A) = `resolver`]
    """) == [True, True]
    assert run(runner, """
        change: fn {this: A} [this.hp: + 1]
        change: fn {this: B} [this.hp: + 2]
        A.damage: fn {this: A, n} [this.hp: - n]
        #[A |change, B |change, A |A.damage 5, call change #{this: B}]
    """) == [11, 22, 6, 24]
    for source in ("call change.methods[0] #[B]", "B |A.damage 5"):
        assert "No matching method" in runner.handle_script(source).error_message
    assert "reserved" in runner.handle_script(
        "C: scope #{hp: 1}; f: fn {this: C} [this.hp: 0]; C |f"
    ).error_message
    assert "resolver transaction" in runner.handle_script("this.hp: 0").error_message


def test_method_defined_inside_own_turn_rolls_back_with_it(runner):
    result = runner.handle_script("""
        Bank: resolver #{balance: 100}
        reject: fn {this: Bank} [
            Bank.read: fn {this: Bank} [this.balance]
            fail 'rejected'
        ]
        Bank |reject
    """)
    assert result.status == "err" and "rejected" in result.error_message
    assert "read" not in runner.scope["Bank"]


@pytest.mark.parametrize("source", [
    "this: 1", "~this", "f: fn {this} [none]", "f: fn {x, this: Bank} [x]",
    "foreach {this} #[1] [none]",
])
def test_this_is_reserved_for_transaction_receivers(runner, source):
    result = runner.handle_script(source)
    assert result.status == "err" and "this" in result.error_message


def test_installing_a_function_isolates_its_guard_list(runner):
    bank = run(runner, """
        original: fn {x} [x]
        Bank: resolver #{quote: core-function `original`}
        Bank
    """)
    run(runner, "original |where [x > 0]")
    assert runner.handle_script("original -1").status == "err"
    assert bank["quote"].methods[0].meta["guards"] == []
    assert run(runner, "Bank.quote -1") == -1


def test_method_metadata_is_owned_and_rolls_back_in_place(runner):
    bank = run(runner, """
        Bank: resolver #{}
        Bank.quote: fn {this: Bank, amount} [amount]
        revise: fn {this: Bank, label, reject} [
            this.quote.meta.label: label
            if [reject] [
                this.quote.meta.details.rate: 7
                this.quote.meta.preview: true
                fail 'rejected'
            ]
            this.quote.meta.details: #{rate: 2}
        ]
        Bank
    """)
    metadata = bank["quote"].meta
    assert "resolver" in runner.handle_script("saved: Bank.quote.meta").error_message
    runner.scope["saved"] = metadata  # Even a host-supplied alias cannot write.
    for mutation in ("saved.label: 'outside'", "Bank.quote |example {amount: 1 -> 1}"):
        denied = runner.handle_script(mutation)
        assert denied.status == "err" and "resolver" in denied.error_message
        assert metadata == {}

    run(runner, "Bank |revise 'current' false")
    details = metadata["details"]
    assert runner.handle_script("saved.details.rate: 0").status == "err"
    rejected = runner.handle_script("Bank |revise 'draft' true")
    assert rejected.status == "err" and "rejected" in rejected.error_message
    assert bank["quote"].meta is metadata
    assert metadata["details"] is details
    assert metadata == {"label": "current", "details": {"rate": 2}}
    assert run(runner, "Bank |revise 'next' false; saved.label") == "next"


def test_reflected_overload_metadata_respects_the_same_owner(runner):
    bank = run(runner, """
        Bank: resolver #{}
        Bank.quote: fn {this: Bank, amount |where amount > 0} [amount]
        reject: fn {this: Bank} [
            this.quote.methods[0].meta.label: 'draft'
            fail 'rejected'
        ]
        Bank
    """)
    saved = bank["quote"].methods[0].meta
    runner.scope["saved"] = saved
    for mutation in ("saved.label: 'outside'", "~saved.guards[0]",
                     "Bank.quote |where [false]"):
        denied = runner.handle_script(mutation)
        assert denied.status == "err" and "resolver" in denied.error_message
    failed = runner.handle_script("Bank |reject")
    assert failed.status == "err" and "rejected" in failed.error_message
    assert "label" not in saved
    assert run(runner, "Bank |Bank.quote 5") == 5


@pytest.mark.parametrize("initial", ["#{old: #{}}", "#{old: #{}, info: none, checks: none}"])
def test_shared_method_metadata_survives_commit_and_rollback(runner, initial):
    bank = run(runner, "Bank: resolver " + initial + """
        Bank.quote: fn {this: Bank, amount |where amount > 0} [amount]
        share: fn {this: Bank} [
            this.info: this.quote.methods[0].meta
            this.checks: this.info.guards
            ~this.old
            this.info.label: 'current'
        ]
        reject: fn {this: Bank} [
            this.info.label: 'draft'
            this.info: none
            fail 'rejected'
        ]
        Bank
    """)
    saved = bank["quote"].methods[0].meta
    runner.scope["saved"] = saved
    assert run(runner, "Bank |share") == "current"
    assert bank["info"] is saved
    assert bank["checks"] is saved["guards"]
    for mutation in ("saved.label: 'outside'", "~Bank.checks[0]"):
        assert "resolver" in runner.handle_script(mutation).error_message
    assert "rejected" in runner.handle_script("Bank |reject").error_message
    assert bank["info"] is bank["quote"].methods[0].meta is saved
    assert saved["label"] == "current"
    assert "resolver" in runner.handle_script("saved.label: 'outside'").error_message
    assert run(runner, "Bank |Bank.quote 5") == 5


def test_failed_result_copy_discards_replacement_and_keeps_protection(runner, monkeypatch):
    from slip import slip_resolvers

    bank = run(runner, """
        Bank: resolver #{account: #{balance: 10}}
        other: #{balance: 20}
        replace: fn {this: Bank, data} [this.account: data]
        Bank
    """)
    runner.scope["saved"] = bank["account"]
    clone = slip_resolvers.clone_data

    def fail_copy(value, memo=None):
        if isinstance(value, slip_resolvers.ShadowDict):
            raise ValueError("failed result copy")
        return clone(value, memo)

    with monkeypatch.context() as patch:
        patch.setattr(slip_resolvers, "clone_data", fail_copy)
        assert "failed result copy" in runner.handle_script("Bank |replace other").error_message
    assert bank["account"] is runner.scope["saved"]
    for mutation in ("Bank.account: none", "saved.balance: 0"):
        assert "resolver" in runner.handle_script(mutation).error_message
    result = run(runner, "other.balance: 30; Bank |replace other")
    assert result == bank["account"] == {"balance": 30}
    assert result is not bank["account"] and bank["account"] is not runner.scope["other"]


def test_method_extension_rolls_back_in_place_and_can_commit(runner):
    bank = run(runner, """
        Bank: resolver #{}
        Bank.quote: fn {this: Bank, amount} ['original']
        extend: fn {this: Bank, reject} [
            this.quote: fn {this: Bank, amount: int} ['integer']
            if [reject] [fail 'rejected']
        ]
        Bank
    """)
    quote = bank["quote"]
    methods = quote.methods
    original, = methods
    assert run(runner, "Bank |Bank.quote 5") == "original"
    failed = runner.handle_script("Bank |extend true")
    assert failed.status == "err" and "rejected" in failed.error_message
    assert bank["quote"] is quote
    assert quote.methods is methods
    assert len(methods) == 1 and methods[0] is original
    assert run(runner, "Bank |Bank.quote 5") == "original"
    for mutation in (
        "saved: Bank.quote.methods; ~saved[0]",
        "alias: core-function `Bank.quote`; alias: fn {x} [0]",
    ):
        denied = runner.handle_script(mutation)
        assert denied.status == "err" and "resolver" in denied.error_message
        assert methods == [original]

    run(runner, "Bank |extend false")
    assert bank["quote"] is quote
    assert len(methods) == 2 and methods[0] is original
    assert run(runner, "#[Bank |Bank.quote 5, Bank |Bank.quote 'five']") == [
        "integer", "original",
    ]


@pytest.mark.parametrize("reject", [True, False])
def test_queued_call_only_uses_committed_methods(runner, reject):
    entered, release = Event(), Event()

    def pause():
        entered.set()
        assert release.wait(10)

    runner.root_scope["pause"] = pause
    bank = run(runner, """
        Bank: resolver #{balance: 0}
        Bank.put: fn {this: Bank, amount} ['fallback']
        Bank.quote: fn {this: Bank, amount: string} [amount]
        revise: fn {this: Bank, reject} [
            this.put: fn {this: Bank, amount: int} [this.balance: + amount]
            this.quote: fn {this: Bank, amount: int} [amount + 1]
            this.reset: fn {this: Bank} [this.balance: 100]
            pause
            if [reject] [fail 'rejected']
        ]
        Bank
    """)
    revision = runner.submit(runner.scope["revise"], [bank, reject])
    try:
        assert entered.wait(5)
        put = run(runner, "submit Bank.put #[Bank, 42]")
        quote = run(runner, "submit Bank.quote #[Bank, 42]")
        reset = runner.handle_script("submit Bank.reset #[Bank]")
        assert reset.status == "err" and "reset" in reset.error_message
        assert not put.done()
    finally:
        release.set()
    if reject:
        with pytest.raises(Failure, match="rejected"):
            revision.result(5)
        assert put.result(5) == "fallback"
        with pytest.raises(TypeError, match="No matching method"):
            quote.result(5)
        assert "reset" in runner.handle_script("submit Bank.reset #[Bank]").error_message
        assert bank["balance"] == 0
    else:
        revision.result(5)
        assert put.result(5) == 42
        assert quote.result(5) == 43
        assert run(runner, "submit Bank.reset #[Bank]").result(5) == 100


def test_mixed_overloads_rematch_in_turn_without_replaying_guard(runner, monkeypatch):
    entered, release = Event(), Event()
    checks = []

    def decline(amount):
        checks.append(amount)
        return False

    def pause():
        entered.set()
        assert release.wait(10)

    runner.root_scope["decline"] = decline
    runner.root_scope["pause"] = pause
    revision = run(runner, """
        Bank: resolver #{balance: 0}
        Bank.put: fn {this: Bank, amount} ['fallback']
        install: fn {this: Bank} [
            this.put: fn {bank: Bank, amount: int |where decline amount} ['ordinary']
        ]
        Bank |install
        revise: fn {this: Bank} [
            this.put: fn {this: Bank, amount: int} [this.balance: + amount]
            pause
        ]
        submit revise #[Bank]
    """)
    owner = runner.scope["Bank"].owner
    accept = owner.accept

    def release_after_enqueue(key, operation):
        pending = accept(key, operation)
        assert checks == [42]
        release.set()
        return pending

    try:
        assert entered.wait(5)
        monkeypatch.setattr(owner, "accept", release_after_enqueue)
        result = run(runner, "Bank |Bank.put 42")
    finally:
        release.set()
    revision.result(5)
    assert checks == [42]
    assert result == 42
    assert run(runner, "Bank.balance") == 42


def test_root_method_installation_waits_for_rollback(runner, monkeypatch):
    entered, release, submitted = Event(), Event(), Event()

    def pause():
        entered.set()
        assert release.wait(10)

    runner.root_scope["pause"] = pause
    job = run(runner, """
        Bank: resolver #{balance: 100}
        reject: fn {this: Bank} [this.balance: 0; pause; fail 'rejected']
        submit reject #[Bank]
    """)
    bank = runner.scope["Bank"]
    owner = runner.services.roots[id(bank)]
    accept = owner.accept

    def observe_submission(key, operation):
        pending = accept(key, operation)
        submitted.set()
        return pending

    monkeypatch.setattr(owner, "accept", observe_submission)
    with ThreadPoolExecutor(1) as caller:
        try:
            assert entered.wait(5)
            install = caller.submit(run, runner, "Bank.read: fn {this: Bank} [this.balance]")
            # Also wake on an unqueued write so the regression fails without a timeout.
            install.add_done_callback(lambda _: submitted.set())
            assert submitted.wait(5)
            assert bank["balance"] == 100
            visible_during_turn = "read" in bank
        finally:
            release.set()
        installed = install.result(5)
    with pytest.raises(Failure, match="rejected"):
        job.result(5)
    assert bank.get("read") is installed
    assert not visible_during_turn
    assert run(runner, "Bank |Bank.read") == 100
    assert runner.handle_script("Bank.balance: fn {this: Bank} [0]").status == "err"
    assert bank["balance"] == 100


@pytest.mark.parametrize("operation", [
    "Combat.hp.p1: 0", "hp: Combat.hp; hp.p1: 0", "hp: Combat.hp", "Combat.players.hp",
    "hp: Combat.hp; call `hp.p1:` #[0]", "rows: Combat.players; rows.hp[< 50]: 0",
    "rows: Combat.players[.hp < 50]; rows[0].hp: 0",
    "rows: Combat.players[.hp < 50]; rows.hp[< 50]: 0",
    "snapshot: copy Combat; snapshot.hp: #{}",
    "Combat.hp: fn {} [0]", "Combat.values[0]: 9", "update Combat.hp #{p1: 0}",
    "run-with [p1: 0] Combat.hp", "with Combat.hp #{p1: 0}",
    "bad: fn {this: Combat} [hp: this.hp; hp.p1: 0]; Combat |bad",
    "bad: fn {this: Combat} [this::hp.p1: 0]; Combat |bad",
    "Combat::hp.p1: 0", "Combat.meta.resolver: false",
])
def test_owned_aliases_are_read_only(runner, operation):
    combat = run(runner, """
        Combat: resolver #{hp: #{p1: 100}, players: #[#{hp: 40}], values: #[1]}
    """)
    result = runner.handle_script(operation)
    assert result.status == "err", result.value
    assert "resolver" in result.error_message or "identity boundary" in result.error_message
    assert combat["hp"]["p1"] == 100
    assert combat["players"][0]["hp"] == 40
    assert combat["values"] == [1]


def test_selection_and_control_helpers_preserve_authority(runner):
    assert run(runner, """
        Combat: resolver #{hp: 0, players: #[#{hp: 40}, #{hp: 80}], values: #[1]}
        advance: fn {this: Combat} [
            for {i} 0 3 [when [i > 0] [this.hp: + i]]
            cond #[#[[true], [this.hp: + 10]]]
            do [loop [this.hp: + 1; fail 'done']]
            this.players.hp[< 50]: + 10
            this.values: + #[2]
        ]
        Combat |advance
        #[Combat.hp, Combat::players.hp, Combat::values]
    """) == [14, [50, 80], [1, 2]]
    assert run(runner, "#[add Combat::values #[3], Combat::values]") == [
        [1, 2, 3], [1, 2],
    ]


def test_imported_owner_clones_initial_data(runner, tmp_path):
    (tmp_path / "bank.slip").write_text("""
        state: #{balance: 10}
        Bank: resolver #{account: state}
        deposit: fn {this: Bank} [this.account.balance: + 1]
    """)
    runner.source_dir = tmp_path
    assert run(runner, """
        bank: import `file://bank.slip`
        bank.Bank |bank.deposit
        #[bank.state.balance, bank.Bank::account.balance]
    """) == [10, 11]
    assert run(runner, "bank.state.balance: 0; bank.Bank::account.balance") == 11
    assert run(runner, """
        replace-account: fn {this: bank.Bank} [this.account: #{balance: 20}]
        bank.Bank |replace-account
        bank.state.balance: 3
        #[bank.state.balance, bank.Bank.account.balance]
    """) == [3, 20]


def test_explicit_value_paths_clone_the_selected_graph(runner):
    bank = run(runner, """
        row: #{balance: 10, history: #[1]}
        Other: resolver #{n: 1}
        Bank: resolver #{rows: #[row, row], peer: Other}
        Bank
    """)
    for path in ("Bank.rows", "Bank.rows[0]", "Bank.rows[.balance > 0]", "Bank.rows.history"):
        assert "::" in runner.handle_script(path).error_message
    rows = run(runner, "Bank::rows[.balance > 0]")
    assert rows[0] is rows[1] and rows[0] is not bank["rows"][0]
    rows[0]["history"][0] = 99
    assert run(runner, "Bank::rows.history") == [[1], [1]]
    assert run(runner, "Bank::peer") is runner.scope["Other"]
    assert run(runner, "saved: Bank::rows; ~saved[0]; Bank::rows[0].balance") == 10
    assert run(runner, "row.history[0]: 7; Bank.rows[0].history[0]") == 1
    assert run(runner, "row.history") is runner.scope["row"]["history"]


@pytest.mark.parametrize("literal, field, original, edit", [
    ("[1 + 2]", "[0][2]", 2, "9"),
    ("{x}", ".parameters[0].name", "x", "'y'"),
    ("`a.b`", ".path.keys[1]", "b", "'changed'"),
])
def test_symbolic_values_are_private_on_entry_and_exit(runner, literal, field, original, edit):
    bank = run(runner, f"""
        source: {literal}
        Bank: resolver #{{item: source}}
        attach: fn {{this: Bank}} [this.other: source]
        fetch: fn {{this: Bank}} [this.item]
        Bank |attach
        Bank
    """)
    run(runner, f"source{field}: {edit}")
    assert run(runner, f"Bank.item{field}") == original
    assert run(runner, f"Bank.other{field}") == original
    for expression in ("Bank::item", "Bank |fetch"):
        saved = run(runner, f"saved: {expression}")
        assert saved is not bank["item"]
        assert run(runner, f"saved{field}: {edit}; Bank.item{field}") == original
    assert "::" in runner.handle_script("Bank.item").error_message
    assert runner.handle_script(f"Bank.item{field}: {edit}").status == "err"
    run(runner, f"""
        revise: fn {{this: Bank, reject}} [
            this.item{field}: {edit}
            if [reject] [fail `rejected`]
        ]
    """)
    private = bank["item"]
    assert "rejected" in runner.handle_script("Bank |revise true").error_message
    assert bank["item"] is private and run(runner, f"Bank.item{field}") == original
    assert run(runner, f"Bank |revise false; Bank.item{field} = {edit}")


def test_replacing_shared_return_annotations_never_grants_write_authority(runner):
    bank = run(runner, """
        shared: #{n: 1}
        first-sig: {x}
        second-sig: {y}
        first-sig.return-annotation: shared
        second-sig.return-annotation: shared
        Bank: resolver #{first: first-sig, second: second-sig}
        clear-first: fn {this: Bank} [this.first.return-annotation: none]
        clear-second: fn {this: Bank, reject} [
            this.second.return-annotation: none
            if [reject] [fail `rejected`]
        ]
        Bank
    """)
    saved = bank["first"].return_annotation
    assert bank["second"].return_annotation is saved
    run(runner, "Bank |clear-first")
    assert saved.owner is bank.owner
    assert "rejected" in runner.handle_script("Bank |clear-second true").error_message
    assert bank["second"].return_annotation is saved and saved.owner is bank.owner
    run(runner, "Bank |clear-second false")
    assert bank["second"].return_annotation is None
    runner.scope["saved"] = saved
    assert "resolver" in runner.handle_script("saved.n: 2").error_message


def test_bound_code_keeps_captures_and_edits_across_value_reads(runner):
    assert run(runner, """
        op: core-function `add`
        make: fn {} [[op 10 3]]
        Bank: resolver #{body: make}
        op: core-function `sub`
        saved: Bank::body
        before: core-execute saved (current-scope)
        saved[0][2]: 4
        #[before, core-execute saved (current-scope),
          core-execute Bank::body (current-scope)]
    """) == [13, 6, 13]


def test_transferred_code_rebinds_when_an_inserted_object_is_replaced(runner):
    from slip.slip_core import Code, Path, bind

    data = {"hp": 1}
    runner.scope["score"] = lambda row: row["hp"]
    runner.scope["block"] = bind(Code([[Path(["score"]), data]]), runner.scope)
    runner.scope["score"] = lambda row: row["hp"] + 100
    assert run(runner, "core-execute block (current-scope)") == 1
    saved = run(runner, """
        Bank: resolver #{body: block}
        apply: fn {this: Bank, code} [core-execute code (current-scope)]
        saved: Bank::body
        saved
    """)
    assert saved[0][1] is not data
    data["hp"] = 5
    assert run(runner, "core-execute saved (current-scope)") == 101
    assert run(runner, "Bank |apply block") == 105
    assert run(runner, "core-execute block (current-scope)") == 5


def test_rejected_execution_restores_original_code_capture(runner):
    assert run(runner, """
        op: core-function `add`
        make: fn {} [[op 10 3]]
        Bank: resolver #{body: make}
        op: core-function `sub`
        revise: fn {this: Bank, reject} [
            this.body[0][2]: 4
            edited: core-execute this.body (current-scope)
            if [reject] [fail `rejected` edited]
            edited
        ]
        core-execute Bank::body (current-scope)
    """) == 13
    assert run(runner, """
        outcome: do [Bank |revise true]
        #[outcome.error.code = `rejected`, outcome.error.data,
          Bank::body[0][2], core-execute Bank::body (current-scope)]
    """) == [True, 6, 3, 13]
    assert run(runner, """
        #[Bank |revise false, Bank::body[0][2],
          core-execute Bank::body (current-scope)]
    """) == [6, 4, 6]


def test_symbolic_copy_preserves_shared_children_and_cycles(runner):
    from slip.slip_core import Code

    data = {}
    code = Code([[data]])
    data["body"] = code
    runner.scope["input"] = data
    bank = run(runner, "Bank: resolver #{data: input}")
    saved = run(runner, "Bank::data")
    assert saved["body"] is not code and saved["body"] is not bank["data"]["body"]
    assert saved["body"][0][0] is saved
    assert bank["data"]["body"][0][0] is bank["data"]


def test_small_reads_updates_and_deletions_do_not_walk_the_bank(runner, monkeypatch):
    from slip import slip_resolvers

    bank = run(runner, """
        Bank: resolver #{alice: #{n: 1}, rates: #[1], unrelated: #[1, 2, 3]}
        deposit: fn {this: Bank} [this.alice.n: + 1]
        adjust: fn {this: Bank} [this.rates[0]: + 1]
        drop: fn {this: Bank, reject} [~this.alice; if [reject] [fail `rejected`]]
        Bank.quote: fn {this: Bank} [this.rates[0]]
        extend: fn {this: Bank} [this.quote: fn {this: Bank, n} [n]]
        Bank
    """)
    clone = slip_resolvers.clone_data
    iterate = slip_resolvers.PrivateList.__iter__

    def check_iteration(value):
        assert value is not bank["unrelated"]
        return iterate(value)

    def check_clone(value, memo=None):
        assert value is not bank["unrelated"]
        return clone(value, memo)

    monkeypatch.setattr(slip_resolvers.PrivateList, "__iter__", check_iteration)
    monkeypatch.setattr(slip_resolvers, "clone_data", check_clone)
    assert run(runner, "Bank |deposit; Bank::alice") == {"n": 2}
    assert run(runner, "Bank::alice.n") == 2
    assert run(runner, "Bank |adjust; Bank |Bank.quote") == 2
    assert run(runner, "Bank |extend; Bank |Bank.quote 7") == 7
    assert "rejected" in runner.handle_script("Bank |drop true").error_message
    assert run(runner, "Bank::alice.n") == 2
    run(runner, "Bank |drop false")
    assert "alice" not in bank


def test_working_references_and_deleted_keys(runner):
    row = {"balance": 100, "old": 1}
    row["self"] = row
    runner.scope["accounts"] = {"alice": row, "alias": row}
    assert run(runner, """
        Bank: resolver #{accounts: accounts}
        balance: fn {account} [account.balance]
        revise: fn {this: Bank} [
            account: this.accounts.alias
            before: account.balance
            this.accounts.alice.balance: 90
            ~this.accounts.alice.old
            this.accounts.alice.new: 4
            hidden: #[has account 'old', has account 'new', keys account]
            this.accounts.alias.old: 2
            ~this.accounts.alias.new
            #[before, balance account, account.self.balance,
              Bank.accounts.alice.balance, hidden, account.old, has account 'new',
              type-of this = `resolver`]
        ]
        Bank |revise
    """) == [100, 90, 90, 100, [False, True, ["balance", "self", "new"]], 2, False, True]
    alice = runner.scope["Bank"]["accounts"]["alice"]
    assert alice is alice["self"] and alice["balance"] == 90 and alice["old"] == 2
    assert "new" not in alice and row["balance"] == 100


def test_sparse_slots_before_structural_edit(runner, monkeypatch):
    from slip.slip_resolvers import PrivateList, PrivateDict

    bank = run(runner, """
        Bank: resolver #{rates: #[1, 2, 3], data: #{n: 0}}
        adjust: fn {this: Bank} [
            this.data.n: + 1
            this.rates[-1]: 7
            this.rates[0:2]: #[4, 5]
            #[copy this.rates, clone this.rates, this.rates = #[4, 5, 7]]
        ]
        resize: fn {this: Bank} [
            saved: this.rates
            this.rates[1]: 10
            ~this.rates[0]
            this.rates[1:1]: #[8, 9]
            saved
        ]
        Bank
    """)
    rates = bank["rates"]
    copies = []

    def copy_list(value):
        copies.append(value)
        return list.copy(value)

    monkeypatch.setattr(PrivateList, "copy", copy_list)
    monkeypatch.setattr(PrivateDict, "copy", lambda _: pytest.fail("copied mapping"))
    assert run(runner, "Bank |adjust") == [[4, 5, 7], [4, 5, 7], True]
    assert copies == []
    assert run(runner, "Bank |resize") == [10, 8, 9, 7]
    assert len(copies) == 1 and copies[0] is rates is bank["rates"]


def test_path_selection_and_copy_exclude_publication(runner, monkeypatch):
    from slip.slip_resolvers import ShadowDict

    entered, release, reading = Event(), Event(), Event()
    bank = run(runner, """
        Bank: resolver #{rows: #[#{n: 1}, #{n: 2}]}
        advance: fn {this: Bank} [this.rows.n: + 10]
        Bank
    """)
    publish = ShadowDict.publish

    def pause(view):
        publish(view)
        if view.base is bank["rows"][0]:
            entered.set()
            assert release.wait(10)

    committed_read = bank.owner.committed_read

    def observe_read():
        if entered.is_set():
            reading.set()
        return committed_read()

    monkeypatch.setattr(ShadowDict, "publish", pause)
    monkeypatch.setattr(bank.owner, "committed_read", observe_read)
    job = runner.submit(runner.scope["advance"], [bank])
    with ThreadPoolExecutor(1) as caller:
        try:
            assert entered.wait(5)
            read = caller.submit(run, runner, "Bank::rows[.n > 0]")
            assert reading.wait(5)
            assert not read.done()
        finally:
            release.set()
        assert read.result(5) == [{"n": 11}, {"n": 12}]
    assert job.result(5) == [11, 12]


@pytest.mark.parametrize("path", ["banks.balance", "banks[0:2].balance", "banks[.balance = 0].balance"])
def test_selection_holds_repeated_owner_through_projection(runner, monkeypatch, path):
    from slip import slip_core

    bank = run(runner, """
        Bank: resolver #{balance: 0}
        banks: #[Bank, Bank]
        deposit: fn {this: Bank} [this.balance: + 1]
        Bank
    """)
    publishing = Event()
    commit = bank.owner.commit
    read = slip_core.member_value
    jobs = []

    def observe_commit():
        publishing.set()
        commit()

    def start_after_first_read(value, key, *args, **kwargs):
        result = read(value, key, *args, **kwargs)
        if value is bank and key == "balance" and not jobs:
            jobs.append(runner.submit(runner.scope["deposit"], [bank]))
            assert publishing.wait(5)
            assert bank.owner.readers == 1
        return result

    monkeypatch.setattr(bank.owner, "commit", observe_commit)
    monkeypatch.setattr(slip_core, "member_value", start_after_first_read)
    assert run(runner, path) == [0, 0]
    assert jobs[0].result(5) == 1
    assert run(runner, "banks.balance") == [1, 1]


def test_predicate_keeps_nested_owner_until_projection(runner, monkeypatch):
    from slip.slip_core import Query

    bank = run(runner, """
        Bank: resolver #{balance: 0}
        rows: #[#{bank: Bank}]
        deposit: fn {this: Bank} [this.balance: + 1]
        Bank
    """)
    publishing = Event()
    commit = bank.owner.commit
    matches = Query.matches
    jobs = []

    def observe_commit():
        publishing.set()
        commit()

    def after_acceptance(*args, **kwargs):
        for hit in matches(*args, **kwargs):
            jobs.append(runner.submit(runner.scope["deposit"], [bank]))
            assert publishing.wait(5)
            assert bank.owner.readers == 1
            yield hit

    monkeypatch.setattr(bank.owner, "commit", observe_commit)
    monkeypatch.setattr(Query, "matches", after_acceptance)
    path = "rows[.bank.balance = 0].bank.balance"
    assert run(runner, path) == [0]
    assert jobs[0].result(5) == 1
    assert run(runner, path) == []


def test_computed_index_and_selected_owner_share_one_read(runner, monkeypatch):
    bank = run(runner, """
        Bank: resolver #{balance: 0}
        deposit: fn {this: Bank} [this.balance: + 1]
        rows: #[Bank, #{balance: 2}]
        Bank
    """)
    publishing = Event()
    jobs = []
    commit = bank.owner.commit

    def observe_commit():
        publishing.set()
        commit()

    def choose(index):
        jobs.append(runner.submit(runner.scope["deposit"], [bank]))
        assert publishing.wait(5)
        assert not jobs[0].done()
        return index

    monkeypatch.setattr(bank.owner, "commit", observe_commit)
    monkeypatch.setitem(runner.root_scope, "choose", choose)
    assert run(runner, "rows[(choose Bank.balance)].balance") == 0
    assert jobs[0].result(5) == 1
    assert run(runner, "rows[(Bank.balance)].balance") == 2


@pytest.mark.parametrize("receiver", ["(select-bank)", "indirect"])
def test_receiver_and_projection_share_one_committed_read(runner, monkeypatch, receiver):
    bank = run(runner, """
        Bank: resolver #{balance: 0}
        deposit: fn {this: Bank} [this.balance: + 1]
        select-bank: fn {} [before: Bank.balance; pause; Bank]
        indirect: cell {b: `Bank`} [before: b.balance; pause; b]
        Bank
    """)
    publishing = Event()
    commit = bank.owner.commit
    jobs = []

    def observe_commit():
        publishing.set()
        commit()

    def pause():
        jobs.append(runner.submit(runner.scope["deposit"], [bank]))
        assert publishing.wait(5)
        assert bank.owner.readers == 1

    monkeypatch.setattr(bank.owner, "commit", observe_commit)
    monkeypatch.setitem(runner.root_scope, "pause", pause)
    assert run(runner, receiver + ".balance") == 0
    assert jobs[0].result(5) == 1
    assert bank.owner.readers == 0


def test_nested_method_results_retain_published_identity(runner):
    saved = run(runner, """
        Bank: resolver #{n: 7}
        Bank.quote: fn {this: Bank} [this.n]
        keep: fn {x} [return x]
        direct: fn {this: Bank} [return this.quote]
        fetch: fn {this: Bank} [
            #[keep this.quote, #{op: keep this.quote}, keep this.quote.methods[0]]
        ]
        saved: Bank |fetch
        saved
    """)
    method = runner.scope["Bank"]["quote"]
    assert saved[0] is saved[1]["op"] is method is run(runner, "Bank |direct")
    assert saved[2] is method.methods[0]
    assert run(runner, "#[Bank |saved[0], Bank |saved[1].op, Bank |saved[2]]") == [7, 7, 7]


def test_computed_key_can_read_across_workers_but_not_form_a_wait_cycle(runner):
    assert run(runner, """
        Bank: resolver #{balance: 0, rows: #[7, 8]}
        Shop: resolver #{}
        index: fn {this: Shop} [Bank.balance]
        first: fn {this: Bank} [0]
        recursive: fn {this: Shop} [Bank |first]
        Bank::rows[(Shop |index)]
    """) == 7
    result = runner.handle_script("Bank::rows[(Shop |recursive)]")
    assert result.status == "err" and "Circular resolver call" in result.error_message
    assert run(runner, "Bank |first") == 0


def test_computed_key_cannot_wait_on_its_own_publication(runner):
    result = runner.handle_script("""
        Bank: resolver #{rows: #[7, 8]}
        first: fn {this: Bank} [0]
        Bank::rows[(Bank |first)]
    """)
    assert result.status == "err" and "Circular resolver call" in result.error_message
    assert run(runner, "i: Bank |first; Bank::rows[i]") == 7


def test_deleting_links_preserves_private_cycles_until_unreferenced(runner):
    row = {"n": 1}
    row["self"] = row
    runner.scope["source"] = [row, row]
    bank = run(runner, """
        Bank: resolver #{rows: source}
        drop: fn {this: Bank} [~this.rows[0]]
        Bank
    """)
    copied = run(runner, "Bank::rows")
    assert copied[0] is copied[1] is copied[0]["self"]
    copied[0]["n"] = 8
    saved = runner.scope["saved"] = bank["rows"][0]
    ref = weakref.ref(saved)
    assert saved is saved["self"] and saved["n"] == row["n"] == 1
    run(runner, "Bank |drop")
    assert bank["rows"][0] is saved
    assert "resolver" in runner.handle_script("saved.n: 2").error_message
    run(runner, "Bank |drop")
    assert "resolver" in runner.handle_script("saved.n: 3").error_message
    assert bank["rows"] == []
    del runner.scope["saved"], saved
    gc.collect()
    assert ref() is None
    assert copied[1]["n"] == 8 and row["n"] == 1


def test_slice_stores_elements_without_claiming_the_source_list(runner):
    assert run(runner, """
        Bank: resolver #{rows: #[0]}
        fill: fn {this: Bank} [
            batch: #[#{n: 4}]
            this.rows[0:1]: batch
            batch[0]: none
            this.rows[0].n: + 1
        ]
        Bank |fill
    """) == 5
    assert run(runner, "Bank::rows") == [{"n": 5}]


def test_cyclic_data_and_service_identity_across_boundaries(runner):
    data = {"values": []}
    data["values"].append(data)
    runner.scope["input"] = data
    bank = run(runner, "Bank: resolver #{data: input}; Bank")
    result = run(runner, "Bank::data")
    assert result is not bank["data"] and bank["data"] is not data
    assert result["values"][0] is result
    assert bank["data"]["values"][0] is bank["data"]
    assert run(runner, "clone Bank") is bank
    assert run(runner, "copy Bank") is bank
    assert run(runner, "identity: fn {this: Bank} [return this]; Bank |identity") is bank


def test_transaction_effects_and_failure_data_are_independent(runner):
    result = runner.handle_script("""
        Bank: resolver #{account: #{balance: 10}}
        reject: fn {this: Bank} [
            this.account.balance: 3
            emit 'attempt' this.account
            fail `rejected` this.account
        ]
        do [Bank |reject]
    """)
    assert result.status == "ok", result.error_message
    private = runner.scope["Bank"]["account"]
    assert private["balance"] == 10
    for data in (result.value["error"]["data"], result.side_effects[0]["message"]):
        assert data is not private and data["balance"] == 3


def test_guard_fallback_forwards_the_submitted_snapshot(runner):
    entered, release = Event(), Event()
    runner.root_scope["entered"] = entered.set
    runner.root_scope["wait"] = lambda: release.wait(10)
    pending = run(runner, """
        Bank: resolver #{}
        hold: fn {this: Bank} [entered; wait]
        base: fn {bank, left, right} [0]
        proxy: wrap base (fn {args, names} [
            args[1].n: + 1
            args[2].n
        ])
        proxy: fn {this: Bank, left, right |where false} [0]
        data: #{n: 4}
        submit hold #[Bank]
    """)
    try:
        assert entered.wait(5)
        job = run(runner, "submit proxy #[Bank, data, data]")
        run(runner, "data.n: 20")
    finally:
        release.set()
    pending.result(5)
    assert job.result(5) == 5
    assert runner.scope["data"] == {"n": 20}


def test_queued_arguments_and_results_are_independent_values(runner):
    entered, release = Event(), Event()
    runner.root_scope["entered"] = entered.set
    runner.root_scope["wait"] = lambda: release.wait(10)
    pending = run(runner, """
        Bank: resolver #{}
        hold: fn {this: Bank} [entered; wait]
        save: fn {this: Bank, left, right} [
            left.n: + 1
            this.data: right
            this.data
        ]
        data: #{n: 4}
        submit hold #[Bank]
    """)
    try:
        assert entered.wait(5)
        job = run(runner, "submit save #[Bank, data, data]")
        run(runner, "data.n: 20")
    finally:
        release.set()
    pending.result(5)
    result = job.result(5)
    assert result == {"n": 5}
    result["n"] = 0
    assert run(runner, "#[data.n, Bank::data.n]") == [20, 5]
    assert run(runner, """
        read-data: fn {this: Bank} [this.data]
        hp: Bank |read-data
        hp.n: 0
        Bank::data.n
    """) == 5


def test_idle_progress_committed_reads_queue_and_discard(runner):
    entered, release = Event(), Event()

    def hold():
        entered.set()
        assert release.wait(10)

    runner.root_scope["hold"] = hold
    job = run(runner, """
        Bank: resolver #{accounts: #{alice: 100}, rows: #[1, 2, 3]}
        Other: resolver #{balance: 1}
        saved: Bank::accounts
        before: saved.alice
        reject: fn {this: Bank} [
            this.accounts.alice: 2
            ~this.rows[1]
            this.extra: 1
            hold
            fail 'rejected'
        ]
        submit reject #[Bank]
    """)
    try:
        assert entered.wait(5)
        first, second = run(runner, """
            withdraw: fn {this: Bank, n} [
                next: this.accounts.alice - n
                if [next < 20] [fail 'insufficient']
                this.accounts.alice: next
            ]
            withdraw: fn {this: Other, n} [this.balance: - n]
            #[submit withdraw #[Bank, 70], submit withdraw #[Bank, 15]]
        """)
        assert not first.done() and not second.done()
        assert run(runner, "#[before, saved.alice, Bank::accounts.alice, Bank::rows, Other |withdraw 1]") == [
            100, 100, 100, [1, 2, 3], 0,
        ]
    finally:
        release.set()
    with pytest.raises(Failure, match="rejected"):
        job.result(5)
    assert first.result(5) == 30
    with pytest.raises(Failure, match="insufficient"):
        second.result(5)
    assert run(runner, "#[saved.alice, Bank::accounts.alice, Bank::rows, has Bank 'extra']") == [
        100, 30, [1, 2, 3], False,
    ]


def test_shop_retains_turn_and_bank_commit_survives(runner):
    entered, release = Event(), Event()

    def hold():
        entered.set()
        assert release.wait(10)

    runner.root_scope["hold"] = hold
    purchase = run(runner, """
        Bank: resolver #{balance: 100}
        Shop: resolver #{sold: 0}
        charge: fn {this: Bank} [hold; this.balance: - 10]
        buy: fn {this: Shop} [this.sold: + 1; Bank |charge; fail 'delivery']
        stock: fn {this: Shop} [this.sold]
        submit buy #[Shop]
    """)
    try:
        assert entered.wait(5)
        stock = run(runner, "submit stock #[Shop]")
        assert not stock.done()
        assert run(runner, "Shop::sold") == 0
    finally:
        release.set()
    with pytest.raises(Failure, match="delivery"):
        purchase.result(5)
    assert stock.result(5) == 0
    assert run(runner, """
        reject: fn {this: Bank} [this.balance: 0; fail 'no']
        advance: fn {this: Shop} [do [Bank |reject]; this.sold: + 1]
        Shop |advance
        #[Shop.sold, Bank.balance]
    """) == [1, 90]


def test_lost_success_and_rejection_reuse_uuid(runner, monkeypatch):
    ids, calls = [], []
    runner.root_scope["note"] = calls.append
    accept = Owner.accept

    def lose_reply(owner, key, body):
        job = accept(owner, key, body)
        ids.append(key)
        if ids.count(key) == 1:
            job.exception(timeout=5)
            raise ConnectionError("lost reply")
        return job

    monkeypatch.setattr(Owner, "accept", lose_reply)
    results = run(runner, """
        Bank: resolver #{balance: 20}
        debit: fn {this: Bank} [
            note this.balance
            if [this.balance < 10] [fail 'empty']
            this.balance: - 10
        ]
        #[Bank |debit, Bank |debit, (do [Bank |debit])]
    """)
    assert results[:2] == [10, 0]
    assert results[2]["error"]["message"] == "empty"
    assert calls == [20, 10, 0]
    assert ids[::2] == ids[1::2] and len(set(ids)) == 3
    assert all(isinstance(key, UUID) for key in ids)
    assert not runner.scope["Bank"].owner.requests


def test_completed_requests_release_records_while_jobs_remain_usable(runner):
    bank = run(runner, """
        Bank: resolver #{n: 0}
        increase: fn {this: Bank} [this.n: + 1]
        Bank
    """)
    jobs = [runner.submit(runner.scope["increase"], [bank]) for _ in range(100)]
    # A barrier behind the jobs also waits for their completion callbacks.
    bank.owner.queue.submit(lambda: None).result(5)
    assert not bank.owner.requests
    assert [job.result(5) for job in jobs] == list(range(1, 101))


def test_exhausted_delivery_releases_accepted_job(runner, monkeypatch):
    bank = run(runner, "Bank: resolver #{n: 0}; Bank")
    owner = bank.owner
    accept = owner.accept
    release = Event()
    jobs = []

    def lose_reply(key, operation):
        jobs.append(accept(key, operation))
        raise TimeoutError("lost reply")

    monkeypatch.setattr(owner, "accept", lose_reply)
    runner.root_scope["pause"] = lambda: release.wait(10)
    run(runner, "increase: fn {this: Bank} [pause; this.n: + 1]")
    try:
        with pytest.raises(TimeoutError, match="lost reply"):
            runner.submit(runner.scope["increase"], [bank])
        assert len(jobs) == 3 and len(set(jobs)) == 1
    finally:
        release.set()
    owner.queue.submit(lambda: None).result(5)
    assert bank["n"] == 1
    assert not owner.requests


def test_duplicate_while_running_and_shutdown(shutdown_runner):
    runner = shutdown_runner
    entered, release = Event(), Event()
    runner.root_scope["entered"] = entered.set
    runner.root_scope["wait"] = lambda: release.wait(10)
    job = run(runner, """
        Bank: resolver #{n: 0}
        increase: fn {this: Bank} [entered; wait; this.n: + 1]
        submit increase #[Bank]
    """)
    try:
        assert entered.wait(5)
        owner = runner.services.roots[id(runner.scope["Bank"])]
        assert owner.accept(next(iter(owner.requests)), pytest.fail) is job
        pending = run(runner, "submit increase #[Bank]")
        assert pending.cancel()
        assert list(owner.requests.values()) == [job]
    finally:
        release.set()
    runner.close()
    assert job.result() == 1
    assert runner.scope["Bank"]["n"] == 1
    with pytest.raises(RuntimeError, match="closed"):
        runner.submit(runner.scope["increase"], [runner.scope["Bank"]])


def test_host_job_and_guarded_api_read_wait_for_rollback():
    started, release = Event(), Event()

    def pause():
        started.set()
        assert release.wait(10)

    with ScriptRunner() as runner:
        runner.root_scope["pause"] = pause
        bank = run(runner, """
            Bank: resolver #{cash: 50}
            provisional: fn {this: Bank} [this.cash: 0; pause; fail 'cancelled']
            ready: fn {this: Bank, amount} [false]
            ready: fn {this: Bank, amount |where this.cash >= amount} [true]
            Bank
        """)
        job = runner.submit("provisional", [bank])
        try:
            assert started.wait(5)
            assert run(runner, "Bank::cash") == 50
            assert not run(runner, "pending: submit ready #[Bank, 10]; job-done pending")
            assert runner.handle_script("job-result pending").status == "err"
        finally:
            release.set()
        with pytest.raises(Failure, match="cancelled"):
            job.result(5)
        assert run(runner, "Bank |ready 10; job-result pending") is True


def test_cross_owner_writes_and_wait_cycles_fail_without_leaking_authority(runner):
    run(runner, """
        B: resolver #{n: 1}
        A: resolver #{other: B, n: 0}
        trespass: fn {this: A} [this.other.n: 0]
        start: fn {this: A} [this.n: 3; B |back]
        back: fn {this: B} [this.n: 4; A |start]
    """)
    assert "resolver" in runner.handle_script("A |trespass").error_message
    with pytest.raises(RuntimeError, match="Circular resolver call"):
        run(runner, "submit start #[A]").result(5)
    assert run(runner, "#[A.n, B.n]") == [0, 1]
    assert runner.handle_script("this.n: 7").status == "err"


def test_new_references_and_runtime_errors(runner):
    run(runner, """
        data: #{amount: 10}
        Bank: resolver #{}
        attach: fn {this: Bank, account} [this.account: account]
        Bank |attach data
    """)
    assert run(runner, "data.amount: 0; Bank::account.amount") == 10
    assert run(runner, "Other: resolver #{alias: data}; Other::alias.amount") == 0
    error = runner.handle_script("""
        bad: fn {this: Bank} [this.account.amount: 0; div 1 0]
        Bank |bad
    """)
    assert "division by zero" in error.error_message
    assert run(runner, "#[data.amount, Bank::account.amount]") == [0, 10]
