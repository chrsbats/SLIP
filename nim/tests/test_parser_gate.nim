import std/[json, os, unittest]
import slip_nim/parser

let
  testsDir = currentSourcePath().parentDir
  repoRoot = testsDir.parentDir.parentDir
  fixtures = testsDir / "fixtures"

proc singleNode(node: JsonNode): JsonNode =
  if node.kind == JArray and node.len == 1:
    node[0]
  else:
    node

suite "native Koine parser gate":
  test "all generated parser cases match Python Koine":
    let cases = parseFile(fixtures / "parser_cases.json")["cases"]
    var main = loadSlipParser(repoRoot, sgMain)
    var path = loadSlipParser(repoRoot, sgPath, true)
    var sig = loadSlipParser(repoRoot, sgSig, true)

    for item in cases:
      let grammar = item["grammar"].getStr
      let parser =
        case grammar
        of "main": main
        of "path": path
        of "sig": sig
        else: raise newException(ValueError, "Unknown fixture grammar: " & grammar)
      let result = parser.parseResult(
        item["source"].getStr, item["start_rule"].getStr
      )
      check result["status"].getStr == "success"
      check result["ast"] == item["ast"]

  test "full root library AST matches Python Koine":
    let parser = loadSlipParser(repoRoot, sgMain)
    let expected = parseFile(fixtures / "root_ast.json")
    let actual = parser.parseAst(readFile(repoRoot / "slip" / "root.slip"))
    check actual == expected

  test "syntax errors remain ordinary parse results":
    let parser = loadSlipParser(repoRoot, sgMain)
    let result = parser.parseResult("a: (")
    check result["status"].getStr == "error"
    check result["message"].getStr.len > 0

  test "computed lower bounds remain slice expressions":
    let parser = loadSlipParser(repoRoot)
    for lower in ["start", "(probe 0)", "bounds[0]", "(bounds).start",
                  "(start: 0; start)", "0 + 1"]:
      let source = "xs[" & lower & ":(probe 2)]"
      let path = parser.parseAst(source)["children"][0]["children"][0]
      let query = path["children"][1]["children"][0]
      check query["tag"].getStr == "slice-query"
      check query["children"][0]["text"].getStr == lower
      check query["children"][1]["text"].getStr == "(probe 2)"

  test "Unicode and integer token text survive the boundary":
    let parser = loadSlipParser(repoRoot, sgMain)
    let text = parser.parseAst("'café'")
    check text["children"][0]["children"][0]["text"].getStr == "café"

    let large = parser.parseAst("18446744073709551615")
    check large["children"][0]["children"][0]["text"].getStr ==
      "18446744073709551615"

  test "placeholder path and signature grammars are available":
    let path = loadSlipParser(repoRoot, sgPath, true)
    check singleNode(path.parseAst("a.b[0]", "get_path"))["tag"].getStr == "get-path"
    let sig = loadSlipParser(repoRoot, sgSig, true)
    check singleNode(sig.parseAst("a, b, rest..."))["tag"].getStr == "sig"
