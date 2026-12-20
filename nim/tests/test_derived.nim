import std/[json, os, unittest]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)

suite "native schema derived-read and example boundaries":
  test "schema errors collect nested leaves in declared field order":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let outcome = evaluator.run("""
      Address: schema #{zip: `int`}
      Profile: schema #{name: `string`, address: Address, age: `int`}
      do [validate #{name: 7, address: #{zip: 'wrong'}} Profile]
    """)
    let error = dictGet(outcome.dictVal, stringValue("error"))
    check valueEqual(dictGet(error.dictVal, stringValue("code")), pathValue("invalid"))
    let errors = dictGet(error.dictVal, stringValue("data")).listVal.items
    check errors.len == 3
    for i, name in ["name", "zip", "age"]:
      check dictGet(errors[i].dictVal, stringValue("field")).strVal == name
    check dictGet(errors[2].dictVal, stringValue("error")).strVal == "field is required"
    expect ValueError: discard evaluator.run("validate 1 Profile")
    expect ValueError: discard evaluator.run("validate #{} 1")

  test "validation retains default and supplied native identities":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("""
      fallback: #[1]
      supplied: #[2]
      T: schema #{values: default fallback, other: `list`}
      normalized: validate #{other: supplied, extra: 9} T
    """)
    let normalized = scopeGet(evaluator.scope, "normalized").dictVal
    check dictGet(normalized, stringValue("values")).listVal == scopeGet(evaluator.scope, "fallback").listVal
    check dictGet(normalized, stringValue("other")).listVal == scopeGet(evaluator.scope, "supplied").listVal
    check not dictHas(normalized, stringValue("extra"))

  test "refs and cells retain definition frames and caller effects":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      make: fn {x} [cell {value: `x`} [emit 'read' value; value + 1]]
      a: make 7
      b: make 20
      #[a, b, a]
    """)) == %[8, 21, 8]
    check evaluator.effects.len == 3
    for i, value in [7, 20, 7]:
      check dictGet(evaluator.effects[i].dictVal, stringValue("message")).intVal == value
    for source in ["ref `x:`", "cell {x} [x]", "cell {x...} [x]"]:
      expect ValueError: discard evaluator.run(source)

  test "refs follow explicit live paths while saved native containers keep identity":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      data: #{nested: #{hp: 10}}
      saved: data.nested
      live: ref `data.nested.hp`
      data.nested: #{hp: 20}
      saved.hp: 7
      #[saved.hp, live, data.nested.hp]
    """)) == %[7, 20, 20]

  test "examples preserve declared signatures methods and float samples":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("f: fn {x} [x]; before: get-sig f; example f {x: 2.0 -> 2.0}")
    let function = scopeGet(evaluator.scope, "f").funcVal
    check function.methods.len == 1
    check valueEqual(evaluator.run("get-sig f"), scopeGet(evaluator.scope, "before"))
    let examples = metaGet(function.meta, "examples").listVal.items
    check examples[0].sigVal.params[0].annotation.kind == vkFloat
    check evaluator.run("test f").intVal == 1

  test "test-all exposes structured failures and failing sample indexes":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let outcome = evaluator.run("""
      module: scope #{}
      run-with [
        f: fn {x} [x + 1] |example {x: 1 -> 2} |example {x: 1 -> 3}
        g: fn {x} [x] |example {x: 1 -> 1}
      ] module
      do [test-all module]
    """)
    let summary = dictGet(dictGet(outcome.dictVal, stringValue("error")).dictVal, stringValue("data"))
    check dictGet(summary.dictVal, stringValue("with-examples")).intVal == 2
    check dictGet(summary.dictVal, stringValue("passed")).intVal == 1
    check dictGet(summary.dictVal, stringValue("failed")).intVal == 1
    try:
      discard evaluator.run("test module.f")
      check false
    except SlipFailure as error:
      check error.code == "test-failed"
      check toJson(error.data) == %*[{"index": 1, "expected": 3, "actual": 2}]

  test "public marks detached metadata and guards execute once":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("""
      guard: fn {x} [emit 'guard' x; x > 0]
      f: fn {x} [x] |where [guard x]
      published: public f
    """)
    let original = scopeGet(evaluator.scope, "f").funcVal
    let published = scopeGet(evaluator.scope, "published").funcVal
    check original != published
    check not isTruthy(metaGet(original.meta, "public"))
    check isTruthy(metaGet(published.meta, "public"))
    check original.methods[0] == published.methods[0]
    check metaGet(original.methods[0].meta, "guards").listVal.items.len == 1
    check evaluator.run("published 7").intVal == 7
    check evaluator.effects.len == 1
