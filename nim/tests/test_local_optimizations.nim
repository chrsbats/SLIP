import std/[json, os, tables, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

proc run(source: string): SlipValue = newEvaluator(parser, backgroundIO = false).run(source)

suite "local native optimization contracts":
  test "hole-free double quotes retain type escapes layout and warm reuse":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("""
      plain: fn {} ["plain text"]
      empty: fn {} [""]
      escaped: fn {} ["\nline\t\\end\n"]
      multiline: fn {} ["
        first
        second
      "]
    """)
    evaluator.parser = SlipParser()
    for entry in [("plain", "plain text"), ("empty", ""),
                  ("escaped", "\nline\t\\end\n"), ("multiline", "first\nsecond")]:
      let function = scopeGet(evaluator.scope, entry[0])
      check function.funcVal.methods[0].code.prepared.expressions[0][0].kind == vkIString
      for _ in 0 ..< 2:
        let value = invoke(function, [], evaluator.scope)
        check value.kind == vkIString
        check value.strVal == entry[1]

  test "table copies preserve order reference keys and detached outer storage":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let data = dictValue()
    let nested = listValue(@[intValue(7)])
    let reference = listValue(@[intValue(11)])
    let keys = [intValue(1), boolValue(true), floatValue(1), noneValue(), reference,
                stringValue("last")]
    for key in keys: dictSet(data.dictVal, key, nested)
    dictSet(data.dictVal, stringValue("deleted"), noneValue())
    data.dictVal.entries.del(keyOf(stringValue("deleted")))
    let copied = invoke(scopeGet(evaluator.root, "copy"), [data], evaluator.scope)
    check copied.dictVal != data.dictVal
    let copiedKeys = invoke(scopeGet(evaluator.root, "keys"), [copied], evaluator.scope)
    check copiedKeys.listVal.items.len == keys.len
    for i, key in keys:
      check keyOf(copiedKeys.listVal.items[i]) == keyOf(key)
      check dictGet(copied.dictVal, key).listVal == nested.listVal
    dictSet(copied.dictVal, intValue(1), noneValue())
    for i in 0 ..< 80: dictSet(copied.dictVal, intValue(i + 10), intValue(i))
    check data.dictVal.entries.len == keys.len
    check dictGet(data.dictVal, intValue(1)).listVal == nested.listVal
    reference.listVal.items[0] = intValue(13)
    check dictGet(copied.dictVal, reference).listVal == nested.listVal

  test "Scope copies detach bindings and metadata but retain their explicit links":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let parent = newScopeRef()
    let caller = newScopeRef()
    let original = newScopeRef(parent, caller)
    original.prototype = newScopeRef()
    let nested = listValue(@[intValue(7)])
    bindLocal(original, "nested", nested)
    dictSet(original.meta, stringValue("custom"), nested)
    let value = invoke(scopeGet(evaluator.root, "copy"), [scopeRefValue(original)], evaluator.scope)
    let copied = value.scopeVal
    check copied != original
    check cast[pointer](copied.bindings) != cast[pointer](original.bindings)
    check copied.meta != original.meta
    check copied.parent == parent and metaGet(copied.meta, "caller").scopeVal == caller
    check copied.prototype == original.prototype and copied.effects == caller.effects
    check scopeGet(copied, "nested").listVal == nested.listVal
    check metaGet(copied.meta, "custom").listVal == nested.listVal
    check not valueEqual(metaGet(copied.meta, "type-id"), metaGet(original.meta, "type-id"))
    bindLocal(copied, "added", intValue(9))
    dictSet(copied.meta, stringValue("added"), intValue(9))
    check not scopeHas(original, "added")
    check metaGet(original.meta, "added").kind == vkNone
    for name in ["parent", "caller"]: original.meta.entries.del(keyOf(stringValue(name)))
    let restored = invoke(scopeGet(evaluator.root, "copy"), [scopeRefValue(original)], evaluator.scope)
    for name in ["parent", "caller"]:
      check dictHas(restored.scopeVal.meta, stringValue(name))
      check metaGet(restored.scopeVal.meta, name).kind == vkNone

  test "native mapping updates retain typed keys order and incoming callable identity":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let target = dictValue()
    let patch = dictValue()
    let reference = listValue(@[intValue(7)])
    let incoming = nativeFunction("incoming", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        intValue(9))
    dictSet(target.dictVal, stringValue("first"), noneValue())
    for key in [boolValue(false), intValue(0), noneValue(), reference]:
      dictSet(patch.dictVal, key, incoming)
    let update = scopeGet(evaluator.root, "update")
    check invoke(update, [target, patch], evaluator.scope).dictVal == target.dictVal
    check invoke(update, [target, target], evaluator.scope).dictVal == target.dictVal
    let values = invoke(scopeGet(evaluator.root, "values"), [target], evaluator.scope)
    check values.listVal.items.len == 5 and values.listVal.items[0].kind == vkNone
    for i in 1 ..< 5: check values.listVal.items[i].funcVal == incoming.funcVal
    check dictGet(target.dictVal, reference).funcVal == incoming.funcVal
    scopeSet(evaluator.scope, "patch", patch)
    let marked = evaluator.run("update (scope #{}) patch")
    check marked.scopeMetadata != nil
    check dictGet(marked.dictVal, reference).funcVal == incoming.funcVal
    check evaluator.run("len (update (scope #{}) patch)").intVal == 4

  test "reserved outputs preserve callback iteration and shallow data":
    check toJson(run("""
      xs: #[1, 2, 3]
      mapped: map (fn {n} [if [n = 1] [xs[1]: 9]; n]) xs
      ys: #[1, 2, 3]
      filtered: filter (fn {n} [if [n = 1] [ys[1]: 8]; n < 8]) ys
      shared: #{n: 7}
      input: #[shared]
      appended: add input shared
      appended[1].n: 9
      #[mapped, filtered, xs, ys, len input, input[0].n,
        zip #[] #[1], keys #{}, values (scope #{}), items #{}]
    """)) == %*[[1, 2, 3], [1, 2, 3], [1, 9, 3], [1, 8, 3], 1, 9, [], [], [], []]

  test "multiple emit arguments preserve message order and single native data":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check evaluator.run("emit 'audit' 'first' 7 #[8, 9]").kind == vkNone
    check toJson(evaluator.effects[0])["message"] == %"first 7 #[8, 9]"
    let message = listValue(@[intValue(7)])
    discard invoke(scopeGet(evaluator.root, "emit"), [stringValue("audit"), message], evaluator.scope)
    check dictGet(evaluator.effects[1].dictVal, stringValue("message")).listVal == message.listVal

  test "Scope traversal and parameter membership retain validation behavior":
    let root = newScopeRef()
    let middle = newScopeRef(root)
    let leaf = newScopeRef(middle)
    check rootScope(leaf) == root
    root.parent = newScopeRef()
    check rootScope(leaf) == root.parent
    check toJson(run("""
      description: get-sig (fn {x, y: `int`} [x])
      #[has description.parameters[0] 'name', has description.parameters[0] 'type',
        has description.parameters[1] `type`, has description.parameters[1] 'missing',
        (do [has description.parameters[0] 1]).status,
        (do ['bad' / 0]).error.message,
        (do [1 / 'bad']).error.message]
    """)) == %*[true, false, true, false, "`err`", "Division by zero", "Expected a number"]

  test "immediate pipe getters read once while pipe values remain data":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var reads = 0
    let add = scopeGet(evaluator.root, "core-add")
    let piped = pipeValue(getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      add))
    check invoke(piped, [intValue(7), intValue(9)], evaluator.scope).intVal == 16
    check reads == 1
    let data = read(piped, evaluator.scope)
    check data.kind == vkPipe and data.pipeVal[].funcVal == add.funcVal
    check reads == 2
    expect ValueError:
      discard invoke(pipeValue(piped), [intValue(7), intValue(9)], evaluator.scope)
    check reads == 2
    check toJson(evaluator.run("keep: fn {value} [return value]; type-of (core-add |keep)")) == %"`function`"

  test "assignment detaches the working stack before RHS reads and keeps replay independent":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let code = bindCode(convertProgram(parser.parseAst("answer: 0"), parser), evaluator.scope)
    let setter = code.prepared.expressions[0][0]
    var stack: seq[SlipValue]
    var reads = 0
    stack = @[getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      check stack.len == 0
      intValue(7))]
    check invoke(setter, [], evaluator.scope, stack).intVal == 7
    check stack.len == 0 and reads == 1
    check toJson(evaluator.run("""
      state: scope #{calls: 0}
      next: fn {} [state.calls: + 1; state.calls]
      rows: #[#{n: 10}, #{n: 20}, #{n: 30}]
      changed: rows.n: + (next) * 2
      #[changed, rows.n, state.calls]
    """)) == %*[[22, 44, 66], [22, 44, 66], 3]

  test "composite dispatch retains captures live forward names guards and specificity":
    check toJson(run("""
      A: scope #{}
      B: create A
      original: create B
      select: fn {x} ['fallback']
      select: fn {x: A or int} ['base']
      select: fn {x: A and B |where true} ['child']
      A: scope #{}
      forward: fn {x} ['fallback']
      forward: fn {x: Later or int} ['live']
      Later: scope #{}
      first: create Later
      before: forward first
      Later: scope #{}
      #[select original, select (create A), select 7,
        before, forward first, forward (create Later)]
    """)) == %*["child", "fallback", "base", "live", "fallback", "live"]

  test "integer power preserves native edge and domain behavior":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let power = scopeGet(evaluator.root, "core-pow")
    for base in -3 .. 3:
      var expected = 1
      for exponent in 0 .. 10:
        let value = invoke(power, [intValue(base), intValue(exponent)], evaluator.scope)
        check value.kind == vkInt and value.intVal == expected
        expected *= base
    for base in [low(int), high(int)]:
      check invoke(power, [intValue(base), intValue(1)], evaluator.scope).intVal == base
    check invoke(power, [intValue(-2), intValue(sizeof(int) * 8 - 1)], evaluator.scope).intVal == low(int)
    let negative = invoke(power, [intValue(2), intValue(-2)], evaluator.scope)
    check negative.kind == vkFloat and negative.floatVal == 0.25
    for base in [0, 1, -1]:
      check invoke(power, [intValue(base), intValue(high(int))], evaluator.scope).intVal == base
    when compileOption("overflowChecks"):
      expect OverflowDefect: discard invoke(power, [intValue(high(int)), intValue(2)], evaluator.scope)
    expect ValueError: discard invoke(power, [stringValue("bad"), intValue(1)], evaluator.scope)

  test "empty Scope bindings support reads growth and overlay ownership":
    let parent = newScopeRef()
    bindLocal(parent, "inherited", intValue(7))
    let empty = newScopeRef(parent)
    check not empty.bindings.isNil and empty.bindings.len == 0
    check not empty.bindings.hasKey("missing")
    check scopeGet(empty, "inherited").intVal == 7
    for i in 0 ..< 100: bindLocal(empty, "key-" & $i, intValue(i))
    check empty.bindings.len == 100
    check scopeGet(empty, "key-99").intVal == 99
    check toJson(run("""
      target: scope #{}
      here: current-scope
      observed: run-with [added: 9; current-scope] target
      #[target.added, observed = here, has here 'added']
    """)) == %*[9, true, false]

  test "JSON and display boundaries retain empty wide nested and native integer values":
    let data = dictValue()
    for i in 0 ..< 80:
      dictSet(data.dictVal, stringValue("key-" & $i), listValue(@[intValue(i), noneValue()]))
    dictSet(data.dictVal, stringValue("limits"), listValue(@[intValue(low(int)), intValue(high(int))]))
    dictSet(data.dictVal, stringValue("empty"), listValue(@[dictValue(), listValue()]))
    check valueEqual(fromJson(toJson(data)), data)
    check display(fromJson(%*[1, "two", [3], {"four": 4}])) == "#[1, two, #[3], #{four: 4}]"
    dictSet(data.dictVal, intValue(1), noneValue())
    expect ValueError: discard toJson(data)
