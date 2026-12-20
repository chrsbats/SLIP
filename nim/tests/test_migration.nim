{.define: slipTraceWork.}
import std/[json, os, strutils, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

suite "Python interpreter audit":
  setup:
    let vm = newEvaluator(parser, backgroundIO = false)
  teardown:
    vm.close()

  test "test_bound_code_owns_its_rows_and_reuses_edits_in_one_scope":
    scopeSet(vm.scope, "op", scopeGet(vm.root, "add"))
    let source = parseCode(parser, "op 10 3")
    let bound = bindCode(source, vm.scope)
    source.nodes[0].items[2] = intValue(8)
    let row = bound.nodes[0]
    check row.items[2].intVal == 3
    row.items[2] = intValue(4)
    check execute(bound, vm.scope).intVal == 14
    let saved = bound.prepared
    work = Work()
    check execute(bound, vm.scope).intVal == 14
    check bound.prepared == saved
    check work.preparedRows == 0 and work.copiedRows == 0
    let other = newScopeRef()
    scopeSet(other, "op", scopeGet(vm.root, "sub"))
    check execute(bound, other).intVal == 6
    row.items[2] = intValue(5)
    check execute(bound, other).intVal == 5
    check source.nodes[0].items[2].intVal == 8

  test "test_edit_does_not_turn_a_live_parameter_into_a_capture":
    scopeSet(vm.scope, "op", scopeGet(vm.root, "add"))
    let bound = bindCode(parseCode(parser, "op 10 3"), vm.scope, @["op"])
    bound.nodes[0].items[2] = intValue(4)
    check execute(bound, vm.scope).intVal == 14
    scopeSet(vm.scope, "op", scopeGet(vm.root, "sub"))
    check execute(bound, vm.scope).intVal == 6

  test "raw bindings and repeated literals own edits":
    check toJson(vm.run("""
      p: [1]; b: core-bind p (current-scope)
      row: b[0]; row[0]: 99
      #[b[0][0], core-execute b (current-scope), p[0][0]]
    """)) == %[99, 99, 1]
    discard vm.run("make: fn {} [[10 + 3]]; a: make; b: make")
    let a = scopeGet(vm.scope, "a").codeVal
    let b = scopeGet(vm.scope, "b").codeVal
    check a != b and a.original == b.original and a.original != nil
    check a.rows.len == 0 and b.rows.len == 0
    check vm.run("row: b[0]; row[2]: 4; core-execute b (current-scope)").intVal == 14
    check vm.run("core-execute a (current-scope)").intVal == 13
    check a.rows.len == 0

  test "test_call_boundaries_are_independent_of_arity":
    discard vm.run("all: fn {values...} [values]")
    let supplied = vm.run("all 1 2 mul 3").listVal.items
    check supplied.len == 4
    check supplied[2].funcVal == scopeGet(vm.root, "mul").funcVal
    check supplied[0].intVal == 1 and supplied[1].intVal == 2 and supplied[3].intVal == 3
    expect SlipTypeError: discard vm.run("add 1 2 mul 3")
    discard vm.run("op: |mul")
    for source in ["add 1 2 |mul 3", "(add 1 2) * 3", "1 + 2 * 3", "add 1 2 op 3"]:
      check vm.run(source).intVal == 9
    check vm.run("i: 5; i: + 1").intVal == 6

  test "test_count_error_follows_all_operand_effects_and_keeps_location":
    discard vm.run("mark: fn {n} [emit 'mark' n; n]")
    let error = vm.handleScript("add (mark 1) (mark 2) (mark 3)")
    check error.status == "err" and "Too many arguments" in error.errorMessage
    check toJson(error.errorToken)["line"] == %1
    check error.sideEffects.len == 4
    for i in 0..2: check toJson(error.sideEffects[i])["message"] == %(i + 1)

  test "test_lazy_forms_do_not_consume_a_pipe_as_an_operand":
    for source in ["true and +", "false and +", "false or *", "true or *", "if true |add"]:
      expect ValueError: discard vm.run(source)

  test "test_live_parameter_does_not_regroup_the_call":
    discard vm.run("op: |mul; bad: fn {op} [1 op 2]; f: fn {op} [1 |op 2]")
    check vm.run("f mul").intVal == 2
    let error = vm.handleScript("call bad #[core-function `mul`]")
    check "Expected a pipe" in error.errorMessage

  test "callable inputs are not invoked":
    discard vm.run("clock: fn {} [emit 'clock' 7; 7]; keep: fn {x} [return x]; via: |keep")
    for source in ["keep clock", "clock |keep", "clock via"]:
      check vm.run(source).funcVal == scopeGet(vm.scope, "clock").funcVal
    check vm.effects.len == 0
    check vm.run("(clock) |keep").intVal == 7
    check vm.effects.len == 1

  test "test_filter_consumes_the_value_that_passed":
    for source in ["players.hp[< 50]", "players.hp[< 50]: + 1", "~players.hp[< 50]"]:
      var reads = 0
      let player = dictValue()
      let hp = stringValue("hp")
      dictSet(player.dictVal, hp, getterValue(proc(frame: ScopeRef): SlipValue =
        inc reads
        intValue(if reads == 1: 10 else: 99)))
      scopeSet(vm.scope, "players", listValue(@[player]))
      let value = execute(bindCode(parseCode(parser, source), vm.scope), vm.scope)
      check reads == 1
      if source.startsWith("~"):
        check value.intVal == 10
        check not dictHas(player.dictVal, hp)
      elif source.endsWith("1"):
        check toJson(value) == %[11]
        check dictGet(player.dictVal, hp).intVal == 11
      else:
        check toJson(value) == %[10]
        check dictGet(player.dictVal, hp).kind == vkGet

  test "slice bounds run once per receiver":
    check toJson(vm.run("""
      rows: #[#{vals: #[1,2]}, #{vals: #[3,4]}]
      box: #{n: 0}; end: fn {} [box.n: + 1]
      values: rows.vals[:(end)]; #[values, box.n]
    """)) == %*[[1, 3, 4], 2]

  test "test_cycles_are_rejected_and_host_mutation_cannot_loop":
    for frame in [false, true]:
      let a = if frame: scopeValue() else: markScope(dictValue())
      let b = if frame: scopeValue() else: markScope(dictValue())
      bindLocal(vm.scope, "a", a)
      bindLocal(vm.scope, "b", b)
      expect ValueError: discard vm.run("inherit a a")
      discard vm.run("inherit a b")
      expect ValueError: discard vm.run("inherit b a")
      check scopeParent(b, vm.scope).kind == vkNone
      dictSet(b.scopeMetadata, stringValue("parent"), a)
      for source in ["a.missing", "has a 'missing'", "is-a a (scope #{})"]:
        let response = vm.handleScript(source)
        check "Cyclic" in response.errorMessage

  test "test_saved_parent_writes_stay_with_the_original_marker":
    let obj = fromJson(%*{"__slip__": {"type": "scope"}})
    let original = obj.scopeMetadata
    bindLocal(vm.scope, "obj", obj)
    discard vm.run("""
      Base: scope #{}
      saved: obj.meta
      obj.__slip__: #{type: 'scope'}
      saved.parent: Base
    """)
    check metaGet(original, "prototype").strVal == "Base"
    check metaGet(obj.scopeMetadata, "prototype").kind == vkNone

  test "test_scope_construction_and_field_collections_use_native_mappings":
    let raw = fromJson(%*{"hp": 10})
    bindLocal(vm.root, "raw", raw)
    check toJson(vm.run("""
      obj: scope raw
      #[len obj, core-len obj, keys obj, sort obj, map (fn {key} [key]) obj]
    """)) == %*[1, 1, ["hp"], ["hp"], ["hp"]]
    check scopeGet(vm.scope, "obj").dictVal == raw.dictVal
    check raw.scopeMetadata != nil and metaGet(raw.scopeMetadata, "parent").kind == vkNone
    check vm.run("run-with [hp: + 1] raw; raw.hp").intVal == 11
    check vm.run("plain: #{hp: 1}; run-with [hp: + 1] plain; plain.hp").intVal == 2

  test "test_assigned_dynamic_binder_shadows_the_same_names_as_a_plain_call":
    check vm.run("""
      target: core-function `core-add`
      work: fn {each} [
        ignored: each {target} #[core-function `core-sub`] [none]
        target 10 3
      ]
      work foreach
    """).intVal == 7

  test "test_dispatch_only_ranks_competitors_and_newest_wins_equal_scores":
    discard vm.run("pick: fn {x: int} ['first']; pick: fn {x: string} ['other']")
    work = Work()
    check vm.run("pick 1").strVal == "first"
    check work.rankings == 0
    check vm.run("pick: fn {x: int} ['latest']; pick 1").strVal == "latest"
    check work.rankings > 0
