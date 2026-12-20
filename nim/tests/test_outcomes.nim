import std/[json, os, sequtils, strutils, unittest]
import slip_nim

let
  testsDir = currentSourcePath().parentDir
  repoRoot = testsDir.parentDir.parentDir
  parser = loadSlipParser(repoRoot)

proc run(source: string): JsonNode =
  let evaluator = newEvaluator(parser, backgroundIO = false)
  toJson(runCode(evaluator, convertProgram(parser.parseAst(source), parser)))

suite "outcomes and effects":
  test "do returns a successful outcome":
    let outcome = run(
      "probe: do [10 + 20]\n#[probe.status, probe.value, probe.error, probe.effects]"
    )
    check outcome[0] == %"`ok`"
    check outcome[1] == %30
    check outcome[2] == newJNull()
    check outcome[3] == newJArray()

  test "do captures structured domain failures":
    let outcome = run("""
probe: do [fail `not-found` #{item-id: "item-1"}]
#[probe.status, probe.value, probe.error.kind, probe.error.code, probe.error.data.item-id]
""")
    check outcome[0] == %"`err`"
    check outcome[1] == newJNull()
    check outcome[2] == %"`domain`"
    check outcome[3] == %"`not-found`"
    check outcome[4] == %"item-1"

  test "do captures runtime failures":
    let outcome = run("probe: do [1 / 0]\n#[probe.status, probe.error.kind, probe.error.code, probe.error.message]")
    check outcome[0] == %"`err`"
    check outcome[1] == %"`runtime`"
    check outcome[2] == %"`zero-division-error`"
    check "Division by zero" in outcome[3].getStr

  test "do captures only effects emitted inside the block":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let value = toJson(runCode(evaluator, convertProgram(parser.parseAst("""
emit "test" "before"
probe: do [emit "test" "inside"; 7]
emit "test" "after"
#[probe.value, probe.effects[0].message]
"""), parser)))
    check value[0] == %7
    check value[1] == %"inside"
    check evaluator.effects.len == 3
    check evaluator.effects.mapIt(toJson(it)["message"].getStr) ==
      @["before", "inside", "after"]

  test "return passes through do":
    check run("f: fn {} [do [return 7]; 99]\nf") == %7

  test "unhandled failures preserve code and data":
    var caught = false
    try:
      discard run("fail `invalid` #{field: 'name'}")
    except SlipFailure as failure:
      caught = true
      check failure.code == "invalid"
      check failure.msg == "invalid"
      check toJson(failure.data) == %*{"field": "name"}
    check caught
