## Separate process setup, session creation and warm calls. Use -d:nimTypeNames
## for allocation counts only; timings come from the ordinary release build.
import std/[algorithm, json, monotimes, os, strutils, times]
import slip_nim
import slip_nim/cache

const root = currentSourcePath().parentDir.parentDir.parentDir
let source = readFile(root / "benchmarks/python_overhead.slip")
let parser = loadSlipParser(root)

template time(label: string; body: untyped) =
  var samples: seq[int64]
  for i in 0..7:
    let start = getMonoTime()
    body
    if i > 0: samples.add((getMonoTime() - start).inNanoseconds)
  echo %*{"name": label, "ns": samples, "median": sorted(samples)[3]}

when not defined(nimTypeNames):
  time "fingerprint":
    doAssert pipelineFingerprint(parser).len > 0
  let store = newCodeCache()
  let library = readFile(root / "slip/root.slip")
  time "load-unbound":
    doAssert store.loadSource("<stdlib>", library, parser).prepared == nil
  let unbound = store.loadSource("<stdlib>", library, parser)
  time "copy-unbound":
    doAssert copyCode(unbound, false).prepared == nil
  var session: Evaluator
  time "new-evaluator":
    session = newEvaluator(parser, backgroundIO = false)
    session.close()
  var first: seq[int64]
  for i in 0..7:
    let vm = newEvaluator(parser, backgroundIO = false)
    let start = getMonoTime()
    let value = vm.run("1 + 2")
    if i > 0: first.add((getMonoTime()-start).inNanoseconds)
    doAssert value.intVal == 3
    vm.close()
  echo %*{"name": "first-script", "ns": first, "median": sorted(first)[3]}

let vm = newEvaluator(parser, backgroundIO = false)
discard vm.run(source)
doAssert source.count("total: increment total") == 1
let inlineSource = source[source.find("function-calls:") ..< source.find("traverse-objects:")]
  .replace("function-calls:", "inline-loop:").replace("total: increment total", "total: total + 1")
discard vm.run(inlineSource)
for name in ["function-calls", "inline-loop"]:
  let fn = scopeGet(vm.scope, name)
  for n in [0, 1, 1000]:
    let args = [intValue(n)]
    for i in 1..3: doAssert invoke(fn, args, vm.scope).intVal == n
    when defined(nimTypeNames):
      for sample in 1..7:
        when declared(charges): charges = Charges()
        let start = getMemCounters()[0]
        let answer = invoke(fn, args, vm.scope)
        let total = getMemCounters()[0] - start
        doAssert answer.intVal == n and vm.effects.len == 0 and args[0].intVal == n
        var row = %*{"name": name, "iterations": n, "total": total}
        when declared(charges): row["charges"] = %charges
        echo row
    else:
      if n != 1000: continue
      time name:
        for i in 1..64: doAssert invoke(fn, args, vm.scope).intVal == n
      doAssert vm.effects.len == 0 and args[0].intVal == n
vm.close()
