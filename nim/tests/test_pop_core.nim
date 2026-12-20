import std/[algorithm, asyncdispatch, json, os, strutils, tables, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

suite "source order, prepared operations and native values":
  setup:
    let vm = newEvaluator(parser, backgroundIO = false)
    let frame = vm.scope
    let add = scopeGet(frame, "core-add")
    let sub = scopeGet(frame, "core-sub")
    template bound(text: string): CodeRef = bindCode(parseCode(parser, text), frame)
  teardown:
    vm.close()

  test "test_source_order_and_grouping":
    let code = bound("10 + 5 * 2")
    var working = reversed(code.prepared.expressions[0])
    check evaluate(working, frame).intVal == 30
    check working.len == 0 and code.prepared.expressions[0].len == 5
    check vm.run("10 + (5 * 2)").intVal == 20

  test "test_direct_function_identity_and_reusable_lists":
    let fn = vm.run("fn {x} [x + 1]")
    let saved = fn.funcVal.code.prepared
    check saved.expressions[0][1].pipeVal[].funcVal == add.funcVal
    check saved.expressions[0][0].kind in {vkReference,vkGet}
    for x in [10,20]: check invoke(fn, [intValue(x)], frame).intVal == x+1
    check fn.funcVal.code.prepared == saved and saved.expressions[0].len == 3

  test "test_definition_order_and_pipe_capture":
    check toJson(vm.run("f: fn {x} [x + 1]; /+: |core-sub; g: fn {x} [x + 1]; #[f 10, g 10]")) == %[11,9]
    bindLocal(frame, "target", add)
    discard vm.run("op: |target")
    bindLocal(frame, "target", sub)
    check vm.run("10 op 3").intVal == 13

  test "test_callable_parameters_and_local_shadowing":
    let mul = scopeGet(frame, "core-mul")
    for name in ["operation","local"]: bindLocal(frame, name, mul)
    let fn = vm.run("fn {operation, value} [operation value 2]")
    check invoke(fn, [add,intValue(10)], frame).intVal == 12
    check invoke(fn, [sub,intValue(10)], frame).intVal == 8
    let shadow = vm.run("fn {value} [local: value; local + 1]")
    check invoke(shadow, [intValue(10)], frame).intVal == 11
    check scopeGet(frame, "local").funcVal == mul.funcVal

  test "test_forward_names_and_closures":
    let fn = vm.run("fn {value} [later value 2]")
    bindLocal(frame, "later", add)
    check invoke(fn, [intValue(10)], frame).intVal == 12
    bindLocal(frame, "later", sub)
    check invoke(fn, [intValue(10)], frame).intVal == 8
    let make = vm.run("fn {n} [fn {x} [x + n]]")
    check invoke(invoke(make, [intValue(10)], frame), [intValue(7)], frame).intVal == 17

  test "test_binding_does_not_read_host_members_and_live_replacement":
    var reads: seq[string]
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue =
      reads.add(key.strVal)
      intValue(10)
    bindLocal(frame, "obj", opaqueValue(host))
    let fn = vm.run("fn {} [obj.hp + 1]")
    check reads.len == 0
    check invoke(fn, [], frame).intVal == 11 and reads == @["hp"]
    bindLocal(frame, "obj", fromJson(%*{"hp":20}))
    check invoke(fn, [], frame).intVal == 21 and reads.len == 1

  test "test_callable_arguments_are_non_greedy_and_nested_calls_are_explicit":
    var calls = 0
    bindLocal(frame, "tick", nativeFunction("tick", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc calls
        intValue(7)))
    bindLocal(frame, "select", nativeFunction("select", 2, 2,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        listValue(args)))
    let code = bound("select add (tick)")
    check calls == 0
    let items = execute(code, frame).listVal.items
    check items[0].funcVal == add.funcVal and items[1].intVal == 7 and calls == 1

  test "test_grouping_a_pipe_does_not_supply_a_left_input":
    discard vm.run("identity: fn {x} [return x]")
    try:
      discard vm.run("identity (|add)")
      fail()
    except SlipTypeError as e: check "left input" in e.msg

  test "test_bare_return_exits_with_none":
    check invoke(vm.run("fn {} [return; 99]"), [], frame).kind == vkNone

  test "test_quoted_paths_are_late_bound_data":
    bindLocal(frame, "target", add)
    let fn = vm.run("args: #[10,3]; fn {} [call `target` args]")
    check invoke(fn, [], frame).intVal == 13
    bindLocal(frame, "target", sub)
    check invoke(fn, [], frame).intVal == 7

  test "test_assignment_keeps_data_identity_and_paths_use_native_protocols":
    let original = fromJson(%*{"hp":10})
    bindLocal(frame, "original", original)
    check vm.run("alias: original").dictVal == original.dictVal
    check scopeGet(frame, "alias").dictVal == original.dictVal
    check vm.run("alias.hp: 20").intVal == 20 and toJson(original) == %*{"hp":20}
    discard vm.run("~alias.hp")
    check original.dictVal.entries.len == 0

  test "test_pluck_filter_update_retains_original_targets":
    let players = fromJson(%*[{"hp":120},{"hp":45}])
    bindLocal(frame, "players", players)
    check toJson(vm.run("players.hp")) == %[120,45]
    check toJson(vm.run("players[.hp < 50].hp: * 2")) == %[90]
    check toJson(players) == %*[{"hp":120},{"hp":90}]

  test "test_query_bare_names_are_lexical_and_reads_are_once":
    let players = fromJson(%*[{"hp":45,"limit":0},{"hp":120,"limit":200}])
    bindLocal(frame, "players", players)
    let selected = vm.run("limit: 50; players[.hp < limit]").listVal
    check selected.items.len == 1 and selected.items[0].dictVal == players.listVal.items[0].dictVal

  test "test_dispatch_specificity_guards_and_generic_capture":
    check toJson(vm.run("""
      Character: scope #{}; Player: create Character []; instance: create Player []
      describe: fn {x: Player} ['player']
      describe: fn {x: Character} ['character']
      describe: fn {x} ['other']
      captured: fn {x} [describe x]; #[describe instance, describe 123]
    """)) == %["player","other"]
    let original = scopeGet(frame, "describe").funcVal
    check vm.run("describe: fn {x: Player} ['special'] |where [x.special]; instance.special: true; captured instance").strVal == "special"
    check scopeGet(frame, "describe").funcVal == original
    check vm.run("instance.special: false; captured instance").strVal == "player"

  test "test_dispatch_exact_arity_and_id_refinement":
    check toJson(vm.run("""
      choose: fn {x: `string`} ['exact']
      choose: fn {x: `string`, rest...} ['rest']
      choose: fn {x: `id`} ['id']
      #[choose 'hello', choose 'hello' 1 2, choose 'id:player']
    """)) == %["exact","rest","id"]
    try:
      discard vm.run("choose 10")
      fail()
    except SlipTypeError as e: check "No matching method" in e.msg

  test "test_native_scopes_keep_definition_and_caller_links":
    let caller = newScopeRef(frame)
    bindLocal(caller, "value", intValue(20))
    let scope = invoke(vm.run("fn {} [current-scope]"), [], caller).scopeVal
    check metaGet(scope.meta, "parent").scopeVal == frame
    check metaGet(scope.meta, "caller").scopeVal == caller

  test "test_lazy_controls_early_return_and_outcomes":
    check vm.run("f: fn {} [do [if [true] [return 7] [missing]]; 99]; f").intVal == 7
    let outcome = toJson(vm.run("do [emit 'audit' #{n: 1}; 10 / 0]"))
    check outcome["status"] == %"`err`" and outcome["error"]["kind"] == %"`runtime`"
    check outcome["effects"] == %*[{"topics":["audit"],"message":{"n":1}}]

  test "test_short_circuit_skips_grouped_rhs":
    check not vm.run("false and (missing)").boolVal
    check vm.run("true or (missing)").boolVal
    check vm.run("true and 7").intVal == 7

  test "test_code_stays_symbolic_and_run_is_sandboxed":
    let code = parseCode(parser, "x: 10; x + 2")
    bindLocal(frame, "code", codeValue(code))
    check vm.run("run code").intVal == 12
    check not scopeHas(frame, "x") and code.nodes[0].items[0].kind == vkPath
    let target = scopeRefValue(newScopeRef(frame))
    bindLocal(frame, "target", target)
    check vm.run("run-with code target").intVal == 12
    check target.scopeVal.localGet("x").intVal == 10
    code.nodes[^1].items[^1] = intValue(3)
    check vm.run("run code").intVal == 13

  test "test_async_functions_rejected_but_stored_coroutines_remain_data":
    proc native(): Future[int] {.async.} = return 7
    static: doAssert not compiles(invoke(native, [], newScopeRef()))
    let pending = newFuture[int]()
    bindLocal(frame, "stored", opaqueValue(pending))
    check vm.run("stored").opaqueVal == pending and not pending.finished
    pending.complete(7)
    check pending.read == 7

  test "test_delete_retains_empty_ancestor_identity_regardless_of_name":
    for name in ["Root","root"]:
      let child = scopeValue()
      let parent = scopeValue()
      bindLocal(child.scopeVal, "leaf", intValue(7))
      bindLocal(parent.scopeVal, "child", child)
      bindLocal(frame, name, parent)
      check vm.run("~" & name & ".child.leaf").intVal == 7
      check frame.localGet(name).scopeVal == parent.scopeVal
      check parent.scopeVal.localGet("child").scopeVal == child.scopeVal
      check child.scopeVal.bindings.len == 0

  test "test_delete_metadata_executes_once_without_pruning_ancestors":
    let child = scopeValue()
    let parent = scopeValue()
    bindLocal(child.scopeVal, "leaf", intValue(7))
    bindLocal(parent.scopeVal, "child", child)
    bindLocal(frame, "Root", parent)
    check vm.run("note: fn {} [emit 'note' 1]; ~Root.child.leaf#(note: note)").intVal == 7
    check parent.scopeVal.localGet("child").scopeVal == child.scopeVal and vm.effects.len == 1

  test "test_query_delete_metadata_executes_once_for_all_original_targets":
    let rows = fromJson(%*[{"leaf":1},{"leaf":2}])
    bindLocal(frame, "rows", rows)
    check vm.run("note: fn {} [emit 'note' 1]; ~rows.leaf#(note: note)").intVal == 1
    check toJson(rows) == %*[{},{}] and vm.effects.len == 1
