import std/[json, os, unittest]
import slip_nim

let
  testsDir = currentSourcePath().parentDir
  repoRoot = testsDir.parentDir.parentDir
  parser = loadSlipParser(repoRoot)

proc run(source: string): JsonNode =
  toJson(runCode(newEvaluator(parser, backgroundIO = false), convertProgram(parser.parseAst(source), parser)))

suite "native functions and dispatch":
  test "user functions bind arguments in a call scope":
    check run("f: fn {x} [x + 1]\nf 4") == %5

  test "closures retain their definition scope":
    check run("""
      make: fn {x} [fn {y} [x + y]]
      add2: make 2
      add2 3
    """) == %5

  test "typed methods participate in dispatch":
    check run("""
      f: fn {x} ['untyped']
      f: fn {x: `int`} ['int']
      f: fn {x: `string`} ['string']
      #[f 1, f 'a']
    """) == %*["int", "string"]

  test "rest arguments bind as a list":
    check run("""
      args: fn {first, rest...} [rest]
      args 1 2 3
    """) == %[2, 3]

  test "guards participate in method selection":
    check run("""
      choose: fn {x |where x > 0} ['positive']
      choose: fn {x} ['other']
      #[choose 1, choose -1]
    """) == %*["positive", "other"]

  test "no matching method fails loudly":
    expect ValueError:
      discard run("""
        f: fn {x: `int`} [x]
        f 'text'
      """)
