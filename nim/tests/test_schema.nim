{.define: slipTraceWork.}
import std/[json, os, tables, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

proc field(name: string; value: SlipValue; frame = false): SlipValue =
  result = if frame: scopeValue() else: markScope(dictValue())
  replaceValue(result, stringValue(name), value)

proc inherit(child, parent: SlipValue) =
  dictSet(child.scopeMetadata, stringValue("parent"), parent)

proc marker(name, key: string; value: SlipValue): SlipValue =
  result = dictValue()
  dictSet(result.dictVal, stringValue("__marker__"), pathValue(name))
  dictSet(result.dictVal, stringValue(key), value)

suite "schema receivers and live constraints":
  setup:
    let vm = newEvaluator(parser, backgroundIO = false)
    let root = newScopeRef(vm.root)
    let base = markScope(dictValue())
    bindLocal(root, "Schema", base)
    let integer = pathValue("int")
    let address = field("zip", integer)
    let profile = field("address", address)
    let data = fromJson(%*{"address":{"zip":123,"extra":0}})
    let expected = %*{"address":{"zip":123}}
    let validateFn = scopeGet(vm.root, "validate")
    template validate(value, schema: SlipValue): SlipValue =
      invoke(validateFn, [value,schema], root)
    bindLocal(vm.root, "Schema", base)
  teardown:
    vm.close()

  test "test_schema_lookup_uses_the_root_and_preserves_inheritance":
    inherit(address,base)
    for binding in ["local","inherited","missing"]:
      let parent = markScope(dictValue())
      let language = newScopeRef()
      inherit(scopeRefValue(language),parent)
      if binding == "local": bindLocal(language,"Schema",base)
      if binding == "inherited": dictSet(parent.dictVal,stringValue("Schema"),base)
      let caller = newScopeRef(language)
      bindLocal(caller,"Schema",markScope(dictValue()))
      let result = invoke(validateFn,[data,profile],caller)
      if binding == "missing":
        check metaGet(result.dictVal,"address").dictVal == metaGet(data.dictVal,"address").dictVal
      else: check toJson(result) == expected

  test "test_native_markers_use_live_inherited_names_without_key_conversion":
    let parent = newScopeRef()
    bindLocal(parent,"__marker__",pathValue("default"))
    bindLocal(parent,"value",intValue(42))
    let schema = field("x",scopeValue(parent))
    check toJson(validate(dictValue(),schema)) == %*{"x":42}
    bindLocal(parent,"__marker__",pathValue("optional"))
    bindLocal(parent,"type",integer)
    check toJson(validate(dictValue(),schema)) == %*{}
    check toJson(validate(fromJson(%*{"x":7}),schema)) == %*{"x":7}

  test "test_nested_validation_reuses_the_schema_receiver_kind":
    for native in [false,true]:
      let country = field("country",marker("default","value",stringValue("GB")),native)
      let nested = field("zip",integer,native)
      let schema = field("address",marker("optional","type",nested),native)
      inherit(schema,country)
      inherit(nested,stringValue("Schema"))
      bindLocal(vm.root,"Schema",country)
      bindLocal(root,"Schema",country)
      check toJson(validate(data,schema)) == %*{"country":"GB","address":{"country":"GB","zip":123}}

  test "test_validation_starts_at_the_classified_prototype":
    for native in [false,true]:
      let prototype = field("zip",integer,native)
      for scope in [vm.root,root]: bindLocal(scope,"Schema",prototype)
      for spec in [prototype,pathValue("Schema")]:
        check toJson(validate(data,field("address",spec))) == expected

  test "test_schema_alias_matches_by_type_id_but_keeps_its_own_fields":
    dictSet(address.scopeMetadata,stringValue("type-id"),metaGet(base.scopeMetadata,"type-id"))
    check toJson(validate(data,profile)) == expected

  test "test_nested_validation_reads_each_schema_marker_once":
    inherit(address,stringValue("Schema"))
    inherit(profile,base)
    markerReads = 0
    check toJson(validate(data,profile)) == expected
    check markerReads == 5 # base, profile, address and both input mappings

  test "test_validation_checks_each_mapping_once":
    inherit(address,base)
    check toJson(validate(data,profile)) == expected
    let inner = field("zip",intValue(123),true)
    bindLocal(inner.scopeVal,"extra",intValue(0))
    check toJson(validate(field("address",inner,true),profile)) == expected
    var reads: seq[string]
    let outerHost = HostAccess()
    let innerHost = HostAccess()
    innerHost.read = proc(key: SlipValue): SlipValue =
      reads.add(key.strVal)
      dictGet(metaGet(data.dictVal,"address").dictVal,key)
    outerHost.read = proc(key: SlipValue): SlipValue =
      reads.add(key.strVal)
      opaqueValue(innerHost)
    check toJson(validate(opaqueValue(outerHost),profile)) == expected
    check reads == @["address","zip"]

  test "test_validation_reads_the_located_parent_once_and_honors_host_lookup":
    let schema = field("x",integer)
    let parent = field("x",intValue(4))
    let child = markScope(dictValue())
    inherit(child,parent)
    markerReads = 0
    check toJson(validate(child,schema)) == %*{"x":4}
    check markerReads == 4 # Schema, schema, child, parent
    let adjusted = HostAccess()
    var reads = 0
    adjusted.read = proc(key: SlipValue): SlipValue =
      inc reads
      intValue(memberValue(child,key,root).intVal+3)
    check toJson(validate(opaqueValue(adjusted),schema)) == %*{"x":7}
    check reads == 1

  test "test_invalid_mapping_at_root_raises_but_nested_errors_accumulate":
    let schema = markScope(dictValue())
    for key in ["first","second","last"]: dictSet(schema.dictVal,stringValue(key),base)
    try:
      discard validate(noneValue(),schema)
      fail()
    except SlipTypeError as e: check e.msg == "validate expects a mapping"
    try:
      discard validate(fromJson(%*{"first":nil,"second":5}),schema)
      fail()
    except SlipFailure as e:
      check toJson(e.data) == %*[{"field":"first","error":"expected mapping"},
        {"field":"second","error":"expected mapping"},{"field":"last","error":"field is required"}]

  test "test_schema_type_reference_tracks_live_constraint_and_nested_schema":
    for optional in [false,true]:
      let choice = parseCode(parser,"Choice").rows[0].items[0]
      let schema = field("x",if optional: marker("optional","type",choice) else: choice)
      bindLocal(root,"Choice",integer)
      check toJson(validate(fromJson(%*{"x":7}),schema)) == %*{"x":7}
      let ada = fromJson(%*{"x":"Ada"})
      try:
        discard validate(ada,schema)
        fail()
      except SlipFailure as e:
        check toJson(e.data) == %*[{"field":"x","error":"expected type `int`, got `string`"}]
      bindLocal(root,"Choice",sigValue(SigRef(logic:"or", types: @[integer,pathValue("string")])))
      check toJson(validate(ada,schema)) == toJson(ada)
      let nested = field("n",integer)
      inherit(nested,base)
      bindLocal(root,"Choice",nested)
      let value = fromJson(%*{"x":{"n":7,"extra":0}})
      check toJson(validate(value,schema)) == %*{"x":{"n":7}}
      bindLocal(root,"Choice",stringValue("int"))
      check metaGet(validate(value,schema).dictVal,"x").dictVal == metaGet(value.dictVal,"x").dictVal
      root.bindings.del("Choice")
      expect KeyError: discard validate(value,schema)
