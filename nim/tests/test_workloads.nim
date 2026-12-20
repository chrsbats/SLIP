import std/[json, os, unittest]
import slip_nim

let
  root = currentSourcePath().parentDir.parentDir.parentDir
  parser = loadSlipParser(root)
  evaluator = newEvaluator(parser, backgroundIO = false)
  fixture = parseFile(currentSourcePath().parentDir / "fixtures" / "workloads.json")

discard evaluator.run(readFile(root / "benchmarks" / "python_overhead.slip"))

suite "unchanged preloaded native workloads":
  test "raw and bound chain preserve inputs":
    let frame = newScopeRef(evaluator.root)
    let raw = parseCode(parser, "a + b * c - 1")
    for i, name in ["a","b","c"]: bindLocal(frame, name, intValue([10,5,2][i]))
    for code in [raw, bindCode(raw, frame)]:
      for _ in 0..1:
        check execute(code, frame).intVal == 29
        for i, name in ["a","b","c"]: check scopeGet(frame, name).intVal == [10,5,2][i]

  test "all three real workload algorithms retain results inputs and effects":
    for item in fixture["cases"]:
      let function = scopeGet(evaluator.scope, item["name"].getStr)
      let args = fromJson(item["arguments"]).listVal.items
      let expected = item["expected"]
      for _ in 0 ..< 3:
        check toJson(invoke(function, args, evaluator.scope)) == expected
        check toJson(listValue(args)) == item["arguments"]
        check evaluator.effects.len == 0

  test "zero and smaller inputs retain ordinary loop behavior":
    for name in ["loop-sum", "function-calls"]:
      let function = scopeGet(evaluator.scope, name)
      check invoke(function, @[intValue(0)], evaluator.scope).intVal == 0
      check invoke(function, @[intValue(7)], evaluator.scope).intVal ==
        (if name == "loop-sum": 21 else: 7)
    check toJson(invoke(scopeGet(evaluator.scope, "traverse-objects"),
                       @[listValue()], evaluator.scope)) == %[0, 0]
    let input = %*[[{"visible": false}, {"visible": true, "stats": {"weight": 9}}]]
    let args = fromJson(input)
    for _ in 0..1:
      check toJson(invoke(scopeGet(evaluator.scope, "traverse-objects"),
                         args.listVal.items, evaluator.scope)) == %[1, 9]
      check toJson(args) == input and evaluator.effects.len == 0
