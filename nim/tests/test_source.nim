import std/[json, math, os, unittest]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)

suite "native symbolic source and value boundaries":
  test "both quote styles retain escapes framing and relative indentation":
    for quote in ["'", "\""]:
      for example in [("\\nHello.\\n", "\nHello.\n"),
                      ("  Hello.  ", "  Hello.  "),
                      ("\n      Hello.  \n        Welcome.\n", "Hello.  \n  Welcome."),
                      ("\r\n    Hello.\r\n    Welcome.\r\n", "Hello.\nWelcome."),
                      ("\n\n    Hello.\n\n", "\nHello.\n"),
                      ("\n\tHello.\n\t\tWelcome.\n", "Hello.\n\tWelcome.")]:
        let evaluator = newEvaluator(parser, backgroundIO = false)
        let value = evaluator.run(quote & example[0] & quote)
        check value.strVal == example[1]
        let restored = evaluator.run(formatSource(value))
        check restored.kind == value.kind and restored.strVal == value.strVal

  test "symbolic printing round trips directly without executing saved operations":
    for source in ["none; true; false; -1; 1.25; 'a\\nb\\t\\\\c'; '雪'",
                   "\"hello {{name}}!\"; \"a\\n{{1 + 2}}\\nend\"",
                   "[]; [x + 1]; [x: 1; x + 2]; (1 + 2); (x: 1; x)",
                   "#[]; #{}; #[1, 'x', [y]]; #{'a.b': 1, nested: #[false, none]}",
                   "fn {x: `number`, rest... |where x > 0} [x + 1]",
                   "x: 1; /x; |map; ~obj.x; `obj.x:`; `~obj.x`; `|map`",
                   "items[1]; items[(index + 1)].name; data(key); .hp",
                   "items[.hp > 20].name; items[< 10]; xs[:]; xs[1:]; xs[:5]",
                   "../x; ./x; a::b; ../../x; [a, b.x]: #[1, 2]",
                   "{x: {int or string}, rest... -> `int`}; {x: Base and (Child or Other)}"]:
      let code = convertProgram(parser.parseAst(source), parser)
      let printed = formatSource(codeValue(code))
      let restored = convertProgram(parser.parseAst(printed), parser).nodes[0].items[0]
      check restored.kind == vkCode
      check valueEqual(codeValue(code), restored)
      check formatSource(restored) == printed

  test "printed multiline code retains call and statement boundaries":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let code = convertProgram(parser.parseAst("""
      choose: fn {x} [if [x > 1] [y: x + 1; y * 2] [y: 0; y]]
      #[choose 2, choose 0]
    """), parser)
    let printed = formatSource(codeValue(code))
    check toJson(evaluator.run("run " & printed)) == %[6, 0]

  test "binary kinds use little endian packing and live retained constructors":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("encode: fn {x} [u16#[x, x + 1]]")
    let function = scopeGet(evaluator.scope, "encode")
    function.funcVal.methods[0].code.nodes.setLen(0)
    evaluator.parser = SlipParser()
    for input in [256, 258]:
      let value = invoke(function, [intValue(input)], evaluator.scope)
      check value.kind == vkBytes
      check toJson(value) == %[input mod 256, 1, (input + 1) mod 256, 1]
    for kind in ["u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "f32", "f64", "b1"]:
      let code = convertProgram(parser.parseAst(kind & "#[]"), parser)
      let printed = formatSource(codeValue(code))
      let restored = convertProgram(parser.parseAst(printed), parser).nodes[0].items[0]
      check valueEqual(codeValue(code), restored)
      check newEvaluator(parser, backgroundIO = false).run(kind & "#[]").strVal.len == 0

  test "binary text conversion and data printing are explicit boundaries":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      #[to-str u8#[65, 66, 67], to-str u8#[255], to-str u8#[226, 130],
        len u16#[7, 8], (u8#[65, 66])[0], (u8#[65, 66])[1:2] = u8#[66],
        65 in u8#[65, 66], u8#[65] + u8#[66] = u8#[65, 66]]
    """)) == %*["ABC", "�", "�", 4, 65, true, true, true]
    for source in ["i16#[32768]", "i32#[2147483648]", "u8#['bad']", "f32#['bad']"]:
      expect ValueError: discard evaluator.run(source)

  test "float source preserves type negative zero and non-exponent syntax":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    for number in [1e-20, 1e20, 0.0, 1.0, -0.0]:
      let restored = evaluator.run(formatSource(floatValue(number)))
      check restored.kind == vkFloat and restored.floatVal == number
      check restored.floatVal.classify == number.classify
    expect ValueError: discard formatSource(floatValue(Inf))

  test "injections preserve callable data identity and validate argument boundaries":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("zero: fn {} [7]; take: fn {value} [return value]")
    let zero = scopeGet(evaluator.scope, "zero")
    check evaluator.run("run [(inject zero)]").intVal == 7
    let result = evaluator.run("run [(inject take) (inject zero)]")
    check result.funcVal == zero.funcVal
    expect ValueError: discard evaluator.run("run [(inject core-add 1 2)]")

  test "signatures detach ordered records and accept mapping descriptions":
    check toJson(newEvaluator(parser, backgroundIO = false).run("""
      description: sig #{parameters: #[#{name: 'x', type: `int`}, #{name: 'rest'}]}
      f: fn description [#[x, rest]]
      copied: get-sig `f`
      copied.parameters[0].type: `string`
      ~copied.parameters[0].type
      #[f 7 'value', has copied.parameters[0] 'type', copied.positional]
    """)) == %*[[7, "value"], false, ["x", "rest"]]

  test "signature compatibility views derive ordered names and annotations":
    check toJson(newEvaluator(parser, backgroundIO = false).run("""
      description: get-sig (fn {x, y: `int`} [x])
      #[description.positional, description.param-order,
        description.keywords.y = `int`]
    """)) == %*[["x"], [["x", nil], ["y", "`int`"]], true]
