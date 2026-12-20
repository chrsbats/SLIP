import std/[algorithm, json, monotimes, os, sha1, strutils, times]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir

proc main() =
  if paramCount() != 1:
    raise newException(ValueError, "usage: benchmark OUTPUT.json")
  let start = getMonoTime()
  let parser = loadSlipParser(root)
  let evaluator = newEvaluator(parser)
  defer: evaluator.close()
  discard evaluator.run(readFile(root / "benchmarks" / "python_overhead.slip"))
  let setup = (getMonoTime() - start).inNanoseconds
  let fixture = parseFile(root / "nim" / "tests" / "fixtures" / "workloads.json")
  var cases = newJArray()
  for item in fixture["cases"]:
    let function = scopeGet(evaluator.scope, item["name"].getStr)
    let args = fromJson(item["arguments"]).listVal.items
    let expected = item["expected"]
    for _ in 0 ..< 3:
      doAssert toJson(invoke(function, args, evaluator.scope)) == expected
    var calls = 1
    var elapsed: int64
    while true:
      let started = getMonoTime()
      var value: SlipValue
      for _ in 0 ..< calls: value = invoke(function, args, evaluator.scope)
      elapsed = (getMonoTime() - started).inNanoseconds
      doAssert toJson(value) == expected
      if elapsed >= 100_000_000: break
      calls *= 2
    var samples: seq[float]
    for _ in 0 ..< 7:
      let started = getMonoTime()
      var value: SlipValue
      for _ in 0 ..< calls: value = invoke(function, args, evaluator.scope)
      elapsed = (getMonoTime() - started).inNanoseconds
      doAssert toJson(value) == expected
      doAssert toJson(listValue(args)) == item["arguments"]
      doAssert evaluator.effects.len == 0
      samples.add(elapsed.float / calls.float)
    let ordered = sorted(samples)
    cases.add(%*{"name": item["name"].getStr, "result": expected,
      "calls_per_batch": calls, "samples_ns_per_call": samples,
      "median_ns": ordered[3], "min_ns": ordered[0], "max_ns": ordered[^1],
      "inputs_unchanged": true, "effects_empty": true})
    echo item["name"].getStr, ": ", ordered[3] / 1_000_000, " ms"
  var sources = newJObject()
  for directory in [root / "nim" / "src", root / "grammar"]:
    for path in walkDirRec(directory):
      if path.endsWith(".nim") or path.endsWith(".yaml"):
        sources[relativePath(path, root)] = %($secureHash(readFile(path)))
  for path in [root / "slip" / "root.slip", root / "benchmarks" / "python_overhead.slip",
               root / "nim" / "tools" / "benchmark.nim"]:
    sources[relativePath(path, root)] = %($secureHash(readFile(path)))
  let report = %*{"nim_version": NimVersion, "cpu": hostCPU, "os": hostOS,
    "release": defined(release), "int_bits": sizeof(int) * 8,
    "float_bits": sizeof(float) * 8, "overflow_checks": compileOption("overflowChecks"),
    "bounds_checks": compileOption("boundChecks"), "preparation_ns": setup,
    "timing_scope": "seven warm samples of preloaded native SLIP calls; startup excluded",
    "workload_sha256": fixture["source_sha256"], "source_sha1": sources,
    "cases": cases}
  writeFile(paramStr(1), pretty(report) & "\n")

when isMainModule: main()
