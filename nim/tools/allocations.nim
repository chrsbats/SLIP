## Build separately with -d:release -d:nimTypeNames. Count native allocator
## events only during invocation; parsing, warmup and assertions are outside.
import std/[json, os]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir

proc measure() =
  let evaluator = newEvaluator(loadSlipParser(root))
  defer: evaluator.close()
  discard evaluator.run(readFile(root / "benchmarks/python_overhead.slip"))
  for item in parseFile(root / "nim/tests/fixtures/workloads.json")["cases"]:
    let name = item["name"].getStr
    let fn = scopeGet(evaluator.scope, name)
    let args = fromJson(item["arguments"]).listVal.items
    for i in 0 ..< 10:
      let before = getMemCounters()
      let value = invoke(fn, args, evaluator.scope)
      let count = getMemCounters()[0] - before[0]
      doAssert toJson(value) == item["expected"]
      doAssert toJson(listValue(args)) == item["arguments"]
      doAssert evaluator.effects.len == 0
      if i >= 3: echo name, " ", count

measure()
