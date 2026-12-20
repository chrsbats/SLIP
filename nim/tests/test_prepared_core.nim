import std/[json, os, strutils, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

proc run(source: string): SlipValue = newEvaluator(parser, backgroundIO = false).run(source)

suite "prepared native execution contracts":
  test "definitions capture native operators and retain live operands":
    check toJson(run("""
      f: fn {x} [x + 1]
      /+: |core-sub
      g: fn {x} [x + 1]
      #[f 10, f 20, g 10]
    """)) == %[11, 21, 9]

  test "parameters and member reads stay invocation dependent":
    check toJson(run("""
      apply: fn {operation, value} [operation value 1]
      read: fn {object} [object.hp]
      #[apply core-sub 10, apply core-add 10,
        read #{hp: 7}, read #{hp: 9}]
    """)) == %[9, 11, 7, 9]

  test "function arguments stay values and explicit groups call once":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("clock: fn {} [emit 'clock' 7; 7]; keep: fn {x} [return x]")
    check evaluator.run("keep clock").kind == vkFunction
    check evaluator.effects.len == 0
    check evaluator.run("keep (clock)").intVal == 7
    check evaluator.effects.len == 1
    expect ValueError: discard evaluator.run("core-add 1 core-sub 1 2")

  test "head functions always require their declared arguments":
    expect ValueError: discard run("add")
    expect ValueError: discard run("(add)")

  test "completed grouped callable results remain data":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("make: fn {} [fn {} [emit 'called' 7; 7]]")
    for source in ["make", "(make)", "((make))", "keep: (make)"]:
      check evaluator.run(source).kind == vkFunction
    check evaluator.effects.len == 0
    check evaluator.run("call (make)").intVal == 7
    check evaluator.effects.len == 1

  test "retained lists hold the original native procedure values":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("f: fn {x} [core-add x 1]")
    let methodRef = scopeGet(evaluator.scope, "f").funcVal.methods[0]
    let prepared = methodRef.code.prepared
    check prepared.expressions[0][0].kind == vkFunction
    check prepared.expressions[0][0].funcVal == scopeGet(evaluator.root, "core-add").funcVal
    check methodRef.body.nodes[0].items[0].kind == vkPath
    # Poison symbolic source. A warm AST conversion/walk would now fail.
    methodRef.code.nodes[0].items[0] = stringValue("unprepared head")
    check evaluator.run("f 10").intVal == 11
    check evaluator.run("f 20").intVal == 21
    check methodRef.code.prepared == prepared

  test "nested constructors interpolation and controls reuse preparation":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("work: fn {x} [#[\"value {{x + 1}}\", if [true] [x + 2]]]")
    let methodRef = scopeGet(evaluator.scope, "work").funcVal.methods[0]
    let prepared = methodRef.code.prepared
    methodRef.code.nodes.setLen(0)
    evaluator.parser = SlipParser()
    let function = scopeGet(evaluator.scope, "work")
    check toJson(invoke(function, @[intValue(10)], evaluator.scope)) == %*["value 11", 12]
    check toJson(invoke(function, @[intValue(20)], evaluator.scope)) == %*["value 21", 22]
    check methodRef.code.prepared == prepared

  test "dynamic loop signatures shadow captures only in the current call":
    check toJson(run("""
      target: core-function `core-add`
      probe: fn {vars} [
        before: target 10 3
        foreach vars #[core-function `core-sub`] [none]
        #[before, target 10 3]
      ]
      target: core-function `core-mul`
      #[probe {target}, probe {target}]
    """)) == %*[[13, 7], [13, 7]]

  test "derived binder selection is unread during binding and read once per call":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var reads = 0
    let each = scopeGet(evaluator.root, "foreach")
    scopeSet(evaluator.scope, "each", getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      each))
    discard evaluator.run("""
      target: core-function `core-add`
      probe: fn {} [
        before: target 10 3
        each {target} #[core-function `core-sub`] [none]
        #[before, target 10 3]
      ]
      target: core-function `core-mul`
    """)
    check reads == 0
    check toJson(evaluator.run("probe")) == %[13, 7]
    check toJson(evaluator.run("probe")) == %[13, 7]
    check reads == 2

  test "raw same-scope execution observes newly introduced loop names":
    for wrapper in ["run-with [BODY] (scope #{})", "when [true] [BODY]",
                    "cond #[#[[true], [BODY]]]"]:
      let source = "target: core-function `core-add`; " & wrapper.replace("BODY", """
        before: target 10 3
        foreach {target} #[core-function `core-sub`] [none]
        #[before, target 10 3]
      """)
      check toJson(run(source)) == %[13, 7]

  test "SLIP controls retain original captures and caller-owned effects":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("""
      operation: core-function `core-add`
      probe: fn {x} [
        result: 0
        when [true] [result: operation x 3; emit 'when' result]
        cond #[#[[true], [result: operation result 1; emit 'cond' result]]]
        result
      ]
      operation: core-function `core-sub`
    """)
    check evaluator.run("probe 10").intVal == 14
    check evaluator.run("probe 20").intVal == 24
    check evaluator.effects.len == 4
    check toJson(evaluator.effects[0])["message"] == %13
    check toJson(evaluator.effects[3])["message"] == %24

  test "nested run-with preserves lexical identity target writes and effects":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      here: current-scope
      first: scope #{}
      second: scope #{}
      observed: run-with [
        a: 1
        run-with [b: 2; emit 'nested' b; current-scope] second
      ] first
      observed.c: 3
      #[observed = here, first.a, second.b, c]
    """)) == %*[true, 1, 2, 3]
    check evaluator.effects.len == 1

  test "fresh Code graphs share preparation while explicit execution sees edits":
    check toJson(run("""
      make-code: fn {} [[[1]]]
      first: make-code
      second: make-code
      first[0][0][0][0]: 2
      #[second[0][0][0][0], run (run first)]
    """)) == %[1, 2]
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let argumentCode = convertProgram(parser.parseAst("7"), parser)
    discard evaluator.run("keep: fn {code} [return code]")
    check invoke(scopeGet(evaluator.scope, "keep"), @[codeValue(argumentCode)],
                 evaluator.scope).codeVal == argumentCode

  test "call invokes and setters preserve already-produced data and exact arity":
    check toJson(run("""
      value: 7
      rejected: do [call 'value:' #[]]
      before: value
      call 'value:' #[none]
      #[rejected.status, before, value]
    """)) == %*["`err`", 7, nil]
    expect ValueError: discard run("call 7")

  test "deletion retains empty ancestors and prototype bindings":
    check toJson(run("""
      object: scope #{child: scope #{leaf: 7}}
      removed: (~object.child.leaf)
      #[removed, len object.child, has object 'child']
    """)) == %*[7, 0, true]
    expect ValueError: discard run("scope #{meta: 1}")

  test "native generic identity retains method extension":
    check toJson(run("""
      choose: fn {x: `int`} ['integer']
      saved: core-function `choose`
      choose: fn {x: `string`} ['text']
      #[saved 1, saved 'value']
    """)) == %*["integer", "text"]

  test "dispatch observes prototype identity and declared parameter order":
    check toJson(run("""
      A: scope #{}
      B: create A
      unrelated: scope #{}
      choose: fn {value} ['fallback']
      choose: fn {value: A} ['A']
      choose: fn {value: B} ['B']
      #[choose (create B), choose (create A), choose unrelated]
    """)) == %*["B", "A", "fallback"]

  test "both signature guards and attached guards retain their captures":
    check toJson(run("""
      accept: core-function `core-gt`
      first: fn {x} [false]
      first: fn {x |where accept x 0} [true]
      second: fn {x} [false]
      second: fn {x} [true] |where [accept x 0]
      accept: core-function `core-lt`
      #[first 1, second 1]
    """)) == %*[true, true]

  test "unselected branch getters are not evaluated":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var reads = 0
    scopeSet(evaluator.scope, "unexpected", getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      raise newException(ValueError, "unselected getter")))
    check evaluator.run("if [false] unexpected [7]").intVal == 7
    check reads == 0

  test "return stops later argument effects and passes through do":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check evaluator.run("f: fn {} [do [core-add (return 7) (emit 'bad' 1)]; 99]; f").intVal == 7
    check evaluator.effects.len == 0

  test "member-selected binders prepare local shadow fallbacks without reading members":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var reads = 0
    let each = scopeGet(evaluator.root, "foreach")
    let tools = scopeValue()
    scopeSet(tools.scopeVal, "each", getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      each))
    scopeSet(evaluator.scope, "tools", tools)
    discard evaluator.run("""
      target: core-function `core-add`
      probe: fn {} [
        tools.each {target} #[core-function `core-sub`] [none]
        target 10 3
      ]
    """)
    check reads == 0
    check evaluator.run("probe").intVal == 7
    check evaluator.run("probe").intVal == 7
    check reads == 2

  test "composite signatures retain original prototypes after rebinding":
    check toJson(run("""
      A: scope #{}
      B: scope #{}
      old: create A
      Both: {A or B}
      choose: fn {x} ['fallback']
      choose: fn {x: A or B} ['typed']
      aliased: fn {x} ['fallback']
      aliased: fn {x: Both} ['typed']
      A: scope #{}
      #[choose old, choose (create A), aliased old, aliased (create A)]
    """)) == %*["typed", "fallback", "typed", "fallback"]

  test "dictionary definitions dispatch and retain generic extension identity":
    check toJson(run("""
      data: #{}
      data.f: fn {x: `int` |where x > 0} ['integer']
      bad-type: do [data.f 'bad']
      bad-guard: do [data.f 0]
      saved: core-function `data.f`
      data.f: fn {x: `string`} ['text']
      #[bad-type.status, bad-guard.status, saved 1, saved 'value']
    """)) == %*["`err`", "`err`", "integer", "text"]

  test "loop variables replace callable values rather than adding methods":
    check toJson(run("""
      statuses: #[]
      foreach {f} #[fn {} [1], fn {x} [2]] [
        out: do [f]
        statuses: add statuses #[out.status]
      ]
      statuses
    """)) == %*["`ok`", "`err`"]

  test "invalid native arguments produce Outcomes instead of variant defects":
    for source in ["call core-add 7", "while 1 [none]", "foreach 1 #[] [none]",
                   "run-with [none] 7", "run 7", "core-bind [none] 7",
                   "core-execute [none] 7", "get-sig 7", "reverse 7",
                   "map core-add 7", "range 'bad'", "create 7", "do 7",
                   "value: 7; value[0:1]", "value: #[1]; edge: 'bad'; value[edge:]"]:
      let value = run("do [" & source & "]")
      check toJson(value)["status"] == %"`err`"
      check toJson(value)["error"]["kind"] == %"`runtime`"

  test "grouped path bases retain native object identity":
    check toJson(run("""
      object: scope #{value: 7}
      choose: fn {} [return object]
      (choose).value: 9
      #[(choose).value, object.value]
    """)) == %[9, 9]

  test "native dictionary keys retain referenced values and iterate their identity":
    proc makeData(): SlipValue =
      result = dictValue()
      let key = listValue(@[intValue(7)])
      dictSet(result.dictVal, key, intValue(9))
    let data = makeData()
    let evaluator = newEvaluator(parser, backgroundIO = false)
    scopeSet(evaluator.scope, "data", data)
    let keys = evaluator.run("result: #[]; foreach {key} data [result: add result #[key]]; result")
    let key = keys.listVal.items[0]
    check key.kind == vkList and key.listVal.items[0].intVal == 7
    check dictHas(data.dictVal, key)
    key.listVal.items[0] = intValue(11)
    check dictGet(data.dictVal, key).intVal == 9

  test "assignment right-hand sides use the same call-head binding rules":
    check run("""
      target: core-function `core-add`
      tools: scope #{each: core-function `foreach`}
      probe: fn {} [
        ignored: tools.each {target} #[core-function `core-sub`] [none]
        target 10 3
      ]
      probe
    """).intVal == 7
    expect ValueError: discard run("plus: |core-add; answer: plus 1 2")
    check toJson(run("""
      plus: |core-add
      answer: 1 plus 2
      counter: 10
      counter: plus 2
      #[answer, counter]
    """)) == %[3, 12]
