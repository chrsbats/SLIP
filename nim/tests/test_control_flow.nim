import std/[json, os, unittest]
import slip_nim

let
  testsDir = currentSourcePath().parentDir
  repoRoot = testsDir.parentDir.parentDir
  parser = loadSlipParser(repoRoot)

proc run(source: string): JsonNode =
  toJson(runCode(newEvaluator(parser, backgroundIO = false), convertProgram(parser.parseAst(source), parser)))

suite "native control flow and scopes":
  test "if and when select blocks in the caller scope":
    check run("if [true] [1] [2]") == %1
    check run("if [false] [1] [2]") == %2
    check run("x: 0\nwhen [true] [x: 2]\nx") == %2

  test "while updates the caller scope":
    check run("x: 0\nwhile [x < 3] [x: x + 1]\nx") == %3

  test "foreach iterates lists and key/value maps":
    check run("sum: 0\nforeach {x} #[1, 2, 3] [sum: sum + x]\nsum") == %6
    check run("""
      sum: 0
      foreach {key, value} #{a: 1, b: 2} [sum: sum + value]
      sum
    """) == %3

  test "for counts with the caller-visible loop variable":
    check run("sum: 0\nfor {i} 0 3 [sum: sum + i]\nsum") == %3

  test "return exits a user function":
    check run("""
      f: fn {x} [if [x < 0] [return 0] [x + 1]]
      #[f -1, f 2]
    """) == %[0, 3]

  test "do and run-with execute code blocks":
    check run("outcome: do [1 + 2]\noutcome.value") == %3
    check run("s: scope #{}\nrun-with [a: 1] s\ns.a") == %1

  test "scope creation and prototype inheritance":
    check run("s: scope #{a: 1}\ns.a") == %1
    check run("""
      parent: scope #{a: 1}
      child: create parent
      child.a
    """) == %1
