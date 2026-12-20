import std/[json, os, strutils, unittest]
import slip_nim

let
  testsDir = currentSourcePath().parentDir
  repoRoot = testsDir.parentDir.parentDir
  parser = loadSlipParser(repoRoot)

proc run(source: string): JsonNode =
  let evaluator = newEvaluator(parser, backgroundIO = false)
  toJson(runCode(evaluator, convertProgram(parser.parseAst(source), parser)))

suite "native execution slice":
  test "flat left-to-right evaluation and bindings":
    check run("1 + 2 * 3") == %9
    check run("a: 1\nb: a + 2\nb") == %3
    check run("a: 1\na: a + 1\na") == %2

  test "prefix calls and pipes use the accumulator":
    expect ValueError: discard run("+ 1 2")
    check run("add 1 2") == %3
    check run("1 |core-add 2") == %3

  test "native lists, dicts, and paths":
    check run("#[1, 2]") == %[1, 2]
    check run("#{a: 1, b: 2}") == %*{"a": 1, "b": 2}
    check run("a: #{b: 2}\na.b") == %2
    check run("a: #[10, 20]\na[1]") == %20
    check run("a: #[10, 20]\na[0:2]") == %[10, 20]

  test "general-key dicts keep native key types":
    let data = dictValue()
    discard dictSet(data.dictVal, intValue(1), stringValue("one"))
    discard dictSet(data.dictVal, boolValue(false), stringValue("false"))
    discard dictSet(data.dictVal, noneValue(), stringValue("none"))
    check dictHas(data.dictVal, intValue(1))
    check not dictHas(data.dictVal, stringValue("1"))
    check dictHas(data.dictVal, boolValue(false))
    check dictHas(data.dictVal, noneValue())

  test "containment follows native container semantics":
    check run("'a' in #{a: 1}") == %true
    check run("has #{a: 1} 'a'") == %true
    check run("1 in #[1, 2]") == %true
    check run("3 in #[1, 2]") == %false

  test "logical operators short-circuit and return the selected operand":
    check run("false and (1 / 0)") == %false
    check run("true or (1 / 0)") == %true
    check run("true and 42") == %42
    check run("false or 7") == %7

  test "UTF-8 strings use Nim byte length, indexing, and slicing":
    check run("len 'café'") == %5
    check run("len '🙂'") == %4
    check run("x: 'café'\nx[1]") == %"a"
    check run("x: 'café'\nx[1:3]") == %"af"
    check run("x: 'café'\nx[3:5]") == %"é"
    check run("x: 'café'\nx[3]").getStr.len == 1

  test "interpolated strings evaluate holes in the current scope":
    check run("name: 'world'\n\"Hello, {{name}}!\"") == %"Hello, world!"
    check run("x: 4\n\"value {{x + 1}}\"") == %"value 5"
    check run("\"total {{(2 + 3) * 2}}\"") == %"total 10"
    check run("\"plain text\"") == %"plain text"

  test "interpolated strings dedent multiline templates":
    check run("name: 'SLIP'\n\"\n  Hello,\n  {{name}}!\n\"") == %"Hello,\nSLIP!"

  test "interpolation failures propagate":
    expect KeyError:
      discard run("\"{{missing-name}}\"")
    expect ValueError:
      discard run("\"{{1 + }\"")

  test "stream literals must fit a native integer before packing":
    for source in ["u64#[18446744073709551615]", "i64#[9223372036854775808]"]:
      try:
        discard parseCode(parser, source)
        fail()
      except ValueError as error:
        check "outside of valid range" in error.msg

  test "ordinary integers follow the Nim target and build checks":
    check run($high(int)) == %high(int)
    check run($low(int)) == %low(int)
    expect ValueError:
      discard run($high(int) & "0")
    when compileOption("overflowChecks"):
      expect OverflowDefect:
        discard run($high(int) & " + 1")
    else:
      proc addNative(a, b: int): int = a + b
      let limit = parseInt($high(int))
      check run($limit & " + 1") == %addNative(limit, 1)
    expect ValueError:
      discard run("1 / 0")
