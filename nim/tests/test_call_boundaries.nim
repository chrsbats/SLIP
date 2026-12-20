import std/[algorithm, json, os, sets, strutils, tables, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

type Receiver = object of RootObj
  offset: int
var released: int
proc `=destroy`(receiver: Receiver) = inc released

proc offsetFunction(n: int): SlipValue =
  let receiver = new(Receiver)
  receiver.offset = n
  nativeFunction("offset", 1, 2,
    proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      intValue(args[0].intVal + receiver.offset +
        (if args.len == 2: args[1].intVal + scopeGet(frame, "offset").intVal else: 0)))

proc withoutCapture(): CodeRef =
  let local = newScopeRef()
  bindLocal(local, "unused", opaqueValue(new(Receiver)))
  bindCode(parseCode(parser, "i: 42; i"), local)

proc scaleHost(factor: int): SlipValue =
  let owner = new(Receiver)
  owner.offset = factor
  result = dictValue()
  dictSet(result.dictVal,stringValue("scale"),nativeFunction("scale",1,1,
    proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      intValue(owner.offset * args[0].intVal)))

proc counter(items: SlipValue): SlipValue =
  nativeFunction("count",1,1,
    proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      var total = 0
      for item in items.listVal.items:
        if valueEqual(item,args[0]): inc total
      intValue(total))

suite "native call boundaries and pipeline inputs":
  setup:
    let vm = newEvaluator(parser, backgroundIO = false)
    let scope = vm.scope
    let plus = scopeGet(vm.root, "core-add")
    let minus = scopeGet(vm.root, "core-sub")
    let alias = pipeValue(plus)
    bindLocal(scope, "op", alias)
    let keep = nativeFunction("keep", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = args[0])
    bindLocal(vm.root, "keep", keep)
  teardown:
    vm.close()

  test "test_live_method_keeps_neither_bound_methods_nor_old_receivers":
    let before = released
    block:
      bindLocal(scope,"host",scaleHost(2))
    let code = bindCode(parseCode(parser,"host.scale 4"),scope,@["host"])
    for i in 0..1000: check execute(code,scope).intVal == 8
    check invoke(metaGet(scopeGet(scope,"host").dictVal,"scale"),[intValue(5)],scope).intVal == 10
    bindLocal(scope,"host",scaleHost(3))
    check released == before+1
    check execute(code,scope).intVal == 12
    bindLocal(scope,"delta",intValue(1))
    dictSet(scopeGet(scope,"host").dictVal,stringValue("scale"),nativeFunction("scale",1,1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        intValue(args[0].intVal + scopeGet(frame,"delta").intVal)))
    check execute(code,scope).intVal == 5

  test "test_builtin_method_lookup_does_not_keep_the_container_alive":
    let before = released
    var items = listValue(@[intValue(3),intValue(3)])
    block:
      items.listVal.items.add(opaqueValue(new(Receiver)))
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue =
      doAssert key.strVal == "count"
      counter(items)
    bindLocal(scope,"host",opaqueValue(host))
    let code = bindCode(parseCode(parser,"host.count 3"),scope,@["host"])
    check execute(code,scope).intVal == 2
    items = listValue()
    check released == before+1
    check execute(code,scope).intVal == 0

  test "test_lazy_argument_providers_also_require_their_declared_inputs":
    var calls = 0
    bindLocal(scope, "lazy", lazyFunction("lazy",
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc calls
        args[0], minimum = 1))
    expect SlipTypeError: discard vm.run("lazy")
    check vm.run("lazy |keep").funcVal == scopeGet(scope, "lazy").funcVal
    check calls == 0
    check vm.run("lazy 5").intVal == 5 and vm.run("6 |lazy").intVal == 6 and calls == 2

  test "test_captured_calls_live_fields_and_each_invocations_own_frame":
    var visits: seq[ScopeRef]
    bindLocal(scope, "record", nativeFunction("record", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        visits.add(frame)
        args[0]))
    bindLocal(scope, "combine", plus)
    discard vm.run("""
      sum: fn {rows, transform} [
        n: 0
        foreach {row} rows [if [row.visible] [n: combine n (transform row.stats.value)]]
        record n
      ]
    """)
    bindLocal(scope, "combine", minus)
    let rows = fromJson(%*[{"visible":false},{"visible":true,"stats":{"value": -3}}])
    bindLocal(scope, "rows", rows)
    bindLocal(scope, "absolute", scopeGet(scope, "abs"))
    bindLocal(scope, "negate", nativeFunction("negate", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        intValue(-args[0].intVal)))
    check vm.run("sum rows absolute").intVal == 3
    dictSet(rows.listVal.items[1].dictVal, stringValue("stats"), fromJson(%*{"value":7}))
    check vm.run("sum rows negate").intVal == -7
    check visits.len == 2 and visits[0] != visits[1] and not scopeHas(scope, "n")
    for i, visit in visits:
      check visit.parent == scope and metaGet(visit.meta, "caller").scopeVal == scope
      check scopeGet(visit, "n").intVal == [3,-7][i]

  test "test_callback_context_is_lazy_local_and_tracks_alias_changes":
    var calls = 0
    let count = nativeFunction("count", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        doAssert frame == scope
        inc calls
        intValue(if args[0].intVal == 2: 2 else: 0))
    let items = fromJson(%[1,2,3])
    let mapFn = scopeGet(scope, "map")
    check toJson(invoke(mapFn, [count,listValue()], scope)) == %[] and calls == 0
    check toJson(invoke(mapFn, [count,items], scope)) == %[0,2,0]
    check toJson(invoke(scopeGet(scope,"filter"), [count,items], scope)) == %[2] and calls == 6
    check invoke(scopeGet(scope,"reduce"), [plus,intValue(0),fromJson(%[1,2])], scope).intVal == 3
    bindLocal(scope, "delta", intValue(10))
    let next = nativeFunction("next", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        intValue(args[0].intVal + scopeGet(frame, "delta").intVal))
    alias.pipeVal[] = nativeFunction("first", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        alias.pipeVal[] = next
        args[0])
    check toJson(invoke(mapFn, [alias,items], scope)) == %[1,12,13]

  test "test_binding_without_captures_releases_its_scope_before_collection":
    let before = released
    let code = withoutCapture()
    check released == before + 1
    check execute(code, newScopeRef()).intVal == 42

  test "successful and missing lookups release invocation frames and metadata":
    proc visit(parent: ScopeRef) =
      let local = newScopeRef(parent)
      bindLocal(local, "argument", opaqueValue(new(Receiver)))
      dictSet(local.meta, stringValue("payload"), opaqueValue(new(Receiver)))
      doAssert scopeGet(local, "argument").kind == vkOpaque
      doAssert not scopeHas(local, "absent")
    let before = released
    for i in 0..<100: visit(scope)
    check released == before + 200

  test "test_prepared_pipe_does_not_retain_a_replaced_method_receiver":
    let before = released
    bindLocal(scope, "offset", intValue(2))
    alias.pipeVal[] = offsetFunction(0)
    let code = bindCode(parseCode(parser, "answer: 5 op 1"), scope)
    check execute(code, scope).intVal == 8
    alias.pipeVal[] = minus
    check released == before + 1
    check execute(code, scope).intVal == 4

  test "test_live_host_callables_are_not_owned_by_the_signature_cache":
    let host = dictValue()
    bindLocal(scope, "host", host)
    let code = bindCode(parseCode(parser, "host.op 3"), scope, @["host"])
    let before = released
    for n in 0..<100:
      dictSet(host.dictVal, stringValue("op"), offsetFunction(n))
      check execute(code, scope).intVal == 3 + n
    host.dictVal.entries.clear()
    check released == before + 100

  test "test_prefix_pipe_and_host_read_context_without_invoking_the_target":
    var calls: seq[int]
    let record = nativeFunction("record", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        doAssert frame == scope
        calls.add(args[0].intVal)
        args[0])
    bindLocal(scope, "record", record)
    let rows = bindCode(parseCode(parser, "record 5; 6 |record"), scope).prepared.expressions
    check rows[0][0].funcVal == record.funcVal and rows[1][1].pipeVal[].funcVal == record.funcVal
    var operands = @[rows[0][1]]
    check record.funcVal.arguments(operands, scope, [])[0].intVal == 5
    check operands.len == 0 and calls.len == 0
    for i, row in rows:
      var stack = reversed(row)
      check evaluate(stack, scope).intVal == 5+i
    check invoke(record, [intValue(7)], scope).intVal == 7
    check calls == @[5,6,7]

  test "test_live_name_has_one_lookup_in_prefix_and_value_positions":
    let rows = bindCode(parseCode(parser, "op 5; keep op; op |keep"), scope, @["op"]).prepared.expressions
    for sign in [-1,1]:
      var reads = 0
      let target = nativeFunction("transform", 1, 1,
        proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          intValue(sign * args[0].intVal))
      bindLocal(scope, "op", getterValue(proc(frame: ScopeRef): SlipValue =
        doAssert frame == scope
        inc reads
        target))
      check read(rows[0][0], scope).funcVal == target.funcVal
      for i, row in rows:
        var stack = reversed(row)
        let value = evaluate(stack, scope)
        if i == 0: check value.intVal == sign * 5
        else: check value.funcVal == target.funcVal
      check reads == 4

  test "test_one_binding_observes_later_overloads_and_keeps_rest_precedence":
    discard vm.run("pick: fn {x, xs...} [1]; pick: fn {x, y, xs...} [2]; relay: fn {x} [pick x 3]")
    check vm.run("relay 4").intVal == 2
    discard vm.run("pick: fn {x: int, y} [x + y]")
    check vm.run("relay 4").intVal == 7 and vm.run("relay 'a'").intVal == 2
    check "No matching method" in vm.handleScript("pick").errorMessage

  test "test_nested_writes_and_live_refs_share_the_current_frame":
    bindLocal(scope, "ref", getterValue(proc(frame: ScopeRef): SlipValue = scopeGet(frame, "i")))
    let code = bindCode(parseCode(parser, """
      i: total: 0
      while [i < limit] [total: total + ref; i: + 1]
      total
    """), scope)
    for n in [0,4,1000]:
      let frame = newScopeRef(scope)
      bindLocal(frame, "limit", intValue(n))
      check execute(code, frame).intVal == n*(n-1) div 2
      check scopeGet(frame, "i").intVal == n

  test "test_bound_writes_consume_the_rhs_without_native_context":
    let code = bindCode(parseCode(parser, "i: 5; total: i: i + 1; obj.n: total; obj.n: + i"), scope)
    for _ in 0..1:
      let frame = newScopeRef(scope)
      bindLocal(frame, "obj", dictValue())
      check execute(code, frame).intVal == 12
      check frame.bindings.len == 3 and scopeGet(frame, "i").intVal == 6
      check scopeGet(frame, "total").intVal == 6 and toJson(scopeGet(frame, "obj")) == %*{"n":12}

  test "test_replacement_during_rhs_takes_effect_at_the_next_pipe":
    var calls: seq[int]
    let take = lazyFunction("take",
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        doAssert frame == scope
        calls.add(args[0].intVal)
        intValue(args[0].intVal * stack.pop().intVal))
    bindLocal(scope, "replace", nativeFunction("replace", 0, 0,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        alias.pipeVal[] = take
        intValue(1)))
    let code = bindCode(parseCode(parser, "answer: 5 op (replace) op 3"), scope)
    check execute(code, scope).intVal == 18
    check calls == @[6] and scopeGet(scope, "answer").intVal == 18

  test "test_saved_alias_can_switch_between_a_live_read_and_a_captured_call":
    let code = bindCode(parseCode(parser, "5 op 1"), scope)
    check execute(code, scope).intVal == 6
    alias.pipeVal[] = getterValue(proc(frame: ScopeRef): SlipValue = scopeGet(frame, "operation"))
    bindLocal(scope, "operation", minus)
    check execute(code, scope).intVal == 4
    bindLocal(scope, "operation", nativeFunction("caller", 2, 2,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = scopeRefValue(frame)))
    check execute(code, scope).scopeVal == scope
    alias.pipeVal[] = scopeGet(scope, "core-mul")
    check execute(code, scope).intVal == 5

  test "test_pipe_target_is_read_after_the_call":
    for variadic in [false, true]:
      for live in [false, true]:
        var events: seq[string]
        alias.pipeVal[] = plus
        let reader = pipeValue(getterValue(proc(frame: ScopeRef): SlipValue =
          events.add("read")
          alias))
        let operation = nativeFunction("operation", ord(not variadic),
          (if variadic: high(int) else: 2),
          proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
            events.add("call")
            alias.pipeVal[] = minus
            args[0])
        var stack = @[intValue(1), (if live: reader else: alias), intValue(5), operation]
        check evaluate(stack, scope).intVal == 4 and stack.len == 0
        check events == (if live: @["call", "read"] else: @["call"])

  test "test_dispatch_uses_the_next_term_after_the_native_call":
    let start = lazyFunction("start",
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = stack.pop())
    let optional = nativeFunction("optional", 1, 2,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        stack[^1] = pipeValue(getterValue(proc(caller: ScopeRef): SlipValue = minus))
        args[0])
    var stack = @[intValue(1), alias, pipeValue(optional), intValue(5), start]
    check evaluate(stack, scope).intVal == 4 and stack.len == 0

  test "native stack edits affect only the current execution of a prepared row":
    var nested = false
    var code: CodeRef
    let change = nativeFunction("change", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        check stack.len == 2 and stack[^1].pipeVal == alias.pipeVal
        if not nested:
          stack[^1] = pipeValue(minus)
          nested = true
          check execute(code, frame).intVal == 6
          nested = false
        args[0])
    bindLocal(scope, "change", change)
    code = bindCode(parseCode(parser, "change 5 op 1"), scope)
    check execute(code, scope).intVal == 4
    check execute(code, scope).intVal == 4
    check code.prepared.expressions[0][2].pipeVal == alias.pipeVal
    code = nil

  test "a failed native call leaves the caller's remaining stack intact":
    let fail = lazyFunction("fail",
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        discard stack.pop()
        raise newException(ValueError, "failed after one operand"))
    var terms = @[intValue(2), intValue(1), fail]
    expect ValueError:
      discard evaluate(terms, scope)
    check terms.len == 1 and terms[0].intVal == 2

  test "test_function_data_needs_no_signature_inspection":
    let data = functionValue(FunctionRef(meta: DictRef()))
    bindLocal(scope, "data", data)
    discard vm.run("via: |keep")
    for source in ["keep data", "data |keep", "data via"]:
      check vm.run(source).funcVal == data.funcVal

  test "test_grouped_arguments_read_once_in_order_and_keep_the_saved_value":
    var seen: seq[int]
    bindLocal(scope, "value", nativeFunction("value", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        seen.add(args[0].intVal)
        args[0]))
    bindLocal(scope, "four", nativeFunction("four", 4, 4,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = listValue(args)))
    check toJson(vm.run("(value 1) |four (value 2) (value 3) (value 4)")) == %[1,2,3,4]
    check seen == @[1,2,3,4]

  test "test_missing_required_values_fail_before_calling_the_function":
    var calls = 0
    bindLocal(scope, "four", nativeFunction("four", 4, 4,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = inc calls))
    expect SlipTypeError: discard vm.run("four 1 2 3")
    check calls == 0

  test "test_call_explicitly_invokes_a_groups_callable_result":
    check vm.run("make: fn {} [fn {} [7]]; (make)").isFunction
    check vm.run("call (make)").intVal == 7

  test "test_function_values_can_be_returned_explicitly_at_every_arity":
    discard vm.run("relay: fn {value} [return value]; zero: fn {} [7]")
    for name in ["zero", "core-add"]:
      check vm.run("relay " & name).funcVal == scopeGet(scope, name).funcVal

  test "test_ungrouped_function_argument_is_not_a_nested_call":
    var calls: seq[JsonNode]
    bindLocal(scope, "sub", nativeFunction("subtract", 2, 2,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add(toJson(listValue(args)))
        invoke(minus, args, frame)))
    check vm.run("add 1 (sub 1 2)").intVal == 0 and calls == @[%[1,2]]
    calls.setLen(0)
    expect SlipTypeError: discard vm.run("add 1 sub 1 2")
    check calls.len == 0

  test "test_call_does_not_construct_a_missing_path_or_pass_through_data":
    expect KeyError: discard vm.run("call 'missing'")
    expect ValueError: discard vm.run("call 42")

  test "test_injection_uses_the_same_function_value_argument_rule":
    let zero = nativeFunction("zero", 0, 0,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(7))
    bindLocal(vm.root, "zero", zero)
    bindLocal(vm.root, "take", keep)
    check vm.run("run [(inject add) 1 2]").intVal == 3
    check vm.run("run [(inject zero)]").intVal == 7
    check vm.run("run [take (inject zero)]").funcVal == zero.funcVal
    check vm.run("run [(inject (add 1 2))]").intVal == 3
    check "inject takes one value" in vm.handleScript("run [(inject add 1 2)]").errorMessage

  test "test_complete_binding_uses_the_pipe_target_once":
    bindLocal(scope, "x", intValue(5))
    for form in ["direct", "alias", "shadowable", "infix"]:
      bindLocal(scope, "op", alias)
      let code = parseCode(parser, if form == "infix": "x op 1" else: "5 op 1")
      if form == "direct": code.nodes[0].items[1] = alias
      let bound = bindCode(code, scope, @["x"], dynamic = form == "shadowable")
      if form != "shadowable": check bound.prepared.expressions[0][1].pipeVal == alias.pipeVal
      check execute(bound, scope).intVal == 6
      bindLocal(scope, "op", pipeValue(minus))
      check execute(bound, scope).intVal == (if form == "shadowable": 4 else: 6)

  test "test_later_binder_can_shadow_an_alias_in_an_earlier_block":
    bindLocal(scope, "x", intValue(5))
    bindLocal(scope, "ops", listValue(@[pipeValue(minus)]))
    let code = bindCode(parseCode(parser,
      "before: [x op 1]; foreach {op} ops [none]; do before"), scope, @["x"])
    check metaGet(execute(code, scope).dictVal, "value").intVal == 4

  test "test_isolated_blocks_discover_locals_once_and_see_later_binders":
    bindLocal(scope, "ops", listValue(@[pipeValue(minus)]))
    let code = bindCode(parseCode(parser, """
      before: [#[5 op 1, "difference: {{8 op 3}}"]]
      foreach {op} ops [none]; do before
    """), scope)
    check toJson(metaGet(execute(code, scope).dictVal, "value")) == %*[4, "difference: 5"]

  test "test_later_binder_can_replace_a_target_without_a_signature":
    let unused = functionValue(FunctionRef(meta: DictRef()))
    bindLocal(scope, "ops", listValue(@[pipeValue(minus)]))
    for operation in ["op", "|op"]:
      bindLocal(scope, "op", if operation == "op": pipeValue(unused) else: unused)
      let code = bindCode(parseCode(parser, "before: [5 " & operation &
        " 1]; foreach {op} ops [none]; do before"), scope)
      check metaGet(execute(code, scope).dictVal, "value").intVal == 4

  test "test_bare_input_does_not_disable_a_shared_host_getter":
    let absolute = scopeGet(vm.root, "abs")
    let read = getterValue(proc(frame: ScopeRef): SlipValue = absolute, reference = true)
    let code = bindCode(newCode(@[@[read, pipeValue(keep)], @[read, intValue(-3)]]), scope)
    var first = @[code.prepared.expressions[0][1], code.prepared.expressions[0][0]]
    check evaluate(first, scope).funcVal == absolute.funcVal
    check execute(code, scope).intVal == 3 and read.kind == vkReference

  test "test_shared_alias_prepares_only_when_its_target_changes":
    let a = bindCode(parseCode(parser, "5 op 1 op 2"), scope)
    let b = bindCode(parseCode(parser, "10 op 3"), scope)
    check execute(a, scope).intVal == 8 and execute(b, scope).intVal == 13
    alias.pipeVal[] = minus
    check execute(b, scope).intVal == 7 and execute(a, scope).intVal == 2

  test "test_only_a_bound_pipe_can_start_an_infix_call":
    var calls = 0
    let reader = getterValue(proc(frame: ScopeRef): SlipValue =
      inc calls
      if calls == 1: plus else: pipeValue(minus))
    for term in [plus, reader]:
      var stack = @[intValue(1), term, intValue(5)]
      expect ValueError: discard evaluate(stack, scope)
    check calls == 0
    for expected in [6, 4]:
      var stack = @[intValue(1), pipeValue(reader), intValue(5)]
      check evaluate(stack, scope).intVal == expected and stack.len == 0
    check calls == 2

  test "test_alias_needs_input_and_keeps_its_live_target":
    for shadowable in [false, true]:
      alias.pipeVal[] = plus
      let names = if shadowable: toHashSet(["op"]) else: default(HashSet[string])
      let head = bindCode(parseCode(parser, "op 5 1"), scope, shadowed = names)
      let code = bindCode(parseCode(parser, "5 op 1"), scope, shadowed = names)
      let frame = newScopeRef(scope)
      expect ValueError: discard execute(head, frame)
      check execute(code, frame).intVal == 6
      alias.pipeVal[] = minus
      check execute(code, frame).intVal == 4
      bindLocal(frame, "op", plus)
      check execute(code, frame).intVal == (if shadowable: 6 else: 4)

  test "test_live_pipe_is_read_once_and_a_saved_alias_keeps_its_target":
    let host = dictValue()
    var reads = 0
    var current = plus
    dictSet(host.dictVal, stringValue("operation"), getterValue(proc(frame: ScopeRef): SlipValue =
      inc reads
      current))
    bindLocal(scope, "host", host)
    discard vm.run("compute: fn {} [5 |host.operation 1]; saved: |host.operation")
    check reads == 1
    current = pipeValue(minus)
    check toJson(vm.run("#[compute, 5 saved 1]")) == %[4, 6] and reads == 2

  test "test_pass_a_function_to_an_explicit_pipe_parameter":
    check toJson(vm.run("apply: fn {f} [1 |f 2]; #[apply core-add, apply core-sub]")) == %[3, -1]
    discard vm.run("alias: |core-add")
    for source in ["apply alias", "apply +"]:
      expect SlipTypeError: discard vm.run(source)

  test "test_prepared_prefix_and_pipe_pass_the_same_arguments_once":
    var calls: seq[(int,int)]
    let combine = nativeFunction("combine", 2, 2,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add((args[0].intVal, args[1].intVal))
        intValue(args[0].intVal + args[1].intVal))
    bindLocal(scope, "combine", combine)
    bindLocal(scope, "op", pipeValue(combine))
    let code = bindCode(parseCode(parser, "combine 5 1; 5 op 1; 5 |combine 1"), scope)
    for key in ["combine","op"]: bindLocal(scope, key, noneValue())
    check execute(code, scope).intVal == 6 and calls == @[(5,1),(5,1),(5,1)]

  test "test_live_optional_operand_never_regroups_a_call":
    var calls = 0
    let start = nativeFunction("start", 1, 2,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = listValue(args))
    let getter = getterValue(proc(frame: ScopeRef): SlipValue =
      inc calls
      if calls == 1: intValue(3) else: scopeGet(frame, "-"))
    for expected in [intValue(3), scopeGet(scope, "-")]:
      var stack = @[getter, intValue(5), start]
      let values = evaluate(stack, scope).listVal.items
      check values.len == 2 and values[0].intVal == 5 and valueEqual(values[1], expected)
    check calls == 2

  test "test_binding_builds_live_readers_without_probing_them":
    var reads: seq[string]
    bindLocal(vm.root, "get", nativeFunction("get", 2, 2,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        reads.add(args[0].strVal)
        plus))
    let host = dictValue()
    dictSet(host.dictVal, stringValue("op"), plus)
    bindLocal(scope, "host", host)
    bindLocal(scope, "op", plus)
    for source in ["5 |host.op 1","5 |op 1","5 |mem://op 1","mem://op"]:
      reads.setLen(0)
      let code = bindCode(parseCode(parser, source), scope, shadowed = toHashSet(["op"]))
      check reads.len == 0
      let value = execute(code, scope)
      if source == "mem://op": check value.funcVal == plus.funcVal
      else: check value.intVal == 6
      if "mem://" in source: check reads == @["mem://op"]
      else: check reads.len == 0

  test "test_binding_decides_explicit_pipe_mode_once_per_input":
    let box = dictValue()
    dictSet(box.dictVal, stringValue("f"), plus)
    dictSet(box.dictVal, stringValue("keep"), keep)
    bindLocal(scope, "box", box)
    bindLocal(scope, "f", plus)
    bindLocal(vm.root, "get", nativeFunction("get", 2, 2,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = keep))
    for target in ["keep","box.keep","mem://keep"]:
      for input in [plus, parseCode(parser, "f").rows[0].items[0],
                    parseCode(parser, "box.f").rows[0].items[0],
                    getterValue(proc(frame: ScopeRef): SlipValue = plus, true)]:
        let source = parseCode(parser, "5 |" & target)
        source.nodes[0].items[0] = input
        let code = bindCode(source, scope)
        check code.prepared.expressions[0][1].kind == vkPipe
        check execute(code, scope).funcVal == plus.funcVal

  test "test_live_pipe_classifies_only_the_getter_and_the_host_result":
    let host = dictValue()
    var calls = 0
    dictSet(host.dictVal, stringValue("op"), getterValue(proc(frame: ScopeRef): SlipValue =
      inc calls
      if calls == 1: plus else: scopeGet(frame, "-")))
    bindLocal(scope, "host", host)
    let code = bindCode(parseCode(parser, "5 |host.op 1"), scope, @["host"])
    check execute(code, scope).intVal == 6 and calls == 1
    check execute(code, scope).intVal == 4 and calls == 2

  test "test_shadowed_pipe_can_resolve_to_an_unwrapped_function":
    bindLocal(scope, "op", scopeGet(scope, "-"))
    let code = bindCode(parseCode(parser, "5 op 1"), scope, shadowed = toHashSet(["op"]))
    let frame = newScopeRef(scope)
    check execute(code, frame).intVal == 4
    bindLocal(frame, "op", plus)
    check execute(code, frame).intVal == 6

  test "test_prepared_pipeline_inputs_capture_functions_and_keep_parameters_live":
    var calls: seq[FunctionRef]
    bindLocal(scope, "keep", nativeFunction("keep", 1, 1,
      proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add(args[0].funcVal)
        args[0]))
    let original = functionValue(FunctionRef(meta: DictRef()))
    bindLocal(scope, "source", original)
    discard vm.run("captured: fn {} [source |keep]; relay: fn {function} [function |keep]")
    bindLocal(scope, "source", keep)
    let relay = scopeGet(scope, "relay")
    let saved = relay.funcVal.methods[0].code.prepared
    check invoke(scopeGet(scope, "captured"), [], scope).funcVal == original.funcVal
    for fn in [original, keep]: check invoke(relay, [fn], scope).funcVal == fn.funcVal
    check relay.funcVal.methods[0].code.prepared == saved
    check calls == @[original.funcVal, original.funcVal, keep.funcVal]

  test "test_preparing_member_pipeline_inputs_does_not_read_the_host":
    var reads: seq[string]
    var current = functionValue(FunctionRef(meta: DictRef()))
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue =
      reads.add(key.strVal)
      current
    bindLocal(scope, "box", opaqueValue(host))
    discard vm.run("relay: fn {} [box.function |keep]")
    check reads.len == 0
    for fn in [current, keep]:
      current = fn
      check invoke(scopeGet(scope, "relay"), [], scope).funcVal == fn.funcVal
    check reads == @["function","function"]
