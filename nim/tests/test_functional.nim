import std/[json, os, unittest]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)
let fixture = parseFile(root / "nim/tests/fixtures/functional_cases.json")

suite "native documented functional compatibility":
  for item in fixture["cases"]:
    test item["origin"].getStr:
      let value = newEvaluator(parser, backgroundIO = false).run(item["source"].getStr)
      if item["binary"].getBool: check $value.kind == "vkBytes"
      check toJson(value) == item["expected"]
