import std/[json, os, unittest]
import slip_nim

let
  testsDir = currentSourcePath().parentDir
  repoRoot = testsDir.parentDir.parentDir
  parser = loadSlipParser(repoRoot)
  rootEvaluator = newEvaluator(parser, backgroundIO = false)

proc runRoot(source: string): JsonNode =
  toJson(rootEvaluator.run(source))

suite "shared root library":
  test "root.slip loads into the native evaluator":
    rootEvaluator.initialize()
    check scopeHas(rootEvaluator.root, "is-number")
    check scopeHas(rootEvaluator.root, "map")
    check scopeHas(rootEvaluator.root, "Schema")

  test "root predicates use native values":
    check runRoot("is-number 1") == %true
    check runRoot("is-number 'x'") == %false
    check runRoot("is-string 'x'") == %true

  test "root collection helpers run through native functions":
    check runRoot("map (fn {x} [x + 1]) #[1, 2, 3]") == %[2, 3, 4]
    check runRoot("filter (fn {x} [x > 1]) #[1, 2, 3]") == %[2, 3]

  test "root scope construction is available":
    check runRoot("s: scope #{a: 1}\ns.a") == %1

  test "root control helpers use sig reflection and caller scopes":
    check runRoot("sum: 0\nfor {i} 0 3 [sum: sum + i]\nsum") == %3
    check runRoot("x: 0\nwhen [true] [x: 2]\nx") == %2
    check runRoot("cond #[#[[false], 1], #[[true], 2]]") == %2
