{.define: slipTraceWork.}
import std/[json, os, strutils, tables, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

suite "native host graph and prototype ownership":
  setup:
    var raw = dictValue()
    var loads: seq[string]
    let loader = nativeFunction("host-data", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        if args[0].kind == vkString: loads.add(args[0].strVal)
        raw)
    let vm = newEvaluator(parser, hostData = loader, backgroundIO = false)
    let child = fromJson(%*{"hp": 10})
    let items = fromJson(%*[{"hp": 1}, {"hp": 2}])
    dictSet(raw.dictVal, stringValue("child"), child)
    dictSet(raw.dictVal, stringValue("items"), items)
    bindLocal(vm.root, "raw", raw)
  teardown:
    vm.close()

  test "test_marker_lookup_honors_custom_containment_before_get":
    let marker = fromJson(%*{"type":"scope"})
    let hidden = HostAccess()
    var events: seq[string]
    hidden.contains = proc(key: SlipValue): bool =
      events.add("has " & key.strVal)
      key.strVal != "meta"
    hidden.read = proc(key: SlipValue): SlipValue =
      events.add("read " & key.strVal)
      doAssert key.strVal == "__slip__"
      marker
    check scopeMetadata(hidden) == marker.dictVal
    check events == @["has meta","has __slip__","read __slip__"]

  test "test_custom_bindings_control_visibility_and_can_change_the_overlay":
    let data = fromJson(%*{"__slip__":{"type":"scope","prototype":"Person"}})
    let outer = scopeValue()
    let inner = scopeValue()
    let root = newScopeRef()
    let frame = newScopeRef(root)
    bindLocal(root,"Person",outer)
    var events: seq[string]
    var visible = false
    var value = inner
    bindLocal(frame,"Person",getterValue(proc(scope: ScopeRef): SlipValue =
      events.add("contains")
      if not visible: raise newException(KeyError,"hidden")
      events.add("read")
      dictSet(scope.meta,stringValue("lexical"),scopeRefValue(root))
      value))
    check scopeParent(data,frame).identity == outer.identity and events == @["contains"]
    visible = true
    check scopeParent(data,frame).identity == inner.identity and events == @["contains","contains","read"]
    frame.meta.entries.del(keyOf(stringValue("lexical")))
    value = noneValue()
    check scopeParent(data,frame).identity == outer.identity

  test "test_dict_marker_lookup_is_lazy_and_follows_live_precedence":
    let runtime = fromJson(%*{"parent":nil})
    let stored = fromJson(%*{"type":"bad"})
    dictSet(raw.dictVal,stringValue("meta"),runtime)
    dictSet(raw.dictVal,stringValue("__slip__"),stored)
    check raw.scopeMetadata == runtime.dictVal
    runtime.dictVal.entries.clear()
    dictSet(stored.dictVal,stringValue("type"),stringValue("scope"))
    check raw.scopeMetadata == stored.dictVal
    raw.dictVal.entries.del(keyOf(stringValue("meta")))
    check raw.scopeMetadata == stored.dictVal
    dictSet(stored.dictVal,stringValue("type"),stringValue("bad"))
    expect ValueError: discard raw.scopeMetadata
    raw.dictVal.entries.clear()
    check raw.scopeMetadata == nil

  test "test_stored_metadata_writes_and_saved_metadata_keep_their_objects":
    raw = fromJson(%*{"__slip__":{"type":"scope","prototype":"Person"},"hp":10})
    let marker = raw.scopeMetadata
    let answer = vm.handleScript("""
      Person: scope #{kind: 'person'}
      Monster: scope #{kind: 'monster'}
      data: host-object 'item'
      saved-meta: data.meta
      data.meta.parent: Monster
      data.kind
    """)
    check answer.status == "ok" and answer.value.strVal == "monster"
    check metaGet(marker,"prototype").strVal == "Monster"
    check toJson(vm.run("""
      data.__slip__: #{type: 'scope', prototype: 'Person'}
      #[saved-meta.parent = Monster, data.meta.parent = Person]
    """)) == %[true,true]
    check scopeGet(vm.scope,"saved-meta").dictVal.reflection.marker == marker
    check raw.scopeMetadata != marker

  test "test_scope_key_operations_do_not_fetch_field_values":
    for box in [markScope(dictValue()),fromJson(%*{"__slip__":{"type":"scope"}})]:
      dictSet(box.dictVal,stringValue("hp"),getterValue(proc(scope: ScopeRef): SlipValue =
        raise newException(ValueError,"unexpected read")))
      bindLocal(vm.root,"data",box)
      let result = vm.run("#[keys data, len data, has data 'hp', map (fn {key} [key]) data]")
      check toJson(result) == %*[["hp"],1,true,["hp"]]

  test "test_inherited_read_respects_live_prototypes_and_lookup_overrides":
    let data = fromJson(%*{"__slip__":{"type":"scope","prototype":"Base"}})
    let frame = newScopeRef()
    let base = scopeValue()
    var reads = 0
    bindLocal(base.scopeVal,"hp",getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(7+1)))
    bindLocal(frame,"Base",base)
    let parent = markScope(dictValue())
    dictSet(parent.scopeMetadata,stringValue("parent"),data)
    dictSet(frame.meta,stringValue("parent"),parent)
    let reflected = memberValue(data,stringValue("meta"),frame)
    check memberValue(reflected,stringValue("parent"),frame).identity == base.identity
    check dereference(scopeGet(frame,"hp"),frame).intVal == 8
    let replacement = markScope(fromJson(%*{"hp":10}))
    bindLocal(frame,"Base",replacement)
    check scopeGet(frame,"hp").intVal == 10 and reads == 1
    check memberValue(reflected,stringValue("parent"),frame).identity == replacement.identity
    expect KeyError: discard memberValue(data,stringValue("__slip__"),frame)

  test "test_prototype_lookup_probes_each_dictionary_once_and_stays_live":
    let data = fromJson(%*{"__slip__":{"type":"scope","prototype":"Person"}})
    let outer = newScopeRef()
    let frame = newScopeRef(outer)
    let first = scopeValue()
    let second = scopeValue()
    bindLocal(outer,"Person",first)
    prototypeProbes = 0
    check scopeParent(data,frame).identity == first.identity and prototypeProbes == 2
    bindLocal(frame,"Person",second)
    prototypeProbes = 0
    check scopeParent(data,frame).identity == second.identity and prototypeProbes == 1
    bindLocal(frame,"Person",noneValue())
    expect ValueError: discard scopeParent(data,frame)
    dictSet(frame.meta,stringValue("lexical"),scopeRefValue(outer))
    check scopeParent(data,frame).identity == first.identity
    bindLocal(outer,"Person",second)
    check scopeParent(data,frame).identity == second.identity

  test "test_stored_parent_reads_visible_names_once_per_assignment":
    for preferred in [noneValue(),stringValue("Person")]:
      let person = markScope(dictValue())
      let alias = markScope(dictValue())
      dictSet(person.scopeMetadata,stringValue("name"),preferred)
      dictSet(alias.scopeMetadata,stringValue("type-id"),metaGet(person.scopeMetadata,"type-id"))
      let outer = newScopeRef()
      let inner = newScopeRef(outer)
      bindLocal(outer,"Person",person)
      bindLocal(outer,"Other",alias)
      bindLocal(inner,"Person",markScope(dictValue()))
      let data = fromJson(%*{"__slip__":{"type":"scope"}})
      let view = memberValue(data,stringValue("meta"),inner)
      replaceValue(view,stringValue("parent"),person)
      check metaGet(data.scopeMetadata,"prototype").strVal == "Other"
      check scopeParent(data,inner).identity == alias.identity
      outer.bindings.del("Other")
      expect ValueError: replaceValue(view,stringValue("parent"),person)
      check metaGet(data.scopeMetadata,"prototype").strVal == "Other"
      bindLocal(inner,"Person",alias)
      replaceValue(view,stringValue("parent"),person)
      check metaGet(data.scopeMetadata,"prototype").strVal == "Person"
      check scopeParent(data,inner).identity == alias.identity

  test "test_stored_parent_prefers_its_name_and_skips_overlay_data_fields":
    let person = markScope(dictValue())
    let outer = newScopeRef()
    let frame = newScopeRef(outer)
    dictSet(frame.meta,stringValue("lexical"),scopeRefValue(outer))
    for name in ["Alias","Person"]:
      bindLocal(outer,name,person)
      bindLocal(frame,name,stringValue("data"))
    let data = fromJson(%*{"__slip__":{"type":"scope"}})
    let view = memberValue(data,stringValue("meta"),frame)
    for (name,expected) in [(stringValue("Person"),"Person"),(noneValue(),"Alias")]:
      dictSet(person.scopeMetadata,stringValue("name"),name)
      replaceValue(view,stringValue("parent"),person)
      check metaGet(data.scopeMetadata,"prototype").strVal == expected
      check scopeParent(data,frame).identity == person.identity

  test "test_public_package_has_one_runtime_identity_and_parses_interpolation":
    let code: CodeRef = parseCode(parser, "42")
    let language: ScopeRef = vm.root
    check vm.scope.parent == language and vm.runCode(code).intVal == 42
    let answer = vm.handleScript("\"answer {{40 + 2}}\"")
    check answer.status == "ok" and answer.value.strVal == "answer 42"

  test "test_configuration_separates_language_and_object_lookups":
    let answer = vm.handleScript("""
      Character: scope #{hp: 100}
      Player: scope #{} |inherit Character
      p: create Player [hp: hp + 20; roll: random-int 7 7; print hp]
    """)
    require answer.status == "ok"
    let player = scopeGet(vm.scope,"p")
    check player.dictVal.entries.len == 3 and player.scopeMetadata != nil
    check metaGet(player.dictVal,"hp").intVal == 120 and metaGet(player.dictVal,"roll").intVal == 7
    check scopeParent(player,vm.scope).identity == scopeGet(vm.scope,"Player").identity
    check metaGet(scopeGet(vm.scope,"Character").dictVal,"hp").intVal == 100
    check toJson(listValue(answer.sideEffects)) == %*[{"topics":["stdout"],"message":120}]

  test "test_configured_methods_keep_live_fields_and_shadow_prototypes":
    discard vm.run("""
      Prototype: scope #{}
      Prototype.read: fn {offset} [offset]
      p: create Prototype [hp: 10; read: fn {offset} [hp + offset]]
      p.hp: 20
    """)
    let original = metaGet(scopeGet(vm.scope,"Prototype").dictVal,"read")
    check invoke(metaGet(scopeGet(vm.scope,"p").dictVal,"read"),[intValue(2)],vm.scope).intVal == 22
    check invoke(original,[intValue(2)],vm.scope).intVal == 2 and original.funcVal.methods.len == 1

  test "test_detached_signatures_copy_records_but_keep_prototype_identity":
    discard vm.run("""
      Character: scope #{}
      describe: fn {person: Character} ['typed']
      adapter: fn (sig (get-sig describe)) ['adapted']
      p: create Character
    """)
    let describe = scopeGet(vm.scope,"describe")
    let original = describe.funcVal.methods[0].sig
    let description = invoke(scopeGet(vm.root,"get-sig"),[describe],vm.scope)
    let copied = invoke(scopeGet(vm.root,"sig"),[description],vm.scope).sigVal
    check copied.params[0].annotation.identity == scopeGet(vm.scope,"Character").identity
    copied.params[0].name = "other"
    check description.sigVal.params[0].name == "person"
    description.sigVal.params[0].name = "changed"
    check original.params[0].name == "person"
    let adapter = scopeGet(vm.scope,"adapter")
    check invoke(adapter,[scopeGet(vm.scope,"p")],vm.scope).strVal == "adapted"
    try:
      discard invoke(adapter,[dictValue()],vm.scope)
      fail()
    except SlipTypeError as e: check "No matching method" in e.msg

  test "test_partial_is_reusable_and_retains_bound_value_identity":
    let state = fromJson(%*{"total":0})
    var seen: seq[DictRef]
    bindLocal(vm.scope,"state",state)
    bindLocal(vm.scope,"collect",nativeFunction("collect",2,2,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        let target = args[0].dictVal
        seen.add(target)
        result = intValue(metaGet(target,"total").intVal + args[1].intVal)
        dictSet(target,stringValue("total"),result)))
    check toJson(vm.run("accumulate: partial collect state; #[accumulate 2, accumulate 3]")) == %[2,5]
    check seen == @[state.dictVal,state.dictVal]
    check invoke(scopeGet(vm.scope,"accumulate"),[intValue(4)],vm.scope).intVal == 9

  test "test_composition_calls_from_right_to_left_in_the_calling_scope":
    check toJson(vm.run("""
      double: fn {value} [value * 2]
      increment: partial core-add 1
      pipeline: compose double increment
      #[pipeline 3, pipeline 5]
    """)) == %[8,12]

  test "test_run_with_reads_host_context_after_lexical_lookup":
    let frame = vm.scope
    let initial = frame.effects
    let replacement = EffectsRef()
    dictSet(frame.meta,stringValue("source_dir"),stringValue("initial"))
    dictSet(frame.meta,stringValue("lexical"),getterValue(proc(scope: ScopeRef): SlipValue =
      dictSet(scope.meta,stringValue("source_dir"),stringValue("changed"))
      scope.effects = replacement
      scopeRefValue(scope)))
    let nested = newScopeRef(frame)
    let capture = nativeFunction("capture",0,0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        scopeRefValue(scope))
    let code = codeValue(newCode(@[@[capture]]))
    let sandbox = invoke(scopeGet(vm.root,"run"),[code],frame).scopeVal
    let overlay = invoke(scopeGet(vm.root,"run-with"),[code,dictValue()],frame).scopeVal
    check overlay.effects == initial and frame.effects == replacement
    for f in [nested,sandbox,overlay]:
      check not dictHas(f.meta,stringValue("imports"))
      check metaGet(f.meta,"source_dir").strVal == (if f == overlay: "changed" else: "initial")

  test "test_marked_methods_are_original_callables_and_host_data_is_live":
    let host = HostAccess()
    var reads: seq[string]
    host.read = proc(key: SlipValue): SlipValue =
      reads.add(key.strVal)
      dictGet(child.dictVal, key)
    host.write = proc(key,value: SlipValue) = dictSet(child.dictVal,key,value)
    host.delete = proc(key: SlipValue) = child.dictVal.entries.del(keyOf(key))
    proc change(direction: int): SlipValue =
      nativeFunction("change",1,1,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          let hp = metaGet(child.dictVal,"hp").intVal + direction * args[0].intVal
          dictSet(child.dictVal,stringValue("hp"),intValue(hp)))
    let damage = change(-1)
    bindLocal(vm.root,"take-damage",damage)
    bindLocal(vm.root,"heal",change(1))
    bindLocal(vm.root,"obj",opaqueValue(host))
    check scopeGet(vm.root,"take-damage").funcVal == damage.funcVal and not scopeHas(vm.root,"private")
    check reads.len == 0
    let answer = vm.handleScript("hit: fn {amount} [take-damage amount]; obj.hp: 80; #[hit 3, heal 2, obj.hp]")
    check answer.status == "ok" and toJson(answer.value) == %[77,79,79]
    bindLocal(vm.root,"take-damage",change(1))
    dictSet(child.dictVal,stringValue("hp"),intValue(50))
    check vm.handleScript("hit 4").value.intVal == 46
    check vm.handleScript("~obj.hp").status == "ok" and child.dictVal.entries.len == 0
    vm.close()
    check reads == @["hp","hp"]
    host.write(stringValue("hp"),intValue(1))
    check host.read(stringValue("hp")).intVal == 1

  test "test_host_gateway_is_exact_live_typed_and_leaves_storage_raw":
    raw = fromJson(%*{"__slip__":{"type":"scope","prototype":"Character"},"hp":77,
                      "inventory":[{"hp":10},{"hp":90}]})
    check scopeGet(vm.root,"host-data").funcVal == loader.funcVal
    let first = vm.handleScript("""
      Character: scope #{hp: 100}
      describe: fn {person: Character} ['typed']
      describe: fn {person} ['fallback']
      count-items: fn {items: `list`} [len items]
      p: host-object 'id:player-1'
      #[describe p, p.hp, type-of p.inventory = `list`, count-items p.inventory]
    """)
    check first.status == "ok" and toJson(first.value) == %*["typed",77,true,2]
    check loads == @["id:player-1"]
    dictSet(raw.dictVal,stringValue("hp"),intValue(80))
    let updated = vm.handleScript("p.inventory[.hp < 50].hp: + 5; p.hp: p.hp + 1; #[p.hp, p.inventory.hp]")
    check toJson(updated.value) == %*[81,[15,90]]
    check metaGet(raw.dictVal,"hp").intVal == 81
    let inventory = metaGet(raw.dictVal,"inventory")
    check toJson(inventory) == %*[{"hp":15},{"hp":90}]
    check vm.handleScript("host-data 'id:player-1'").value.dictVal == raw.dictVal
    check toJson(metaGet(raw.dictVal,"__slip__")) == %*{"type":"scope","prototype":"Character"}
    check scopeGet(vm.scope,"p").dictVal == raw.dictVal
    check vm.handleScript("~p.inventory[.hp > 50]").status == "ok"
    check toJson(inventory) == %*[{"hp":15}]

  test "test_comparing_and_concatenating_saved_host_lists_preserves_live_writes":
    let original = fromJson(%[1,2])
    dictSet(raw.dictVal,stringValue("values"),original)
    let first = vm.handleScript("""
      obj: host-object 'id:probe'
      saved: obj.values
      combined: saved + #[3]
      #[is-list saved, saved = #[1, 2]]
    """)
    check toJson(first.value) == %[true,true]
    check metaGet(raw.dictVal,"values").listVal == original.listVal and toJson(original) == %[1,2]
    dictSet(raw.dictVal,stringValue("values"),fromJson(%[4,5]))
    let updated = vm.handleScript("saved[0]: 9; ~saved[1]; combined[0]: 7; #[saved = #[9], #[9] != saved, combined]")
    check toJson(updated.value) == %*[true,false,[7,2,3]]
    let saved = scopeGet(vm.scope,"saved")
    check saved.listVal == original.listVal and toJson(original) == %[9]
    saved.listVal.items.add(intValue(8))
    check toJson(original) == %[9,8] and toJson(metaGet(raw.dictVal,"values")) == %[4,5]

  test "test_concatenated_host_lists_keep_nested_elements_live":
    raw = fromJson(%*{"values":[{"n":1}]})
    let original = metaGet(raw.dictVal,"values").listVal.items[0]
    check vm.handleScript("obj: host-object 'id:probe'; combined: #[] + obj.values; combined[0].n: 7").status == "ok"
    check toJson(raw) == %*{"values":[{"n":7}]}
    dictSet(raw.dictVal,stringValue("values"),fromJson(%*[{"n":10}]))
    let answer = vm.handleScript("combined[0].n: + 1; combined: add combined #{n: 2}; len combined")
    check answer.value.intVal == 2 and scopeGet(vm.scope,"combined").listVal.items[0].dictVal == original.dictVal
    check toJson(original) == %*{"n":8} and toJson(raw) == %*{"values":[{"n":10}]}

  test "test_rehydration_is_recursive_and_prototypes_are_runner_local":
    let other = newEvaluator(parser)
    defer: other.close()
    let source = """
      as-slip #{people: #[#{'__slip__': #{type: 'scope', prototype: 'Visitor'}, hp: 10},
                           #{'__slip__': #{type: 'scope', prototype: 'Visitor'}, hp: 20}]}
    """
    let people = metaGet(vm.handleScript(source).value.dictVal,"people").listVal
    let visitors = metaGet(other.handleScript(source).value.dictVal,"people").listVal
    let parent = scopeParent(people.items[0],vm.scope)
    check parent.kind == vkDict and parent.identity == scopeParent(people.items[1],vm.scope).identity
    check scopeParent(visitors.items[0],other.scope).identity != parent.identity
    let failed = vm.handleScript("Invalid: 7; as-slip #{'__slip__': #{type: 'scope', prototype: 'Invalid'}}")
    check failed.status == "err" and "prototype" in failed.errorMessage

  test "test_nested_typed_host_data_stays_live":
    let marker = fromJson(%*{"type":"scope","prototype":"Child"})
    dictSet(child.dictVal,stringValue("__slip__"),marker)
    dictSet(raw.dictVal,stringValue("children"),listValue(@[child]))
    let answer = vm.handleScript("data: host-object 'id:parent'; data.children[0].hp: 20; data.children[0]")
    check loads == @["id:parent"] and answer.value.dictVal == child.dictVal and metaGet(child.dictVal,"hp").intVal == 20
    dictSet(child.dictVal,stringValue("hp"),intValue(30))
    check metaGet(answer.value.dictVal,"hp").intVal == 30
    dictSet(raw.dictVal,stringValue("children"),fromJson(%*[{"__slip__":{"type":"scope","prototype":"Child"},"hp":50}]))
    check vm.handleScript("data.children[0].hp").value.intVal == 50

  test "test_raw_mappings_and_live_membership_do_not_snapshot_or_read":
    var reads = 0
    let host = HostAccess()
    host.contains = proc(key: SlipValue): bool = key.strVal == "present"
    host.read = proc(key: SlipValue): SlipValue = inc reads
    raw = opaqueValue(host)
    check vm.handleScript("raw: host-data 'id:data'; raw").value.opaqueVal == host
    let answer = vm.handleScript("data: host-object 'id:data'; #[raw != none, has raw 'present', has data 'present']")
    check toJson(answer.value) == %[true,true,true] and reads == 0

  test "test_raw_storage_lazy_views_assignment_and_existing_handles":
    raw = fromJson(%*{"__slip__":{"type":"scope","prototype":"Item"},"id":"item","hp":7,
                      "location":{"name":"Town"},"next":{"old":true}})
    let answer = vm.handleScript("""
      Item: scope #{}
      raw: host-data 'item'
      obj: host-object 'item'
      again: host-object obj
      obj.next: #{}
      #[type-of raw = `scope`, type-of obj = `scope`, obj.hp,
        type-of obj.location = `dict`, keys obj.next, again.id]
    """)
    check toJson(answer.value) == %*[true,true,7,true,[],"item"]
    check loads == @["item","item"] and toJson(metaGet(raw.dictVal,"next")) == %*{}

  test "test_host_views_do_not_eagerly_walk_cycles_or_unread_nested_graphs":
    raw = fromJson(%*{"__slip__":{"type":"scope","prototype":"Location"},"name":"Town"})
    let domain = fromJson(%*{"__slip__":{"type":"scope","prototype":"Domain"}})
    dictSet(raw.dictVal,stringValue("domain"),domain)
    dictSet(domain.dictVal,stringValue("locations"),listValue(@[raw]))
    dictSet(domain.dictVal,stringValue("unread"),getterValue(proc(scope: ScopeRef): SlipValue =
      raise newException(ValueError,"unread graph inspected")))
    let answer = vm.handleScript("""
      Location: scope #{}
      Domain: scope #{}
      describe: fn {value: Domain} ['domain']
      describe: fn {value: Location} ['location']
      describe: fn {value} ['other']
      loc: host-object 'location'
      #[describe loc.domain, describe loc.domain.locations[0], loc.domain.locations[0].name]
    """)
    check toJson(answer.value) == %["domain","location","Town"]

  test "test_runtime_metadata_drives_nested_scope_behavior":
    let parent = fromJson(%*{"meta":{"parent":nil},"kind":"parent","hp":100})
    let prototype = fromJson(%*{"meta":{},"kind":"player"})
    dictSet(metaGet(prototype.dictVal,"meta").dictVal,stringValue("parent"),parent)
    dictSet(child.dictVal,stringValue("meta"),dictValue())
    dictSet(metaGet(child.dictVal,"meta").dictVal,stringValue("parent"),prototype)
    dictSet(raw.dictVal,stringValue("items"),listValue(@[child]))
    dictSet(raw.dictVal,stringValue("ordinary"),fromJson(%*{"meta":{"headers":{}}}))
    bindLocal(vm.root,"Player",prototype)
    bindLocal(vm.root,"graph",raw)
    let answer = vm.handleScript("""
      describe: fn {value: Player} ['player']
      describe: fn {value} ['other']
      scoped: fn {value: `scope`} [true]
      data: graph.items[0]
      with data [hp: hp + 1]
      #[describe data, scoped data, is-a data Player, type-of data = `scope`, data.kind,
        data.meta.parent = Player, data.hp, type-of graph.ordinary = `dict`, sort (keys data)]
    """)
    check toJson(answer.value) == %*["player",true,true,true,"player",true,11,true,["hp"]]
    check scopeGet(vm.scope,"data").dictVal == child.dictVal and metaGet(child.dictVal,"hp").intVal == 11
    check metaGet(parent.dictVal,"hp").intVal == 100
    check scopeGet(vm.scope,"describe").funcVal.methods[0].sig.params[0].annotation.dictVal == prototype.dictVal

  test "test_runner_close_is_synchronous_idempotent_and_prevents_execution":
    let runner = newEvaluator(parser)
    let answer = runner.handleScript("task [print 'must not run']")
    check answer.status == "err" and "task is unsupported" in answer.errorMessage
    check toJson(listValue(answer.sideEffects)) == %*[{"topics":["stderr"],"message":answer.errorMessage}]
    runner.close()
    runner.close()
    check runner.resources.closed and runner.resources.worker.closed
    expect ValueError: discard runner.handleScript("1")

  test "test_marked_host_operations_still_shadow_builtin_resource_names":
    let get = nativeFunction("get",2,2,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = stringValue("host override"))
    bindLocal(vm.root,"get",get)
    check scopeGet(vm.root,"get").funcVal == get.funcVal
    check vm.handleScript("https://must-not-request/data").value.strVal == "host override"

  test "test_dynamic_set_requires_exactly_one_value_without_mutation":
    for target in ["'z:'", "`z:`"]:
      for arguments in ["", " #[]", " #[1, 2]"]:
        bindLocal(vm.scope, "z", intValue(9))
        let failed = vm.handleScript("call " & target & arguments)
        check failed.status == "err" and "one value" in failed.errorMessage
        check toJson(failed.error)["code"] == %"`type-error`"
        check scopeGet(vm.scope, "z").intVal == 9
        check vm.run("call " & target & " #[none]").kind == vkNone
        check scopeGet(vm.scope, "z").kind == vkNone

  test "test_control_results_keep_original_identity":
    for original in [fromJson(%[1,2]), fromJson(%*{"a": 1}),
                     codeValue(parseCode(parser, "7")), istringValue("{{missing}}")]:
      bindLocal(vm.root, "original", original)
      bindLocal(vm.root, "same-object", nativeFunction("same-object", 1, 1,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          let actual = args[0]
          if actual.kind != original.kind: return boolValue(false)
          case original.kind
          of vkList: boolValue(actual.listVal == original.listVal)
          of vkDict: boolValue(actual.dictVal == original.dictVal)
          of vkCode: boolValue(actual.codeVal == original.codeVal)
          else: boolValue(actual.strVal == original.strVal)))
      check vm.run("if [true] [original] |same-object").boolVal

  test "test_host_properties_are_live_and_read_only_when_consumed":
    var reads = 0
    dictSet(raw.dictVal, stringValue("value"), getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(7)))
    bindLocal(vm.root, "operand", raw)
    for entry in [("0 |core-add operand.value", %7, 1), ("saved: operand.value", %7, 1),
                  ("false and operand.value", %false, 0), ("true or operand.value", %true, 0),
                  ("saved: fn {} [operand.value]; none", newJNull(), 0)]:
      reads = 0
      check toJson(vm.run(entry[0])) == entry[1]
      check reads == entry[2]

  test "test_get_body_preserves_identity_and_rejects_a_different_signature":
    let fn = vm.run("f: fn {x: `int`} [x]").funcVal
    check vm.run("get-body f {x: `int`}").codeVal == fn.methods[0].body
    check toJson(vm.run("do [get-body f {x: `string`}]"))["status"] == %"`err`"

  test "test_signature_parameters_are_canonical_and_views_are_derived":
    let sig = vm.run("description: {actor: Persona, original-text}").sigVal
    let persona = sig.params[0].annotation
    check vm.run("parameters: description.parameters; parameters[0].type").pathVal == persona.pathVal
    check toJson(vm.run("#[parameters[0].name, parameters[1].name, has parameters[1] 'type']")) ==
      %*["actor", "original-text", false]
    let positional = vm.run("description.positional")
    let keywords = vm.run("description.keywords")
    positional.listVal.items.add(stringValue("unexpected"))
    dictSet(keywords.dictVal, stringValue("unexpected"), persona)
    check toJson(vm.run("description.positional")) == %["original-text"]
    check vm.run("description.keywords.actor").pathVal == persona.pathVal
    check not vm.run("has description.keywords 'unexpected'").boolVal
    discard vm.run("parameters[0].type: `string`; parameters[1].type: `string`")
    check toJson(vm.run("description.keywords")) == %*{"actor": "`string`", "original-text": "`string`"}
    check toJson(vm.run("description.positional")) == newJArray()
    check toJson(vm.run("description.param-order")) == %*[["actor","`string`"],["original-text","`string`"]]
    discard vm.run("~parameters[1].type")
    check toJson(vm.run("description.param-order")) == %*[["actor","`string`"],["original-text",nil]]
    check toJson(vm.run("description.positional")) == %["original-text"]
    check toJson(vm.run("description.keywords")) == %*{"actor":"`string`"}

  test "test_signature_distinguishes_untyped_and_explicit_none":
    let sig = vm.run("description: {untyped, typed}; description.parameters[1].type: none; description")
    check toJson(vm.run("#[has description.parameters[0] 'type', has description.parameters[1] 'type']")) == %[false,true]
    check sig.sigVal.params[1].annotation.kind == vkNone

  test "test_examples_keep_signature_identity_and_float_samples":
    let fn = vm.run("scale: fn {x} [x * 2]").funcVal
    let impl = fn.methods[0]
    let sig = impl.sig
    let prepared = impl.code.prepared
    check vm.run("example scale {x: 2.0 -> 4.0}").funcVal == fn
    check fn.methods == @[impl] and impl.sig == sig and impl.code.prepared == prepared
    check not sig.params[0].typed
    let sample = metaGet(fn.meta, "examples").listVal.items[0].sigVal
    check sample.params[0].annotation.floatVal == 2.0 and sample.returnType.floatVal == 4.0
    check vm.run("test scale").intVal == 1
    check scopeGet(vm.scope, "scale").funcVal == fn and fn.methods == @[impl]

  test "test_inline_examples_retain_float_samples_without_inferred_methods":
    check vm.run("scale: fn {x} [x * 2] |example {x: 2.0 -> 4.0}; test scale").intVal == 1
    let fn = scopeGet(vm.scope, "scale").funcVal
    require fn.methods.len == 1
    let impl = fn.methods[0]
    check not impl.sig.params[0].typed
    let sample = metaGet(impl.meta, "examples").listVal.items[0].sigVal
    check sample.params[0].annotation.floatVal == 2.0 and sample.returnType.floatVal == 4.0

  test "test_gateways_retain_native_graph_identity":
    var received: SlipValue
    bindLocal(vm.root, "receive", nativeFunction("receive", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        received = args[0]))
    items.listVal.items[0] = child
    dictSet(raw.dictVal, stringValue("self"), raw)
    for marked in [false, true]:
      if marked:
        dictSet(child.dictVal, stringValue("__slip__"),
                fromJson(%*{"type": "scope", "prototype": "Person"}))
      for source in ["as-slip raw", "host-object 'root'", "host-data 'root'"]:
        received = noneValue()
        let answer = vm.handleScript("data: " & source & "; receive data; data")
        require answer.status == "ok"
        let graph = answer.value.dictVal
        check graph == raw.dictVal and received.dictVal == graph
        check metaGet(graph, "self").dictVal == graph
        check metaGet(graph, "child").dictVal == child.dictVal
        check metaGet(graph, "items").listVal.items[0].dictVal == child.dictVal

  test "test_gateway_loads_retain_data_and_prototype_identity":
    raw = fromJson(%*{"__slip__": {"type": "scope", "prototype": "Person"}, "hp": 10})
    let pair = vm.run("a: host-object 'id:person'; b: host-object 'id:person'; #[a,b]").listVal
    check pair.items[0].dictVal == raw.dictVal and pair.items[1].dictVal == raw.dictVal
    check scopeParent(pair.items[0], vm.scope).identity == scopeParent(pair.items[1], vm.scope).identity
    dictSet(pair.items[0].dictVal, stringValue("hp"), intValue(20))
    check vm.run("b.hp").intVal == 20

  test "test_saved_mapping_element_and_slice_references_retain_originals":
    discard vm.run("""
      data: host-object 'id:parent'; child: data.child; entries: data.items
      entry: entries[0]; selected: entries[0:1]
    """)
    dictSet(raw.dictVal, stringValue("child"), fromJson(%*{"hp": 20}))
    dictSet(raw.dictVal, stringValue("items"), fromJson(%*[{"hp": 30}, {"hp": 40}]))
    check toJson(vm.run("#[child.hp, entry.hp, entries.hp, selected[0].hp]")) == %*[10, 1, [1, 2], 1]
    check toJson(vm.run("child.hp: + 1; entry.hp: + 2; ~entries[1].hp; #[child.hp, entry.hp]")) == %[11, 3]
    check toJson(raw) == %*{"child": {"hp": 20}, "items": [{"hp": 30}, {"hp": 40}]}
    check toJson(child) == %*{"hp": 11}
    check toJson(items) == %*[{"hp": 3}, {}]

  test "test_saved_sequence_mutates_its_original_native_object":
    let original = fromJson(%[1, 2, 3])
    dictSet(raw.dictVal, stringValue("items"), original)
    let saved = vm.run("data: host-object 'id:p'; data.items")
    dictSet(raw.dictVal, stringValue("items"), fromJson(%[4, 5]))
    saved.listVal.items.insert(intValue(9), 1)
    saved.listVal.items[1..1] = @[intValue(7), intValue(8)]
    saved.listVal.items.delete(0)
    check saved.listVal == original.listVal
    check toJson(original) == %[7, 8, 2, 3]
    check toJson(vm.run("data.items")) == %[4, 5]

  test "test_saved_scope_keeps_original_metadata_and_dispatch":
    dictSet(child.dictVal, stringValue("__slip__"), fromJson(%*{"type": "scope", "prototype": "Person"}))
    discard vm.run("""
      Person: scope #{kind: 'person'}; Monster: scope #{kind: 'monster'}
      describe: fn {value: Person} ['person']; describe: fn {value: Monster} ['monster']
      any-scope: fn {value: `scope`} [true]
      data: host-object 'id:parent'; saved: data.child
    """)
    dictSet(raw.dictVal, stringValue("child"),
      fromJson(%*{"__slip__": {"type": "scope", "prototype": "Monster"}, "hp": 20}))
    check toJson(vm.run("""
      saved.hp: + 1
      #[describe saved, saved.kind, saved.meta.parent = Person,
        type-of saved = `scope`, any-scope saved, saved.hp, describe data.child]
    """)) == %*["person", "person", true, true, true, 11, "monster"]
    check metaGet(child.dictVal, "hp").intVal == 11
    check vm.run("data.child.hp").intVal == 20

  test "test_as_slip_preserves_plain_graph_sharing_and_cycles":
    items.listVal.items = @[child, child, items]
    dictSet(raw.dictVal, stringValue("self"), raw)
    let graph = vm.run("as-slip raw")
    check graph.dictVal == raw.dictVal and metaGet(graph.dictVal, "self").dictVal == raw.dictVal
    let sequence = metaGet(graph.dictVal, "items").listVal
    check sequence.items[2].listVal == sequence
    check sequence.items[0].dictVal == child.dictVal and sequence.items[1].dictVal == child.dictVal
    dictSet(metaGet(graph.dictVal, "child").dictVal, stringValue("n"), intValue(2))
    check vm.run("as-slip raw").dictVal == graph.dictVal
    check vm.run("raw.child.n").intVal == 2

  test "test_as_slip_preserves_shared_cyclic_scopes":
    let marker = fromJson(%*{"type": "scope", "prototype": "Person"})
    dictSet(child.dictVal, stringValue("__slip__"), marker)
    dictSet(child.dictVal, stringValue("self"), child)
    dictSet(child.dictVal, stringValue("child"), raw)
    dictSet(raw.dictVal, stringValue("parent"), child)
    let pair = listValue(@[child, child])
    bindLocal(vm.root, "raw", pair)
    let first = vm.run("as-slip raw").listVal
    check first.items[0].dictVal == child.dictVal and first.items[1].dictVal == child.dictVal
    check vm.run("raw[0].self").dictVal == child.dictVal
    check vm.run("raw[0].child.parent").dictVal == child.dictVal
    check first.items[0].scopeMetadata == marker.dictVal
    check vm.run("as-slip raw").listVal == pair.listVal
    check scopeParent(first.items[0], vm.scope).identity == scopeParent(child, vm.scope).identity
    check toJson(marker) == %*{"type": "scope", "prototype": "Person"}

  test "test_addition_keeps_live_list_and_appended_host_object_live":
    dictSet(child.dictVal, stringValue("__slip__"), fromJson(%*{"type": "scope", "prototype": "Item"}))
    dictSet(raw.dictVal, stringValue("item"), child)
    for source in ["add left right", "core-add left right", "left + right"]:
      dictSet(raw.dictVal, stringValue("values"), fromJson(%[1]))
      dictSet(child.dictVal, stringValue("hp"), intValue(10))
      discard vm.run("obj: host-object 'id:probe'; left: obj.values; right: obj.item")
      let answer = vm.run(source).listVal
      check answer.items.len == 2 and answer.items[0].intVal == 1
      check answer.items[1].dictVal == scopeGet(vm.scope, "right").dictVal
      check toJson(vm.run("raw.values")) == %[1] and vm.run("raw.item.hp").intVal == 10
      dictSet(answer.items[1].dictVal, stringValue("hp"), intValue(20))
      check vm.run("raw.item.hp").intVal == 20
      dictSet(raw.dictVal, stringValue("values"), fromJson(%[4]))
      discard vm.run("left[0]: 5")
      check toJson(vm.run("#[raw.values, left]")) == %*[[4], [5]]
      check answer.items[0].intVal == 1
