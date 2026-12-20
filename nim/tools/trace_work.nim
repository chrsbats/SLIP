## Compile with -d:slipTraceWork. Keep instrumentation out of timed builds.
import std/[json, os, strutils]
import slip_nim

let root = currentSourcePath().parentDir.parentDir.parentDir
let vm = newEvaluator(loadSlipParser(root), backgroundIO = false)
discard vm.run(readFile(root / "benchmarks/python_overhead.slip"))

proc warm(fn: SlipValue; args: seq[SlipValue]; expected: JsonNode) =
  work = Work()
  let answer = invoke(fn, args, vm.scope)
  doAssert toJson(answer) == expected
  doAssert work.scans == 0 and work.preparedRows == 0 and work.copiedRows == 0
  doAssert vm.effects.len == 0

for item in parseFile(root / "nim/tests/fixtures/workloads.json")["cases"]:
  let name = item["name"].getStr
  let args = fromJson(item["arguments"]).listVal.items
  warm(scopeGet(vm.scope, name), args, item["expected"])
  doAssert toJson(listValue(args)) == item["arguments"]
  echo %*{"name": name, "warm": work}

discard vm.run("keep: fn {block} [return block]")
for depth in [1, 4, 12]:
  for size in [1, 20, 200]:
    let body = repeat("[", depth) & repeat("7;", size) & repeat("]", depth)
    let source = "fn {n} [i: 0; while [i < n] [keep " & body & "; i: + 1]; i]"
    let code = parseCode(vm.parser, source)
    work = Work()
    let fn = vm.runCode(code)
    let cold = work
    for n in [1, 10, 100]:
      warm(fn, @[intValue(n)], %n)
      echo %*{"depth": depth, "size": size, "iterations": n, "cold": cold, "warm": work}
vm.close()
