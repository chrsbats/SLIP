{.define: slipTraceWork.}
import std/[json, os, strutils, tables, unittest]
import slip_nim
import slip_nim/library

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

suite "binding, source ownership and execution work":
  setup:
    let vm = newEvaluator(parser, backgroundIO = false)
    let frame = vm.scope
    let add = scopeGet(vm.root, "core-add")
    let sub = scopeGet(vm.root, "core-sub")
    template bound(source: string): CodeRef = bindCode(parseCode(parser, source), frame)
    template call(name: string; args: varargs[SlipValue]): SlipValue =
      invoke(scopeGet(frame, name), args, frame)
  teardown:
    vm.close()

  test "test_accessors_observe_current_namespace_and_replacement_objects":
    let sum = parseCode(parser, "total + i")
    let weight = parseCode(parser, "total + obj.stats.weight")
    for prepared in [false,true]:
      let total = if prepared: bindCode(sum, frame) else: sum
      let load = if prepared: bindCode(weight, frame) else: weight
      let other = newScopeRef(vm.root)
      for (target,a,b) in [(frame,1,2),(frame,10,20),(other,7,8)]:
        bindLocal(target, "total", intValue(a))
        bindLocal(target, "i", intValue(b))
        check execute(total, target).intVal == a+b
      let obj = fromJson(%*{"stats":{"weight":4}})
      bindLocal(frame, "obj", obj)
      check execute(load, frame).intVal == 14
      dictSet(metaGet(obj.dictVal,"stats").dictVal, stringValue("weight"), intValue(6))
      check execute(load, frame).intVal == 16
      bindLocal(frame, "obj", fromJson(%*{"stats":{"weight":9}}))
      check execute(load, frame).intVal == 19

  test "test_resolved_operator_captures_callable_while_symbolic_follows_name":
    let raw = parseCode(parser, "a + b * c - 1")
    let saved = bindCode(raw, frame)
    for i, name in ["a","b","c"]: bindLocal(frame, name, intValue([10,5,2][i]))
    bindLocal(frame, "+", pipeValue(sub))
    check saved.prepared.expressions[0][1].pipeVal[].funcVal == add.funcVal
    check execute(saved, frame).intVal == 29 and execute(raw, frame).intVal == 9

  test "test_operands_are_read_once_in_left_to_right_order":
    var reads: seq[string]
    proc operand(name: string; n: int): SlipValue =
      getterValue(proc(caller: ScopeRef): SlipValue =
        reads.add(name)
        intValue(n))
    for i, name in ["a","b","c"]: bindLocal(frame, name, operand(name,[10,5,2][i]))
    let raw = parseCode(parser, "a + b * c - 1")
    for code in [raw, bindCode(raw, frame)]:
      check execute(code, frame).intVal == 29 and reads == @["a","b","c"]
      reads.setLen(0)

  test "test_multiline_call_source_retains_statement_boundaries":
    let original = parseCode(parser, """
      choose: fn {x} [
        if [x > 1] [y: x + 1; y * 2] [y: 0; y]
      ]
      #[choose 2, choose 0]
    """)
    let rendered = formatSource(codeValue(original))
    check "    " in rendered and "fn {x} [\n" in rendered
    let restored = parseCode(parser, rendered).rows[0].items[0].codeVal
    check codeEqual(original, restored, true)
    check toJson(execute(restored, frame)) == %[6,0]

  test "test_printing_bound_code_inspects_symbols_without_execution":
    bindLocal(frame, "probe", functionValue(FunctionRef(meta: DictRef())))
    let code = bound("probe; 2 + 3")
    check code.prepared != nil
    let restored = parseCode(parser, formatSource(codeValue(code))).rows[0].items[0].codeVal
    check codeEqual(code.symbols, restored, true)

  test "test_printer_rejects_runtime_objects_without_a_source_literal":
    try:
      discard formatSource(opaqueValue(new(RootObj)))
      fail()
    except ValueError as e: check "source" in e.msg

  test "test_dynamic_binders_reuse_lists_and_keep_captured_fallbacks":
    discard vm.run("""
      target: core-function `core-add`
      probe: fn {vars, data} [
        foreach vars data [if [true] [none]]
        target 10 3
      ]
    """)
    let fn = scopeGet(frame,"probe").funcVal.methods[0]
    let saved = fn.code.prepared
    work = Work()
    for (key,items,expected) in [("target",listValue(@[sub]),7),("other",listValue(@[sub]),13),
                                 ("target",listValue(),13)]:
      let sig = sigValue(SigRef(params: @[SigParam(name:key)]))
      check call("probe",sig,items).intVal == expected and fn.code.prepared == saved
    check work.preparedRows == 0

  test "test_unused_path_options_never_inspect_host_functions":
    bindLocal(frame, "note", functionValue(FunctionRef(meta: DictRef())))
    bindLocal(frame, "tag", nativeFunction("tag", 0, 0,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(1)))
    bindLocal(frame, "obj", fromJson(%*{"x":2}))
    for i, source in ["tag#(key: note)","obj.x#(key: note)","obj.x#(key: note): 3"]:
      work = Work()
      let code = bound(source)
      check work.preparedRows == 1 and execute(code, frame).intVal == i+1

  test "test_grouped_path_base_is_live_bound_once_and_read_once":
    var reads = 0
    var current = fromJson(%*{"n":3})
    bindLocal(frame, "current-value", nativeFunction("current-value", 0, 0,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc reads
        current))
    let code = bound("(current-value).n")
    work = Work()
    check reads == 0 and execute(code, frame).intVal == 3
    current = fromJson(%*{"n":7})
    check execute(code, frame).intVal == 7 and reads == 2 and work.preparedRows == 0

  test "test_destructuring_reads_rhs_once_and_keeps_value_identity":
    var reads = 0
    let child = fromJson(%*{"n":1})
    bindLocal(frame, "values", nativeFunction("values", 0, 0,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc reads
        listValue(@[child,intValue(7)])))
    check vm.run("[a, b]: values; b").intVal == 7
    check scopeGet(frame,"a").dictVal == child.dictVal and reads == 1

  test "test_stream_elements_are_live_ordered_and_bound_once":
    var calls: seq[int]
    bindLocal(vm.root, "sample", nativeFunction("sample", 1, 1,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add(args[0].intVal)
        args[0]))
    discard vm.run("encode: fn {x} [u8#[sample x, sample (x + 1)]]")
    let fn = scopeGet(frame, "encode").funcVal.methods[0]
    let saved = fn.code.prepared
    check calls.len == 0 and saved.expressions[0][0].kind == vkGet
    work = Work()
    for (n, text) in [(65,"AB"),(67,"CD")]:
      let bytes = call("encode", intValue(n))
      check bytes.kind == vkBytes and bytes.strVal == text
    check calls == @[65,66,67,68] and fn.code.prepared == saved and work.preparedRows == 0

  test "test_scope_lookup_and_local_deletion_preserve_the_parent":
    let child = newScopeRef(frame)
    bindLocal(frame, "a", intValue(1))
    bindLocal(child, "a", intValue(2))
    var fallback = intValue(9)
    check scopeGet(child,"a").intVal == 2 and lookup(child,"missing",fallback) == nil and fallback.intVal == 9
    discard remove(scopeRefValue(child), stringValue("a"), child)
    check scopeGet(child,"a").intVal == 1
    expect KeyError: discard remove(scopeRefValue(child), stringValue("a"), child)
    check scopeGet(frame,"a").intVal == 1
    bindLocal(frame, "a", intValue(3))
    check scopeGet(child,"a").intVal == 3

  test "test_live_member_operator_is_read_once_per_iteration":
    var reads = 0
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue =
      doAssert key.strVal == "operation"
      inc reads
      pipeValue(add)
    bindLocal(vm.root,"host",opaqueValue(host))
    check vm.run("total: 0; foreach {value} #[1, 2, 3] [total: total |host.operation value]; total").intVal == 6
    check reads == 3

  test "test_dict_overload_checks_mapping_once_and_excludes_scopes":
    discard vm.run("pick: fn {v: dict} ['dict']; pick: fn {v} ['fallback']")
    for i, value in [%*{},%*{"meta":{"headers":{}}},%*{"meta":{"parent":nil}},%*{"__slip__":{"type":"scope"}}]:
      bindLocal(vm.root,"obj",fromJson(value))
      check vm.run("pick obj").strVal == (if i < 2: "dict" else: "fallback")

  test "test_run_inherits_missing_context_from_root_but_run_with_does_not":
    let imports = fromJson(%["module"])
    dictSet(vm.root.meta, stringValue("source_dir"), stringValue("root"))
    dictSet(vm.root.meta, stringValue("imports"), imports)
    dictSet(frame.meta, stringValue("source_dir"), noneValue())
    frame.meta.entries.del(keyOf(stringValue("imports")))
    let here = nativeFunction("here", 0, 0,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue = scopeRefValue(caller))
    let code = codeValue(newCode(@[@[here]]))
    let sandbox = call("run", code).scopeVal
    let overlay = call("run-with", code, dictValue()).scopeVal
    check sandbox.parent == vm.root and overlay.parent == frame
    for child in [sandbox, overlay]:
      check dictGet(child.meta, stringValue("source_dir")).kind == vkNone
    check metaGet(sandbox.meta, "imports").listVal == imports.listVal
    check not dictHas(overlay.meta, stringValue("imports"))
    dictSet(frame.meta, stringValue("source_dir"), stringValue("child"))
    dictSet(frame.meta, stringValue("imports"), listValue())
    for child in [call("run", code).scopeVal, call("run-with", code, dictValue()).scopeVal]:
      check metaGet(child.meta, "source_dir").strVal == "child"
      check metaGet(child.meta, "imports").listVal.items.len == 0

  test "test_call_frame_takes_imports_from_caller_not_definition":
    let caller = newScopeRef()
    for owner in [frame, caller]:
      dictSet(owner.meta, stringValue("source_dir"), stringValue(if owner == frame: "module" else: "script"))
      dictSet(owner.meta, stringValue("imports"), fromJson(%[if owner == frame: "original" else: "current"]))
    let child = newScopeRef(frame, caller)
    check metaGet(child.meta, "source_dir").strVal == "module"
    check metaGet(child.meta, "imports").listVal == metaGet(caller.meta, "imports").listVal
    caller.meta.entries.del(keyOf(stringValue("imports")))
    check metaGet(newScopeRef(frame, caller).meta, "imports").kind == vkNone
    check toJson(metaGet(newScopeRef(frame).meta, "imports")) == %["original"]

  test "test_nested_run_with_retains_the_original_lexical_scope":
    check toJson(vm.run("""
      here: current-scope
      first: scope #{}
      second: scope #{}
      observed: run-with [
        a: 1
        run-with [b: 2; emit 'nested' b; current-scope] second
      ] first
      observed.c: 3
      #[observed = here, first.a, second.b, c]
    """)) == %*[true,1,2,3]
    check not dictHas(scopeGet(frame, "first").dictVal, stringValue("b"))
    check not dictHas(scopeGet(frame, "second").dictVal, stringValue("a"))
    check toJson(listValue(vm.effects)) == %*[{"topics":["nested"],"message":2}]

  test "test_stable_function_scopes_keep_direct_callable_references":
    discard vm.run("stable: fn {x} [core-add x 1]")
    check scopeGet(frame, "stable").funcVal.methods[0].code.prepared.expressions[0][0].funcVal == add.funcVal

  test "test_equal_native_callables_keep_identity_specific_argument_readers":
    bindLocal(frame, "scoped", nativeFunction("same", 1, 1,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        doAssert caller == frame
        args[0]))
    bindLocal(frame, "plain", nativeFunction("same", 1, 1,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue = args[0]))
    bindLocal(frame, "zero", nativeFunction("same", 0, 0,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(3)))
    check toJson(vm.run("#[scoped 1, plain 2, zero]")) == %[1,2,3]

  test "test_shadowed_pipe_argument_retains_native_callable_identity":
    check vm.run("""
      op: |core-add
      probe: fn {vars} [
        foreach vars #[core-function `core-sub`] [none]
        frame: current-scope
        return frame.op
      ]
      probe {op}
    """).funcVal == sub.funcVal

  test "test_addition_aliases_retain_one_native_callable":
    for scope in [libraryScope(parser), vm.root]:
      let fn = scopeGet(scope, "core-add").funcVal
      check scopeGet(scope, "add").funcVal == fn and scopeGet(scope, "+").pipeVal[].funcVal == fn

  test "test_lexical_lookup_keeps_string_keys_through_prototypes_and_misses":
    let prototype = newScopeRef()
    bindLocal(prototype, "op", add)
    let middle = markScope(dictValue())
    dictSet(middle.scopeMetadata, stringValue("parent"), scopeRefValue(prototype))
    dictSet(frame.meta, stringValue("parent"), middle)
    let captured = bound("op 5 1")
    let late = bound("late")
    bindLocal(prototype, "op", sub)
    bindLocal(prototype, "late", intValue(7))
    check execute(captured, frame).intVal == 6
    check execute(late, frame).intVal == 7 and scopeGet(frame, keyName(pathValue("late"))).intVal == 7

  test "test_lexical_miss_reads_the_frame_parent_once_and_keeps_it_live":
    let base = markScope(fromJson(%*{"value":7}))
    bindLocal(frame, "Base", base)
    dictSet(frame.meta, stringValue("parent"), markScope(fromJson(%*{"value":5})))
    let code = bound("value")
    check execute(code, frame).intVal == 5
    dictSet(frame.meta, stringValue("parent"), stringValue("Base"))
    check execute(code, frame).intVal == 7
    dictSet(frame.meta, stringValue("parent"), stringValue("New"))
    let late = bound("value")
    dictSet(scopeGet(frame, "New").dictVal, stringValue("value"), intValue(9))
    check execute(late, frame).intVal == 9

  test "test_prepared_calls_need_no_context_discovery_or_signature_table":
    let owner = nativeFunction("owner", 1, 1,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        listValue(@[args[0],scopeRefValue(caller)]))
    bindLocal(frame, "owner", owner)
    bindLocal(frame, "take", lazyFunction("take",
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue = stack.pop()))
    var programs: seq[CodeRef]
    for text in ["add 5 1","5 + 1","5 |add 1","i: i + 1","owner (add 5 1)",
                 "6 |owner","take 6","if true [add 5 1] [missing]"]:
      programs.add(bindCode(parseCode(parser, text), frame, @["i"]))
    check programs[0].prepared.expressions[0][0].funcVal == add.funcVal
    check programs[1].prepared.expressions[0][1].pipeVal[].funcVal == add.funcVal
    check programs[4].prepared.expressions[0][0].funcVal == owner.funcVal
    work = Work()
    for _ in 0..1:
      let caller = newScopeRef(frame)
      bindLocal(caller, "i", intValue(5))
      for i, code in programs:
        let value = execute(code, caller)
        if i in [4,5]:
          check value.listVal.items[0].intVal == 6 and value.listVal.items[1].scopeVal == caller
        else: check value.intVal == 6
      check scopeGet(caller, "i").intVal == 6
    check work.preparedRows == 0

  test "test_ordinary_calls_only_look_ahead_for_operand_boundaries":
    for i, source in ["add 5 1", "5 + 1"]:
      let code = bound(source)
      work = Work()
      check execute(code, frame).intVal == 6
      check work.operandChecks == 2-i and work.dynamicReads == 0

  test "test_unexposed_blocks_share_preparation_across_native_and_authored_calls":
    discard vm.run("""
      relay: fn {code} [return code]
      make: fn {} [relay [4 + 5]]
      sandbox: fn {} [run [4 + 5]]
      targeted: fn {obj} [run-with [x + 5] obj]
      closure: fn {n} [fn {x} [n + x]]
      work: fn {items} [
        n: 0
        foreach {x} items [n: + x]
        while [n < 5] [n: + 1]
        when [n = 5] [n: + 1]
        for {i} 0 3 [n: + i]
        outcome: do [n]
        outcome.value
      ]
    """)
    work = Work()
    let a = call("make").codeVal
    let b = call("make").codeVal
    check a != b and a.prepared == b.prepared and a.prepared != nil
    check execute(a, frame).intVal == 9 and execute(b, frame).intVal == 9
    check call("sandbox").intVal == 9
    check call("targeted", fromJson(%*{"x":4})).intVal == 9
    check invoke(call("closure", intValue(4)), [intValue(5)], frame).intVal == 9
    check call("work", fromJson(%[1,2])).intVal == 9
    check work.copiedRows == 0

  test "test_slip_conditionals_reuse_captured_blocks_with_caller_effects":
    discard vm.run("""
      operation: core-function `core-add`
      probe: fn {x} [
        result: 0
        when [true] [result: operation x 3; emit 'when' result]
        cond #[#[[true], [result: operation result 1; emit 'cond' result]]]
        result
      ]
      operation: core-function `core-sub`
    """)
    work = Work()
    check call("probe", intValue(10)).intVal == 14 and call("probe", intValue(20)).intVal == 24
    check work.preparedRows == 0
    check toJson(listValue(vm.effects)) == %*[
      {"topics":["when"],"message":13},{"topics":["cond"],"message":14},
      {"topics":["when"],"message":23},{"topics":["cond"],"message":24}]

  test "test_passing_a_binder_does_not_make_other_calls_dynamic":
    bindLocal(frame, "keep", nativeFunction("keep", 1, 1,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue = args[0]))
    for text in ["keep foreach","foreach |keep"]:
      let fn = vm.run("fn {} [" & text & "; i: 0; while [i < 10] [i: i + 1]; i]")
      work = Work()
      check invoke(fn, [], frame).intVal == 10 and work.dynamicReads == 0

  test "test_local_discovery_visits_each_source_block_once":
    bindLocal(frame, "i", intValue(0))
    let sig = SigRef(params: @[SigParam(name: "x")])
    work = Work()
    let fn = newMethod(sig, parseCode(parser, "if [true] [if [true] [i: x]; i]"), frame)
    check invoke(fn, [intValue(7)], frame).intVal == 7
    check scopeGet(frame, "i").intVal == 0
    check call("while", codeValue(parseCode(parser, "i < 2")),
               codeValue(parseCode(parser, "i: + 1"))).intVal == 2
    check work.scans == 7

  test "test_nested_assignments_respect_callable_capture_boundaries":
    discard vm.run("op: fn {} [2]")
    var methods: seq[SlipValue]
    for text in ["if [true] [op: 1]; op", "(op: 1); op", "#{op: 1}; op",
                 "\"{{op: 1}}\"; op", "op: 1; #{value: op}"]:
      methods.add(newMethod(SigRef(), parseCode(parser, text), frame))
    bindLocal(frame, "op", vm.run("fn {} [3]"))
    for i, expected in [%1, %1, %2, %2, %*{"value": 1}]:
      check toJson(invoke(methods[i], [], frame)) == expected

  test "test_single_name_reads_keep_capture_separate_from_relative_lookup":
    for name in ["op", ".op"]: bindLocal(frame, name, add)
    let captured = bound("op 5 1")
    let relative = bound(".op 5 1")
    let piped = bound("5 |.op 1")
    let division = bound("10 / 2")
    check captured.prepared.expressions[0][0].funcVal == add.funcVal
    bindLocal(frame, "op", sub)
    bindLocal(frame, "/", noneValue())
    check execute(captured, frame).intVal == 6
    check toJson(execute(division, frame)).getFloat == 5
    for op in [add, sub]:
      let data = dictValue()
      dictSet(data.dictVal, stringValue("op"), op)
      bindLocal(frame, ".", data)
      let expected = if op.funcVal == add.funcVal: 6 else: 4
      check execute(relative, frame).intVal == expected
      check execute(piped, frame).intVal == expected

  test "test_uncaptured_slash_and_root_fields_follow_the_invocation_root":
    let empty = newScopeRef()
    let slash = bindCode(parseCode(parser, "/"), empty)
    let field = bindCode(parseCode(parser, "/hp"), empty)
    for hp in [1, 2]:
      let root = newScopeRef()
      let caller = newScopeRef(root)
      bindLocal(root, "hp", intValue(hp))
      bindLocal(caller, "hp", intValue(99))
      check execute(slash, caller).scopeVal == root
      check execute(field, caller).intVal == hp

  test "test_live_names_bind_directly_and_read_the_invocation_frame":
    bindLocal(frame, "param", add)
    bindLocal(frame, "data", intValue(1))
    let relay = vm.run("fn {param} [param]")
    let data = bound("data")
    let missing = bound("missing")
    let pipe = bound("5 |op 1")
    let caller = newScopeRef(frame)
    check invoke(relay, [intValue(3)], caller).intVal == 3
    check execute(data, caller).intVal == 1
    bindLocal(caller, "missing", getterValue(proc(scope: ScopeRef): SlipValue = scopeGet(scope, "data")))
    for n in [4, 7]:
      bindLocal(caller, "data", intValue(n))
      bindLocal(caller, "op", if n == 4: add else: pipeValue(sub))
      check execute(data, caller).intVal == n and execute(missing, caller).intVal == n
      check execute(pipe, caller).intVal == (if n == 4: 6 else: 4)

  test "test_nested_control_lists_are_reused_with_live_call_frames":
    discard vm.run("""
      work: fn {n, amount} [i: 0; total: 0
        while [i < n] [if [true] [total: + amount]; i: + 1]; total]
    """)
    work = Work()
    check call("work", intValue(3), intValue(2)).intVal == 6
    check call("work", intValue(4), intValue(5)).intVal == 20
    check work.preparedRows == 0 and work.copiedRows == 0

  test "test_slip_control_helper_reuses_the_callers_bound_block":
    discard vm.run("sum: fn {n} [total: 0; for {i} 0 n [total: + i]; total]")
    work = Work()
    check call("sum", intValue(3)).intVal == 3 and call("sum", intValue(5)).intVal == 10
    check work.preparedRows == 0

  test "test_slip_control_helper_binds_raw_code_once_at_entry":
    vm.initialize()
    let program = parseCode(parser, "total: 0; for {i} 0 limit [total: + i]; total")
    var counts: seq[int]
    for limit in [3, 30]:
      bindLocal(frame, "limit", intValue(limit))
      work = Work()
      check execute(program, frame).intVal == limit * (limit - 1) div 2
      counts.add(work.preparedRows)
    check counts[0] == counts[1] and program.nodes[1].items[^1].codeVal.prepared == nil

  test "test_nested_blocks_and_inner_functions_have_definition_boundaries":
    check toJson(vm.run("""
      f: fn {x} [if [true] [x + 1]]
      make: fn {n} [fn {x} [x + n]]
      /+: |core-sub
      g: fn {x} [if [true] [x + 1]]
      inner: make 3; #[f 10, g 10, inner 10]
    """)) == %[11,9,7]

  test "test_constructors_queries_and_interpolation_reuse_bound_lists":
    discard vm.run("""
      report: fn {players, limit} [
        #[players[.hp < limit].hp, "{{limit + 1}}", #{count: len players}]
      ]
    """)
    let players = fromJson(%*[{"hp": 5}, {"hp": 15}])
    work = Work()
    check toJson(call("report", players, intValue(10))) == %*[[5], "11", {"count": 2}]
    players.listVal.items[0] = fromJson(%*{"hp": 25})
    check toJson(call("report", players, intValue(20))) == %*[[15], "21", {"count": 2}]
    check work.preparedRows == 0

  test "test_source_stays_symbolic_and_new_function_observes_source_edits":
    let source = parseCode(parser, "if [true] [x + 1]")
    let sig = SigRef(params: @[SigParam(name: "x")])
    let first = newMethod(sig, source, frame)
    check source.nodes[0].items[2].codeVal.nodes[0].items[1].kind == vkPath
    source.nodes[0].items[2].codeVal.nodes[0].items[^1] = intValue(2)
    let second = newMethod(sig, source, frame)
    check invoke(first, [intValue(10)], frame).intVal == 11
    check invoke(second, [intValue(10)], frame).intVal == 12

  test "test_code_arguments_keep_their_identity_and_remain_unbound_data":
    let source = parseCode(parser, "x + 1")
    let identity = vm.run("fn {value} [value]")
    check invoke(identity, [codeValue(source)], frame).codeVal == source
    check source.prepared == nil

  test "test_shared_symbolic_source_has_runtime_local_bindings":
    let source = parseCode(parser, "if [true] [x + 1]")
    let sig = SigRef(params: @[SigParam(name: "x")])
    let second = newScopeRef(vm.root)
    bindLocal(second, "+", pipeValue(sub))
    let one = newMethod(sig, source, frame)
    let two = newMethod(sig, source, second)
    check invoke(one, [intValue(10)], frame).intVal == 11
    check invoke(two, [intValue(10)], second).intVal == 9
    check source.prepared == nil and source.nodes[0].items[2].codeVal.prepared == nil

  test "test_raw_native_loop_binds_once_per_execution_boundary":
    let condition = parseCode(parser, "i < limit")
    let body = parseCode(parser, "i: + 1")
    for limit in [3, 30]:
      bindLocal(frame, "limit", intValue(limit))
      bindLocal(frame, "i", intValue(0))
      if limit == 30: body.nodes[0].items[^1] = intValue(2)
      work = Work()
      check call("while", codeValue(condition), codeValue(body)).intVal == limit
      check work.preparedRows == 2
    check condition.prepared == nil and body.prepared == nil

  test "test_explicit_code_execution_binds_in_the_receiving_scope":
    check vm.run("""
      operation: core-function `core-add`
      target: scope #{operation: core-function `core-sub`}
      run-with [operation 10 3] target
    """).intVal == 7

  test "test_one_native_call_boundary_per_operation":
    let code = bound("core-add 1 2 |core-mul 3")
    check code.prepared.expressions[0][0].funcVal == add.funcVal
    work = Work()
    check execute(code, frame).intVal == 9 and work.preparedRows == 0

  test "test_replacing_a_pipe_target_changes_its_argument_reader":
    let alias = pipeValue(add)
    bindLocal(frame, "op", alias)
    let code = bound("5 op 1")
    check execute(code, frame).intVal == 6
    alias.pipeVal[] = lazyFunction("subtract",
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        intValue(args[0].intVal - stack.pop().intVal))
    check execute(code, frame).intVal == 4
    alias.pipeVal[] = nativeFunction("caller", 2, 2,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        scopeRefValue(caller))
    check execute(code, frame).scopeVal == frame
    alias.pipeVal[] = scopeGet(frame, "core-mul")
    work = Work()
    for i in 0..1: check execute(code, frame).intVal == 5
    check work.preparedRows == 0

  test "test_generic_arity_updates_when_the_same_object_gains_a_method":
    discard vm.run("choose: fn {x} [1]")
    let generic = scopeGet(frame, "choose").funcVal
    check vm.run("choose 10").intVal == 1
    generic.methods.add(vm.run("fn {x,y} [2]").funcVal)
    check vm.run("choose 10 20").intVal == 2

  test "test_fresh_code_literals_reuse_preparation_and_retain_inserted_data":
    let original = scopeValue()
    let data = listValue(@[original, add])
    let source = newCode(@[@[original, add, data]])
    let make = newMethod(SigRef(), newCode(@[@[codeValue(source)]]), frame)
    work = Work()
    let a = invoke(make, [], frame).codeVal
    let b = invoke(make, [], frame).codeVal
    check work.preparedRows == 0 and work.copiedRows == 0
    check a != b and a.prepared != nil and a.prepared == b.prepared
    check a.nodes[0] != b.nodes[0]
    for code in [a,b]:
      check code.nodes[0].items[0].scopeVal == original.scopeVal
      check code.nodes[0].items[1].funcVal == add.funcVal
      check code.nodes[0].items[2].listVal == data.listVal

  test "test_saved_python_row_preserves_captures_until_edit_and_stays_live":
    bindLocal(frame, "op", add)
    discard vm.run("make: fn {} [[op 10 3]]")
    let first = call("make").codeVal
    let second = call("make").codeVal
    bindLocal(frame, "op", sub)
    let row = first.nodes[0]
    check execute(first, frame).intVal == 13
    for n in [4,5]:
      row.items[^1] = intValue(n)
      check execute(first, frame).intVal == 10 - n
    check execute(second, frame).intVal == 13
    check execute(call("make").codeVal, frame).intVal == 13

  test "test_saved_slip_row_changes_only_its_owner_after_execution":
    check toJson(vm.run("""
      make: fn {} [[10 + 3]]; first: make; other: make; alias: first; row: alias[0]
      before: core-execute first (current-scope)
      row[2]: 4; after: core-execute first (current-scope); row[2]: 5
      #[before, after, core-execute alias (current-scope),
        core-execute other (current-scope), core-execute (make) (current-scope)]
    """)) == %[13,14,15,13,13]

  test "test_nested_expression_edits_and_outer_list_mutation_are_isolated":
    discard vm.run("make: fn {} [[if [true] [10 + 3]]]")
    let a = call("make").codeVal
    let b = call("make").codeVal
    let row = a.nodes[0].items[^1].codeVal.nodes[0]
    check execute(a, frame).intVal == 13
    row.items[^1] = intValue(8)
    check execute(a, frame).intVal == 18
    b.nodes.add(ListRef(items: @[intValue(99)]))
    check execute(b, frame).intVal == 99
    discard b.nodes.pop()
    check execute(b, frame).intVal == 13 and execute(a, frame).intVal == 18

  test "test_literal_if_executes_without_materializing_editable_code":
    discard vm.run("""
      choose: fn {flag} [if [emit 'test' flag; flag] [emit 'yes' 1; 1] [emit 'no' 2; 2]]
      dynamic: fn {condition, branch} [if condition branch missing]
    """)
    work = Work()
    check call("choose", boolValue(true)).intVal == 1
    check call("choose", boolValue(false)).intVal == 2
    check work.copiedRows == 0
    check vm.effects.len == 4
    for i, name in ["test", "yes", "test", "no"]:
      check toJson(vm.effects[i])["topics"] == %[name]
    check vm.run("dynamic [true] [7]").intVal == 7

  test "test_derived_binder_preserves_captures_and_observes_local_names":
    discard vm.run("""
      target: core-function `core-add`
      each: cell {} [emit 'read' 'each'; core-function `foreach`]
      probe: fn {} [
        before: target 10 3
        each {target} #[core-function `core-sub`] [none]
        #[before, target 10 3]
      ]
      target: core-function `core-mul`
    """)
    check vm.effects.len == 0
    work = Work()
    for i in 0..1: check toJson(call("probe")) == %[13,7]
    check work.preparedRows == 0
    check vm.effects.len == 2
    for effect in vm.effects:
      check toJson(effect) == %*{"topics": ["read"], "message": "each"}
