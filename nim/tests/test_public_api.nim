import std/[json, os, strutils, tables, tempfiles, unittest]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)

suite "native public command APIs":
  setup:
    let directory = createTempDir("slip-public-", "", "/tmp/opencode")
    let evaluator = newEvaluator(parser)
    evaluator.resources.sourceDir = directory
    writeFile(directory / "mechanics.slip", """
      take: fn {actor, object} [emit 'audit' object; #[actor, object]]
      put: fn {actor, object, relation |where relation = 'in'} ['in']
      put: fn {actor, object, relation |where relation = 'on'} ['on']
      put: fn {actor, object, relation, adverb} [adverb]
      helper: fn {x} [x]
    """)
    writeFile(directory / "api.slip", """
      mechanics: import `file://mechanics.slip`
      take: public mechanics.take
      put: public mechanics.put
    """)
  teardown:
    evaluator.close()
    removeDir(directory)

  test "test_cached_adapters_retain_runner_local_signatures_and_ignore_id_binding":
    let definitions = """
      id: scope #{}
      Persona: scope #{}
      look-method: fn {actor: Persona, original-text} [original-text]
    """
    let actor = fromJson(%*{"__slip__":{"type":"scope","prototype":"Persona"}})
    let loader = nativeFunction("load", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        doAssert args[0].strVal == "id:actor"
        actor)
    writeFile(directory / "definitions.slip", definitions)
    for source in [definitions, "code: file://definitions.slip; run-with code (current-scope)"]:
      writeFile(directory / "api.slip", source & "\nlook: command look-method |public")
      let first = newEvaluator(parser, hostData = loader)
      let second = newEvaluator(parser, hostData = loader)
      defer:
        first.close()
        second.close()
      let locator = "file://" & (directory / "api.slip")
      let cold = first.importPublicModule(locator)
      let cached = first.importPublicModule(locator)
      let other = second.importPublicModule(locator)
      var signatures: seq[SigRef]
      for module in [cold,cached,other]:
        let signature = module.publicExports["look"].funcVal.methods[0].sig
        signatures.add(signature)
        check not signature.params[1].typed
        let execution = module.runJsonCommand(%*{"function":"look","arguments":{}},
          fromJson(%*{"actor":"id:actor","original-text":"look"}))
        check execution.status == "ok" and execution.value.strVal == "look"
      check signatures[0] == signatures[1] and signatures[0] != signatures[2]
      for i in 0..1: check signatures[0].params[i].name == signatures[2].params[i].name
      check scopeGet(cold.exports,"Persona").identity != scopeGet(other.exports,"Persona").identity

  test "discovery and schemas retain marker isolation and deduplicate forms":
    let module = evaluator.importPublicModule("file://api.slip")
    check module.publicNames == @["put", "take"]
    let mechanics = scopeGet(module.exports, "mechanics").scopeVal
    check not isTruthy(metaGet(scopeGet(mechanics, "take").funcVal.meta, "public"))
    let schema = module.jsonSchema(["actor"])
    check "actor" notin $schema
    check schema["anyOf"][0]["properties"]["arguments"]["anyOf"].len == 2
    module.validateJsonCommand(%*{"function": "take", "arguments": {"object": "key"}}, ["actor"])
    expect ValueError:
      module.validateJsonCommand(%*{"function": "take", "arguments": {"object": "key", "extra": 1}}, ["actor"])

  test "test_named_public_overloads":
    writeFile(directory / "choose.slip", """
      method: fn {a: `int`, b: `string`} ['first']
      method: fn {b: `boolean`, a: `int` |where b} [emit 'audit' a; 'second']
      choose: public method
      other: public (fn {item} [item])
    """)
    let api = evaluator.importPublicModule("file://choose.slip")
    check api.jsonSchema()["anyOf"].len == 2
    let command = api.jsonCommandFromSource("choose true 3")
    check command["arguments"] == %*{"b": true, "a": 3}
    for arguments in [%*{"a": 3, "b": true}, %*{"b": true, "a": 3}]:
      command["arguments"] = arguments
      let execution = api.runJsonCommand(command)
      check execution.status == "ok" and execution.value.strVal == "second"
      check execution.sideEffects.len == 1
    command["arguments"] = %*{"b": false, "a": 3}
    check api.runJsonCommand(command).status == "err"

  test "JSON commands use direct prepared calls with per-call effects and guards":
    let module = evaluator.importPublicModule("file://api.slip")
    let host = fromJson(%*{"actor": "person"})
    evaluator.parser = SlipParser() # Repeated JSON calls must not parse/expand source.
    let execution = module.runJsonCommand("""{"function":"take","arguments":{"object":"key"}}""", host)
    check execution.status == "ok" and toJson(execution.value) == %*["person", "key"]
    check execution.sideEffects.len == 1
    let commands = %*[
      {"function": "put", "arguments": {"object": "key", "relation": "on"}},
      {"function": "put", "arguments": {"object": "key", "relation": "near"}},
      {"function": "helper", "arguments": {}}]
    let executions = module.runJsonCommands(commands, host)
    check executions[0].status == "ok" and executions[0].value.strVal == "on"
    check executions[1].status == "err" and "No matching method" in executions[1].errorMessage
    check executions[2].status == "err" and "invalid public command" in executions[2].errorMessage
    check "invalid command JSON" in module.runJsonCommand("{").errorMessage

  test "source conversion accepts literal data and never executes expressions":
    let module = evaluator.importPublicModule("file://api.slip")
    check module.jsonCommandFromSource("take 'key'", ["actor"]) ==
      %*{"function": "take", "arguments": {"object": "key"}}
    for source in ["take object", "take (print 'unexpected')", "take [1]", "take \"{{1}}\""]:
      expect ValueError: discard module.jsonCommandFromSource(source, ["actor"])
    expect ValueError: discard module.jsonCommandFromSource("take 'one'; take 'two'")
    expect ValueError: discard module.jsonCommandFromSource("helper 'key'")
    check evaluator.effects.len == 0

  test "command adapters hydrate native host Scopes without name collisions or warm parsing":
    proc exercise(name, declaration: string; serialized: bool) =
      writeFile(directory / (name & ".slip"), """
        Persona: scope #{}
        Item: scope #{}
        take-method: fn {actor: Persona, """ & name & ": Item, text |where " & name & ".enabled} [\n" &
        "emit 'audit' text; #[actor.name, " & name & ".name, text]]\n" &
        "take: " & declaration)
      var registry: Table[string, SlipValue]
      var lookups: seq[string]
      let runner = newEvaluator(parser, hostData = nativeFunction("load", 1, 1,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          lookups.add(args[0].strVal)
          registry[args[0].strVal]))
      defer: runner.close()
      runner.resources.sourceDir = directory
      let module = runner.importPublicModule("file://" & name & ".slip")
      for item in [("id:actor", "Persona", "Ada"), ("id:item", "Item", "key")]:
        let value = fromJson(%*{"name": item[2], "enabled": true})
        if serialized:
          dictSet(value.dictVal, stringValue("__slip__"),
                  fromJson(%*{"type": "scope", "prototype": item[1]}))
        else:
          discard markScope(value)
          dictSet(value.scopeMetadata, stringValue("parent"), scopeGet(module.exports, item[1]))
        registry[item[0]] = value
      check not scopeHas(runner.root, "Persona")
      check not scopeHas(runner.root, "Item")
      let function = module.publicExports["take"].funcVal
      require function.methods.len == 1
      let saved = function.methods[0].code.prepared
      require saved != nil
      runner.parser = SlipParser()
      let command = %*{"function": "take", "arguments": {name: "id:item"}}
      let host = fromJson(%*{"actor": "id:actor", "text": "take key"})
      let execution = module.runJsonCommand(command, host)
      checkpoint execution.errorMessage
      check execution.status == "ok" and toJson(execution.value) == %*["Ada", "key", "take key"]
      check toJson(listValue(execution.sideEffects)) == %*[{"topics": ["audit"], "message": "take key"}]
      dictSet(registry["id:item"].dictVal, stringValue("name"), stringValue("coin"))
      dictSet(host.dictVal, stringValue("text"), stringValue("take coin"))
      let repeated = module.runJsonCommand(command, host)
      check toJson(repeated.value) == %*["Ada", "coin", "take coin"]
      check toJson(listValue(repeated.sideEffects)) == %*[{"topics": ["audit"], "message": "take coin"}]
      check function.methods[0].code.prepared == saved
      check lookups == @["id:actor", "id:item", "id:actor", "id:item"]
    for name in ["object", "target", "value", "command-scope"]:
      for declaration in ["command take-method |public", "take-method |command |public"]:
        exercise(name, declaration, true)
      exercise(name, "command take-method |public", false)

  test "native prototype parameters are supplied directly by the host":
    writeFile(directory / "typed.slip", "Item: scope #{}; take: fn {request-id, object: Item} [#[request-id, object.name]] |public")
    let module = evaluator.importPublicModule("file://typed.slip")
    expect ValueError: discard module.jsonSchema()
    let item = markScope(fromJson(%*{"name": "Brass Key"}))
    dictSet(item.scopeMetadata, stringValue("parent"), scopeGet(module.exports, "Item"))
    let host = dictValue()
    dictSet(host.dictVal, stringValue("request-id"), stringValue("request-1"))
    dictSet(host.dictVal, stringValue("object"), item)
    let execution = module.runJsonCommand(%*{"function": "take", "arguments": {}}, host)
    check execution.status == "ok" and toJson(execution.value) == %*["request-1", "Brass Key"]

  test "nested literals and zero-argument commands use the same public API":
    writeFile(directory / "nested.slip", """
      inspect: fn {actor, payload: `dict`} [#[actor, payload.items[0].name]] |public
      zero: fn {} [7] |command |public
    """)
    let module = evaluator.importPublicModule("file://nested.slip")
    let source = "inspect #{items: #[#{name: 'Brass Key'}]}"
    let command = module.jsonCommandFromSource(source, ["actor"])
    let execution = module.runJsonCommand(command, fromJson(%*{"actor": "person"}))
    check execution.status == "ok" and toJson(execution.value) == %*["person", "Brass Key"]
    check module.runJsonCommand(%*{"function": "zero", "arguments": {}}).value.intVal == 7

  test "cached public exports share methods only within their evaluator":
    let first = evaluator.importPublicModule("file://api.slip")
    let cached = evaluator.importPublicModule("file://api.slip")
    let other = newEvaluator(parser)
    defer: other.close()
    other.resources.sourceDir = directory
    let second = other.importPublicModule("file://api.slip")
    check first.publicExports["take"].funcVal == cached.publicExports["take"].funcVal
    check first.publicExports["take"].funcVal != second.publicExports["take"].funcVal
    evaluator.close()
    expect ValueError: discard first.runJsonCommand(%*{"function": "take", "arguments": {}})

  test "command projection retains rest arguments and ID specificity over strings":
    writeFile(directory / "variadic.slip", """
      Persona: scope #{}
      Item: scope #{}
      use-method: fn {actor: Persona, object: Item, rest...} [#['item', actor.name, object.name, rest]]
      use-method: fn {actor: Persona, object: `string`, rest...} [#['text', actor.name, object, rest]]
      use: command use-method |public
    """)
    var registry: Table[string, SlipValue]
    let runner = newEvaluator(parser, hostData = nativeFunction("load", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = registry[args[0].strVal]))
    defer: runner.close()
    runner.resources.sourceDir = directory
    let module = runner.importPublicModule("file://variadic.slip")
    for entry in [("id:a", "Persona", "Ada"), ("id:k", "Item", "key")]:
      let value = markScope(fromJson(%*{"name": entry[2]}))
      dictSet(value.scopeMetadata, stringValue("parent"), scopeGet(module.exports, entry[1]))
      registry[entry[0]] = value
    let host = fromJson(%*{"actor": "id:a"})
    for target in ["id:k", "slowly"]:
      let execution = module.runJsonCommand(%*{"function": "use", "arguments": {"object": target, "rest": ["now"]}}, host)
      checkpoint execution.errorMessage
      check execution.status == "ok"
      check toJson(execution.value) == (if target == "id:k": %*["item", "Ada", "key", ["now"]]
                                       else: %*["text", "Ada", "slowly", ["now"]])
    check module.jsonCommandFromSource("use 'id:k' 'now'", ["actor"])["arguments"] ==
      %*{"object": "id:k", "rest": ["now"]}
