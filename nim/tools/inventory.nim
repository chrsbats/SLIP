import std/[algorithm, json, os, tables]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir
let evaluator = newEvaluator(loadSlipParser(root))
let fixture = parseFile(root / "nim/tests/fixtures/functional_cases.json")
var native: seq[string]
for name in evaluator.root.bindings.keys: native.add(name)
native.sort()
var missing: seq[string]
for name in fixture["python_exports"]:
  if name.getStr notin native: missing.add(name.getStr)
let report = %*{"native_exports": native, "missing_exports": missing,
  "export_presence_only": true, "functional_cases": fixture["cases"].len}
writeFile(paramStr(1), pretty(report) & "\n")
echo native.len, " native exports; ", missing.len, " missing Python exports"
echo missing
evaluator.close()
