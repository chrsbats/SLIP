{.define: slipTraceWork.}
import std/[json, os, strutils, tables, unittest]
import slip_nim
import slip_nim/library

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

suite "direct paths and retained query destinations":
  setup:
    let vm = newEvaluator(parser, backgroundIO = false)
    let frame = vm.scope
    template bound(source: string): CodeRef = bindCode(parseCode(parser, source), frame)
  teardown:
    vm.close()

  test "test_pluck_navigation_keeps_literal_and_computed_keys_distinct":
    let choices = [psPwd, psIdentity, psParent]
    var tokens: seq[SlipValue]
    for kind in choices:
      tokens.add(SlipValue(kind: vkPath, pathVal: PathRef(quoted:true, keys: @[PathSegment(kind:kind)])))
    let teams = listValue()
    for n in 1..2:
      let row = markScope(fromJson(%*{"hp":n}))
      dictSet(row.scopeMetadata,stringValue("parent"),markScope(fromJson(%*{"hp":n+100})))
      for i,key in tokens: dictSet(row.dictVal,key,fromJson(%*{"hp":n+10*(i+1)}))
      let team = dictValue()
      dictSet(team.dictVal,stringValue("row"),row)
      teams.listVal.items.add(team)
    let first = metaGet(teams.listVal.items[0].dictVal,"row")
    bindLocal(frame,"teams",teams)
    bindLocal(frame,"row",first)
    var count = 0
    bindLocal(frame,"choice",nativeFunction("choice",0,0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc count
        tokens[min(count-1,2)]))
    let update = bound("teams.row/../hp: + 1")
    let read = bound("teams.row.(choice).hp")
    check toJson(execute(update,frame)) == %[102,103]
    dictSet(first.scopeMetadata,stringValue("parent"),markScope(fromJson(%*{"hp":50})))
    check toJson(execute(update,frame)) == %[51,104]
    check toJson(vm.run("teams.row::hp")) == %[1,2]
    for expected in [%[11,12],%[21,22],%[51,104]]:
      check toJson(execute(read,frame)) == expected
    check vm.run("row.(choice).hp").intVal == 31 and count == 4

  test "test_initial_scope_key_does_not_classify_later_keys":
    let box = markScope(dictValue())
    bindLocal(frame,"box",box)
    for key in [intValue(7),pathValue("rows"),stringValue("rows")]:
      let rows = fromJson(%*[{"hp":1},{"hp":2}])
      dictSet(box.dictVal,scopeKey(key),rows)
      bindLocal(frame,"first",key)
      bindLocal(frame,"field",stringValue("hp"))
      let path = parseCode(parser,"box.(first).(field)").rows[0].items[0].pathVal
      if key.kind == vkString: path.keys.insert(PathSegment(kind:psPwd),1)
      check toJson(getPath(path,frame)) == %[1,2]
      check toJson(putPath(path,intValue(3),frame)) == %[3,3]
      check toJson(rows) == %*[{"hp":3},{"hp":3}]
      bindLocal(frame,"field",intValue(1))
      check getPath(path,frame).dictVal == rows.listVal.items[1].dictVal
      check putPath(path,intValue(9),frame).intVal == 9 and toJson(rows) == %*[{"hp":3},9]

  test "test_native_member_store_reuses_strings_and_normalizes_computed_paths":
    let box = scopeValue()
    box.scopeVal.target = dictValue().dictVal
    bindLocal(frame,"box",box)
    let direct = bound("box.first: data")
    let computed = bound("box.(field): data")
    for key in [stringValue("first"),stringValue("second"),pathValue("third"),intValue(4)]:
      let data = markScope(dictValue())
      bindLocal(frame,"field",key)
      bindLocal(frame,"data",data)
      let code = if valueEqual(key,stringValue("first")): direct else: computed
      check execute(code,frame).identity == data.identity
      check dictGet(box.scopeVal.target,scopeKey(key)).identity == data.identity
      let name = metaGet(data.scopeMetadata,"name")
      if key.kind == vkString: check valueEqual(name,key)
      else: check name.kind == vkNone

  test "test_member_store_classifies_receiver_once_for_naming_and_overloads":
    let backing = dictValue()
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue = dictGet(backing.dictVal, key)
    host.write = proc(key, value: SlipValue) = dictSet(backing.dictVal, key, value)
    var reads = 0
    host.contains = proc(key: SlipValue): bool =
      inc reads
      dictHas(backing.dictVal, key)
    for box in [scopeValue(),dictValue(),opaqueValue(host)]:
      let data = markScope(dictValue())
      bindLocal(frame, "box", box)
      bindLocal(frame, "data", data)
      let code = bound("box.slot: data; box.self: box; box.pick: fn {x} [x]; box.pick: fn {x: int} [x + 1]")
      discard execute(code, frame)
      check memberValue(box, stringValue("slot"), frame).dictVal == data.dictVal
      check valueEqual(memberValue(box, stringValue("self"), frame), box)
      let name = metaGet(data.scopeMetadata, "name")
      if box.kind == vkScope: check name.strVal == "slot"
      else: check name.kind == vkNone
      let pick = memberValue(box, stringValue("pick"), frame)
      check invoke(pick, [intValue(5)], frame).intVal == 6
      check invoke(pick, [stringValue("a")], frame).strVal == "a"
    check reads == 2

  test "test_parent_receiver_is_classified_once_per_lookup":
    for named in [false,true]:
      for parent in [scopeValue(),markScope(dictValue())]:
        let child = newScopeRef()
        bindLocal(child, "Base", parent)
        dictSet(child.meta, stringValue("parent"), if named: stringValue("Base") else: parent)
        replaceValue(parent, stringValue("value"), intValue(5))
        check scopeHas(child, "value")
        replaceValue(parent, stringValue("value"), intValue(7))
        check scopeGet(child, "value").intVal == 7
        discard remove(parent, stringValue("value"), child)
        check not scopeHas(child, "value")
        var missing: SlipValue
        check lookup(child, "value", missing) == nil and missing.kind == vkNone

  test "test_scope_enumeration_classifies_once_and_tracks_local_keys":
    let parent = newScopeRef()
    bindLocal(parent, "inherited", intValue(0))
    let data = markScope(dictValue())
    dictSet(data.scopeMetadata, stringValue("parent"), scopeRefValue(parent))
    for box in [scopeValue(parent),data,fromJson(%*{"__slip__":{"type":"scope"}})]:
      bindLocal(frame, "box", box)
      for i, key in ["first","second"]:
        replaceValue(box, stringValue(key), intValue(i+1))
        let expected = if i == 0: %["first"] else: %["first","second"]
        check toJson(vm.run("keys box")) == expected
        check toJson(vm.run("map (fn {k} [k]) box")) == expected
        check vm.run("len box").intVal == i+1

  test "test_callable_container_is_data_even_before_a_pipe":
    let keep = nativeFunction("keep", 1, 1,
      proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue = args[0])
    for data in [dictValue(),listValue()]:
      for row in [@[data],@[data,pipeValue(keep)]]:
        let code = bindCode(newCode(@[row]), frame)
        let value = execute(code, frame)
        if data.kind == vkDict: check value.dictVal == data.dictVal
        else: check value.listVal == data.listVal

  test "test_prepared_fields_follow_replaced_receivers":
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue =
      doAssert key.strVal == "name"
      stringValue("host")
    let code = bindCode(parseCode(parser, "entry.name: target.name"), frame, @["entry","target"])
    for (target,expected) in [(fromJson(%*{"name":"plain"}), %"plain"),
                              (fromJson(%*[{"name":"a"},{"name":"b"}]), %["a","b"]),
                              (opaqueValue(host), %"host")]:
      let entry = dictValue()
      bindLocal(frame, "entry", entry)
      bindLocal(frame, "target", target)
      check toJson(execute(code, frame)) == expected
      check toJson(entry) == %*{"name":expected}
    let entries = fromJson(%*[{},{}])
    bindLocal(frame, "entry", entries)
    check toJson(execute(code, frame)) == %["host","host"]
    check toJson(entries) == %*[{"name":"host"},{"name":"host"}]

  test "test_computed_pluck_preserves_original_keys_for_overridden_setters":
    let plain = markScope(dictValue())
    let custom = HostAccess(namesBindings: true)
    let target = dictValue()
    var writes: seq[(SlipValue,DictRef)]
    custom.write = proc(key, value: SlipValue) =
      writes.add((key,value.dictVal))
      dictSet(target.dictVal, stringValue("actual"), value)
    let rows = fromJson(%*[{},{}])
    dictSet(rows.listVal.items[0].dictVal, stringValue("stats"), plain)
    dictSet(rows.listVal.items[1].dictVal, stringValue("stats"), opaqueValue(custom))
    bindLocal(frame, "rows", rows)
    let code = bound("rows.stats.(field): data")
    for key in [stringValue("hp"),pathValue("mp"),intValue(4)]:
      let data = markScope(dictValue())
      bindLocal(frame, "field", key)
      bindLocal(frame, "data", data)
      let result = execute(code, frame).listVal.items
      check result.len == 2 and result[0].dictVal == data.dictVal and result[1].dictVal == data.dictVal
      check writes.len == 1
      let (original, stored) = writes.pop()
      check stored == data.dictVal and valueEqual(original, key)
      if key.kind == vkPath: check original.pathVal == key.pathVal
      check dictGet(plain.dictVal, scopeKey(key)).dictVal == data.dictVal
      check metaGet(target.dictVal, "actual").dictVal == data.dictVal
      let name = metaGet(data.scopeMetadata, "name")
      if key.kind == vkString: check name.strVal == "hp"
      else: check name.kind == vkNone

  test "test_native_delete_uses_prepared_names_and_invalidates_only_overlays":
    for expr in ["~box.hp","~box.(field)","~rows.hp","~rows.(field)"]:
      let rows = listValue(@[scopeValue(),scopeValue()])
      let box = rows.listVal.items[0]
      dictSet(box.scopeVal.meta, stringValue("lexical"), scopeRefValue(frame))
      for i, row in rows.listVal.items: bindLocal(row.scopeVal, "hp", intValue(i+1))
      var calls = 0
      bindLocal(frame, "field", nativeFunction("field", 0, 0,
        proc(args: seq[SlipValue]; caller: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          inc calls
          stringValue("hp")))
      bindLocal(frame, "box", box)
      bindLocal(frame, "rows", rows)
      check execute(bound(expr), frame).intVal == 1
      check calls == ord("field" in expr) and box.scopeVal.bindings.len == 0
      check rows.listVal.items[1].scopeVal.bindings.len == ord("rows" notin expr)

  test "test_slice_delete_retains_index_and_computed_key_kinds":
    let rows = listValue(@[markScope(dictValue()),markScope(dictValue())])
    for i, row in rows.listVal.items:
      dictSet(row.dictVal, intValue(7), intValue(2*i+1))
      dictSet(row.dictVal, stringValue("hp"), intValue(2*i+2))
    bindLocal(frame, "rows", rows)
    let code = bound("~rows[:].(field)")
    for i, key in [intValue(7),pathValue("hp")]:
      bindLocal(frame, "field", key)
      check execute(code, frame).intVal == i+1
    for row in rows.listVal.items: check row.dictVal.entries.len == 1

  test "negative steps delete the selected original list indexes":
    let rows = fromJson(%[1,2,3,4,5])
    bindLocal(frame, "rows", rows)
    bindLocal(frame, "key", selectorValue(PathSegment(kind: psSlice), -2))
    check vm.run("~rows[key]").intVal == 5
    check toJson(rows) == %[2,4]

  test "test_prepared_scalar_writes_never_select_destinations":
    let code = bindCode(parseCode(parser, "i: 5; i: i + 1; i: + 4"), frame, @["i"])
    work = Work()
    check execute(code, frame).intVal == 10 and scopeGet(frame, "i").intVal == 10
    check work.selections == 0 and work.locations == 0

  test "test_bound_names_use_the_known_frame_for_mapping_and_update_writes":
    discard vm.run("data: scope #{}; other: scope #{}; i: 3")
    for name in ["data", "other"]:
      scopeGet(frame, name).scopeMetadata.entries.del(keyOf(stringValue("name")))
    let code = bound("slot: data; [item]: #[other]; i: + 4")
    work = Work()
    check execute(code, frame).intVal == 7
    check work.selections == 0
    for name in ["slot", "item"]:
      check metaGet(scopeGet(frame, name).scopeMetadata, "name").strVal == name

  test "test_later_assignment_shadows_a_callable_only_at_its_own_location":
    discard vm.run("op: fn {} [42]")
    for assignment in ["op: 7; box.op: 8; .op: 9", "[op, box.op, .op]: #[7, 8, 9]"]:
      let code = bound("i: 0; while [i < 2] [previous: op; " & assignment &
                       "; i: + 1]; #[previous, op, box.op, .op]")
      let caller = newScopeRef(frame)
      bindLocal(caller, "box", dictValue())
      bindLocal(caller, ".", dictValue())
      check toJson(execute(code, caller)) == %[7,7,8,9]
      check vm.run("op").intVal == 42

  test "test_pluck_classifies_each_live_receiver_once":
    let code = bound("teams.players.hp")
    let single = fromJson(%*{"players": {"hp": 3}})
    let group = fromJson(%*{"players": [{"hp": 1}, {"hp": 2}]})
    bindLocal(frame, "teams", listValue(@[group, single]))
    work = Work()
    check toJson(execute(code, frame)) == %[1,2,3]
    check work.selections == 1
    bindLocal(frame, "teams", single)
    check execute(code, frame).intVal == 3 and work.selections == 1

  test "test_prepared_pluck_reuses_field_names_through_reads_and_stores":
    for pair in [("teams.players.stats.hp", ""), ("teams.players.(field).hp", "stats"),
                 ("teams.players.stats.(field)", "hp")]:
      var calls = 0
      bindLocal(frame, "field", nativeFunction("field", 0, 0,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          inc calls
          stringValue(pair[1])))
      let read = bound(pair[0])
      let write = bound(pair[0] & ": #[7, 8, 9]")
      let update = bound(pair[0] & ": + 1")
      let broadcast = bound(pair[0] & ": data")
      let stats = scopeValue()
      bindLocal(stats.scopeVal, "hp", intValue(2))
      bindLocal(frame, "stats", stats)
      discard vm.run("teams: #[#{players: #[#{stats: #{hp: 1}}, #{stats: stats}]}, #{players: #{stats: #{hp: 3}}}]")
      let data = markScope(dictValue())
      bindLocal(frame, "data", data)
      work = Work()
      check toJson(execute(read, frame)) == %[1,2,3]
      check toJson(execute(write, frame)) == %[7,8,9]
      check toJson(execute(update, frame)) == %[8,9,10]
      discard execute(broadcast, frame)
      check work.preparedRows == 0 and calls == (if pair[1] == "": 0 else: 4)
      for item in vm.run("teams.players.stats.hp").listVal.items:
        check item.dictVal == data.dictVal
      check metaGet(data.scopeMetadata, "name").strVal == "hp"
      bindLocal(frame, "teams", fromJson(%*[{"players":{"stats":{"hp":42}}}]))
      check toJson(execute(read, frame)) == %[42]

  test "test_filtered_pluck_preserves_field_and_index_destinations":
    for key in ["hp", "(field)"]:
      var calls = 0
      bindLocal(frame, "field", nativeFunction("field", 0, 0,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          inc calls
          stringValue("hp")))
      let a = scopeValue()
      let b = scopeValue()
      let left = scopeValue()
      let right = scopeValue()
      bindLocal(left.scopeVal, "hp", intValue(1))
      bindLocal(right.scopeVal, "hp", fromJson(%[1,10]))
      bindLocal(frame, "rows", listValue(@[left,right]))
      bindLocal(frame, "a", a)
      bindLocal(frame, "b", b)
      let answer = execute(bound("rows." & key & "[< 3]: #[a, b]"), frame)
      check calls == ord(key != "hp")
      check answer.listVal.items[0].scopeVal == a.scopeVal and answer.listVal.items[1].scopeVal == b.scopeVal
      check scopeGet(left.scopeVal, "hp").scopeVal == a.scopeVal
      let items = scopeGet(right.scopeVal, "hp").listVal.items
      check items[0].scopeVal == b.scopeVal and items[1].intVal == 10
      check metaGet(a.scopeVal.meta, "name").strVal == "hp"
      check not dictHas(b.scopeVal.meta, stringValue("name"))

  test "test_mixed_pluck_reads_computed_field_once_per_execution":
    var reads = 0
    bindLocal(frame, "field", nativeFunction("field", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc reads
        stringValue(if reads == 1: "stats" else: "bonus")))
    bindLocal(frame, "teams", fromJson(%*[{"players":[{"stats":{"hp":1},"bonus":{"hp":0}},
                                                      {"stats":{"hp":2},"bonus":{"hp":0}}]}]))
    let code = bound("teams.players.(field).hp: + 3")
    check toJson(execute(code, frame)) == %[4,5]
    check toJson(execute(code, frame)) == %[3,3] and reads == 2
    check toJson(vm.run("#[teams.players.stats.hp, teams.players.bonus.hp]")) == %*[[4,5],[3,3]]

  test "test_chained_receiver_reads_once_and_rejects_writes_before_reading":
    var reads: seq[string]
    let second = getterValue(proc(scope: ScopeRef): SlipValue =
      reads.add("second")
      scopeGet(scope, "current"))
    let target = dictValue()
    dictSet(target.dictVal, stringValue("ref"), getterValue(proc(scope: ScopeRef): SlipValue =
      reads.add("first")
      second))
    bindLocal(frame, "entry", dictValue())
    bindLocal(frame, "target", target)
    let code = bound("entry.name: target.ref.name")
    for name in ["Jo", "Pat"]:
      bindLocal(frame, "current", fromJson(%*{"name":name}))
      check execute(code, frame).strVal == name
      check toJson(scopeGet(frame, "entry")) == %*{"name":name}
      check reads == @["first", "second"]
      reads.setLen(0)
    for source in ["target.ref.name: 'new'", "target.ref.name: + 1", "~target.ref.name"]:
      let answer = vm.handleScript(source)
      check answer.status == "err" and "read-only" in answer.errorMessage
    check reads.len == 0 and toJson(scopeGet(frame, "current")) == %*{"name":"Pat"}

  test "test_membership_checks_presence_without_reading_values":
    for data in [dictValue(), scopeValue()]:
      var reads = 0
      replaceValue(data, stringValue("present"), getterValue(proc(scope: ScopeRef): SlipValue =
        inc reads
        noneValue()))
      bindLocal(frame, "data", data)
      for key in ["present", "missing"]:
        for source in ["has data '" & key & "'", "'" & key & "' in data"]:
          check vm.run(source).boolVal == (key == "present")
      check reads == 0

    for names in [false, true]:
      var checked: seq[string]
      let host = HostAccess(namesBindings: names)
      host.contains = proc(key: SlipValue): bool =
        checked.add(key.strVal)
        key.strVal == "present"
      host.read = proc(key: SlipValue): SlipValue =
        raise newException(AssertionDefect, "membership fetched a value")
      bindLocal(frame, "data", opaqueValue(host))
      for key in ["present", "missing"]:
        for source in ["has data '" & key & "'", "'" & key & "' in data"]:
          checked.setLen(0)
          check vm.run(source).boolVal == (key == "present")
          check checked == @[key]

  test "test_native_membership_prefix_pipe_and_core_binding":
    for root in [libraryScope(parser), vm.root]:
      let code = parseCode(parser, """
        data: #{present: none, disabled: false}
        #[has data 'present', data |has 'disabled', core-has data 'missing',
          'present' in data, 'missing' in data]
      """)
      check toJson(execute(code, newScopeRef(root))) == %[true,true,false,true,false]
      for name in ["has", "contains"]:
        check scopeGet(root, name).funcVal == scopeGet(root, "core-" & name).funcVal
      check root.localHas("in") and not root.localHas("core-in")
      for name in root.bindings.keys: check '?' notin name and "has-key" notin name

  test "test_bare_native_core_exposes_membership":
    let root = libraryScope(parser)
    check execute(parseCode(parser, "has #{present: none} 'present'"), newScopeRef(root)).boolVal
    for name in ["has", "contains"]:
      check scopeGet(root, name).funcVal == scopeGet(root, "core-" & name).funcVal
    for name in root.bindings.keys: check '?' notin name

  test "test_ordinary_nested_paths_do_not_enter_selection":
    discard vm.run("obj: #{child: #{hp: 10}}; field: 'hp'; index: 0; rows: #[#{hp: 10}]")
    work = Work()
    for pair in [("obj.child.hp",10), ("obj.child.hp: 20",20), ("obj.child.hp: + 2",22),
                 ("~obj.child.hp",22), ("obj.child.(field): 10",10), ("obj.child.(field)",10),
                 ("~obj.child.(field)",10), ("rows[index].hp",10), ("rows[index].hp: 20",20),
                 ("~rows[index].hp",20)]:
      check vm.run(pair[0]).intVal == pair[1]
    check toJson(vm.run("obj.child")) == newJObject() and work.selections == 0

  test "test_slice_write_reuses_bound_slice_and_preserves_targets":
    var calls: seq[int]
    bindLocal(frame, "probe", nativeFunction("probe", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add(args[0].intVal)
        args[0]))
    for pair in [(": #[7]", %*[{"n":0},7]), (".n: + 4", %*[{"n":0},{"n":5},{"n":6}])]:
      let rows = fromJson(%*[{"n":0},{"n":1},{"n":2}])
      bindLocal(frame, "rows", rows)
      let code = bound("rows[(probe 1):(probe 3)]" & pair[0])
      work = Work()
      discard execute(code, frame)
      check calls == @[1,3] and toJson(rows) == pair[1] and work.preparedRows == 0
      calls.setLen(0)

  test "test_selection_reuses_keys_and_reads_live_operands":
    for prefix in ["rows", "teams.rows"]:
      for suffix in ["[.hp < limit]", "[index]", ".(index)", "[:(end)]"]:
        discard vm.run("rows: #[#{hp: 2}, #{hp: 8}]; teams: #[#{rows: rows}]; limit: 5; index: 0; end: 1")
        let code = bound(prefix & suffix & ".hp")
        work = Work()
        let first = toJson(execute(code, frame))
        bindLocal(frame, "limit", intValue(10))
        bindLocal(frame, "index", intValue(1))
        bindLocal(frame, "end", intValue(2))
        let second = toJson(execute(code, frame))
        check work.preparedRows == 0
        if "index" in suffix:
          check (first, second) == (if prefix == "rows": (%2, %8) else: (%[2], %[8]))
        else: check (first, second) == (%[2], %[2,8])

  test "test_bound_destinations_follow_the_invocation_frame":
    let assign = bound("[hp, .hp, /hp]: #[1, 2, 3]")
    let deletes = [bound("~hp"), bound("~.hp"), bound("~/hp")]
    for _ in 0..1:
      let root = newScopeRef()
      let caller = newScopeRef(root)
      bindLocal(caller, ".", dictValue())
      check toJson(execute(assign, caller)) == %[1,2,3]
      check caller.bindings.len == 2 and caller.localGet("hp").intVal == 1
      check toJson(caller.localGet(".")) == %*{"hp":2}
      check root.bindings.len == 1 and root.localGet("hp").intVal == 3
      for i, code in deletes: check execute(code, caller).intVal == i+1
      check caller.bindings.len == 1 and root.bindings.len == 0
      check toJson(caller.localGet(".")) == newJObject()

  test "test_empty_root_destination_fails_at_execution":
    for source in ["/: 5", "~/"]:
      let code = bound(source)
      try:
        discard execute(code, frame)
        fail()
      except KeyError as error: check "Empty write path" in error.msg

  test "test_direct_delete_binds_without_selection_and_runs_options_afterward":
    var events: seq[bool]
    bindLocal(frame, "hp", intValue(3))
    bindLocal(frame, "note", nativeFunction("note", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        events.add(scopeHas(scope, "hp"))))
    work = Work()
    let code = bound("~hp#(note: note)")
    check execute(code, frame).intVal == 3
    expect KeyError: discard execute(code, frame)
    check events == @[false] and work.locations == 0

  test "test_slice_after_pluck_evaluates_live_bounds_per_receiver":
    let rows = fromJson(%*[{"vals":[1]}, {"vals":[2]}])
    var calls: seq[int]
    bindLocal(frame, "rows", rows)
    bindLocal(frame, "end", nativeFunction("end", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        let values = metaGet(rows.listVal.items[calls.len].dictVal, "vals").listVal
        calls.add(values.items[0].intVal)
        values.items.add(intValue(0))
        intValue(values.items.len)))
    check toJson(execute(bound("rows.vals[1:(end)]: #[7, 8]"), frame)) == %[7,8]
    check calls == @[1,2] and toJson(rows) == %*[{"vals":[1,7]}, {"vals":[2,8]}]

  test "test_computed_pluck_evaluates_key_once":
    var calls = 0
    bindLocal(frame, "key", nativeFunction("key", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc calls
        stringValue(if calls == 1: "hp" else: "mana")))
    for entry in [("objects[key]", %[1], 1), ("objects[key]: 77", %[77], 77),
                  ("objects[key]: + 2", %[3], 3), ("~objects[key]", %1, 0)]:
      calls = 0
      let objects = fromJson(%*[{"hp":1,"mana":9}])
      bindLocal(frame, "objects", objects)
      discard vm.run("probe: fn {} [" & entry[0] & "]")
      check toJson(invoke(scopeGet(frame, "probe"), [], frame)) == entry[1]
      check calls == 1
      let remaining = if entry[2] == 0: %*{"mana":9} else: %*{"hp":entry[2],"mana":9}
      check toJson(objects) == %[remaining]

  test "test_scalar_filter_keeps_the_already_read_value":
    var reads = 0
    let obj = dictValue()
    dictSet(obj.dictVal, stringValue("hp"), getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(10)))
    bindLocal(frame, "obj", obj)
    check toJson(vm.run("obj.hp[< 50]")) == %[10] and reads == 1

  test "test_scalar_filter_after_a_computed_key_keeps_its_original_target":
    discard vm.run("rows: #[10, 90]; index: 0")
    check toJson(vm.run("rows[index][< 50]")) == %[10]
    check toJson(vm.run("rows[index][< 50]: + 5")) == %[15]
    check toJson(scopeGet(frame, "rows")) == %[15,90]

  test "test_syntax_descriptors_become_getters":
    for pair in [("#[1, 2 + 3]", %[1,5]), ("#{answer: 2 + 3}", %*{"answer":5}),
                 ("\"answer {{2 + 3}}\"", %"answer 5"), ("(2 + 3)", %5)]:
      let source = parseCode(parser, pair[0])
      let code = bindCode(source, frame)
      check code.prepared.expressions[0][0].kind == vkGet and source.rows[0].items[0].kind != vkGet
      check toJson(execute(code, frame)) == pair[1]

  test "test_grouped_function_results_stay_values_when_used_as_arguments":
    let fn = vm.run("identity: fn {value} [return value]; identity (fn {} [7])")
    check fn.isFunction and invoke(fn, [], frame).intVal == 7

  test "test_native_calls_need_no_runtime_signature_interpretation":
    var calls: seq[(int, ScopeRef)]
    let fn = nativeFunction("contextual", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add((args[0].intVal, scope))
        intValue(args[0].intVal + 1))
    bindLocal(frame, "contextual", fn)
    let code = bound("contextual 10")
    check code.prepared.expressions[0][0].funcVal == fn.funcVal
    work = Work()
    for _ in 0..1: check execute(code, frame).intVal == 11
    check calls == @[(10, frame), (10, frame)] and work.preparedRows == 0

  test "test_dynamic_assignment_stores_evaluated_function_data":
    var calls = 0
    let fn = nativeFunction("value", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc calls
        intValue(7))
    bindLocal(frame, "values", listValue(@[fn]))
    check vm.run("call 'saved:' values").funcVal == fn.funcVal
    check scopeGet(frame, "saved").funcVal == fn.funcVal and calls == 0

  test "test_computed_selection_can_change_from_query_to_slice":
    var bounds: seq[int]
    bindLocal(frame, "record", nativeFunction("record", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        bounds.add(args[0].intVal)
        args[0]))
    let predicate = selectorValue(PathSegment(kind: psFilter, expression: bound(".hp < 5")))
    let slice = selectorValue(PathSegment(kind: psSlice, first: bound("record 1"), last: bound("record 2")))
    for prefix in ["rows", "teams.rows"]:
      let rows = fromJson(%*[{"hp":1},{"hp":10}])
      bindLocal(frame, "rows", rows)
      discard vm.run("teams: #[#{rows: rows}, #{rows: #[#{hp: 2}, #{hp: 20}]}]")
      var reads = 0
      bindLocal(frame, "key", nativeFunction("key", 0, 0,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          inc reads
          if reads == 1: predicate else: slice))
      let code = bound(prefix & "[key].hp: + 1")
      bounds.setLen(0)
      work = Work()
      check toJson(execute(code, frame)) == (if prefix == "rows": %[2] else: %[2,3])
      check bounds.len == 0
      check toJson(execute(code, frame)) == (if prefix == "rows": %[11] else: %[11,21])
      check bounds == (if prefix == "rows": @[1,2] else: @[1,2,1,2])
      check toJson(rows) == %*[{"hp":2},{"hp":11}]
      check reads == 2 and work.preparedRows == 0

  test "test_computed_key_can_change_from_index_to_native_slice":
    let rows = fromJson(%*[{"hp":2},{"hp":8},{"hp":9}])
    bindLocal(frame, "rows", rows)
    bindLocal(frame, "key", intValue(1))
    let code = bound("rows[key].hp: + 1")
    check execute(code, frame).intVal == 9
    bindLocal(frame, "key", selectorValue(PathSegment(kind: psSlice), 2))
    check toJson(execute(code, frame)) == %[3,10]
    check toJson(rows) == %*[{"hp":3},{"hp":9},{"hp":10}]
    bindLocal(frame, "key", selectorValue(PathSegment(kind: psSlice), -2))
    check toJson(vm.run("rows[key].hp")) == %[10,3]
    expect ValueError: discard selectorValue(PathSegment(kind: psSlice), 0)

  test "test_query_extension_does_not_reread_its_host_prefix":
    var reads: seq[string]
    let players = fromJson(%*[{"hp":10},{"hp":90}])
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue =
      reads.add(key.strVal)
      players
    bindLocal(frame, "obj", opaqueValue(host))
    check toJson(vm.run("obj.players[.hp < 50].hp")) == %[10]
    check reads == @["players"]
    reads.setLen(0)
    check toJson(vm.run("obj.players[.hp < 50].hp: + 5")) == %[15]
    check reads == @["players"] and toJson(players) == %*[{"hp":15},{"hp":90}]

  test "test_member_store_honors_overridden_setter_after_receiver_replacement":
    let first = scopeValue()
    bindLocal(frame, "box", first)
    let original = markScope(dictValue())
    bindLocal(frame, "data", original)
    let code = bound("box.slot: data")
    discard execute(code, frame)
    let host = HostAccess(namesBindings: true)
    let target = dictValue()
    var writes: seq[(string, DictRef)]
    host.write = proc(key, value: SlipValue) =
      writes.add((key.strVal, value.dictVal))
      dictSet(target.dictVal, stringValue("actual"), value)
    bindLocal(frame, "box", opaqueValue(host))
    let data = markScope(dictValue())
    bindLocal(frame, "data", data)
    check execute(code, frame).dictVal == data.dictVal
    check writes == @[("slot", data.dictVal)]
    check target.dictVal.entries.len == 1 and metaGet(target.dictVal, "actual").dictVal == data.dictVal
    check scopeGet(first.scopeVal, "slot").dictVal == original.dictVal
    check metaGet(data.scopeMetadata, "name").strVal == "slot"

  test "test_vector_delete_honors_each_accessor_in_reverse_order":
    var events: seq[string]
    var key: SlipValue
    let code = bound("~rows[:].(field)")
    proc row(n: int; data: DictRef): SlipValue =
      let host = HostAccess()
      host.read = proc(k: SlipValue): SlipValue =
        doAssert valueEqual(k, key)
        if n != 2: events.add("get" & $n)
        intValue(dictGet(data, scopeKey(k)).intVal + (if n != 2: 10 else: 0))
      host.delete = proc(k: SlipValue) =
        doAssert valueEqual(k, key)
        if n != 1: events.add("del" & $n)
        data.entries.del(keyOf(scopeKey(k)))
      opaqueValue(host)
    for field in [stringValue("hp"), intValue(7), pathValue("hp")]:
      key = field
      bindLocal(frame, "field", field)
      let rows = listValue()
      var tables: seq[DictRef]
      for n in 1..3:
        let data = DictRef()
        dictSet(data, scopeKey(key), intValue(n))
        tables.add(data)
        rows.listVal.items.add(row(n, data))
      bindLocal(frame, "rows", rows)
      check execute(code, frame).intVal == 11
      check events == @["get3","del3","del2","get1"]
      for data in tables: check data.entries.len == 0
      events.setLen(0)

  test "test_delete_follows_a_path_literal_edited_during_lookup":
    let key = pathValue("a")
    let data = fromJson(%*{"a":1,"b":2})
    let host = HostAccess()
    host.read = proc(k: SlipValue): SlipValue =
      let name = scopeKey(k)
      key.pathVal.keys[0].name = "b"
      dictGet(data.dictVal, name)
    host.delete = proc(k: SlipValue) = data.dictVal.entries.del(keyOf(scopeKey(k)))
    bindLocal(frame, "box", opaqueValue(host))
    bindLocal(frame, "field", key)
    check vm.run("~box.(field)").intVal == 1
    check toJson(data) == %*{"a":1}

  test "test_vector_update_shares_the_literal_but_reads_its_current_name":
    let key = pathValue("a")
    let first = fromJson(%*{"a":1})
    let second = scopeValue()
    bindLocal(second.scopeVal, "a", intValue(2))
    bindLocal(second.scopeVal, "b", intValue(7))
    let host = HostAccess()
    var writes: seq[PathRef]
    host.read = proc(k: SlipValue): SlipValue = dictGet(first.dictVal, scopeKey(k))
    host.write = proc(k, value: SlipValue) =
      writes.add(k.pathVal)
      dictSet(first.dictVal, scopeKey(k), value)
      k.pathVal.keys[0].name = "b"
    bindLocal(frame, "rows", listValue(@[opaqueValue(host),second]))
    bindLocal(frame, "field", key)
    check toJson(execute(bound("rows[:].(field): + 1"), frame)) == %[2,8]
    check writes == @[key.pathVal]
    check scopeGet(second.scopeVal, "a").intVal == 2 and scopeGet(second.scopeVal, "b").intVal == 8
