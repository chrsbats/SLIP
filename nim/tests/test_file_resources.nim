import std/[json, os, tables, tempfiles, unittest]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)

suite "native file resources and modules":
  setup:
    let directory = createTempDir("slip-files-", "", "/tmp/opencode")
    let evaluator = newEvaluator(parser)
    evaluator.resources.sourceDir = directory
  teardown:
    evaluator.close()
    removeDir(directory)

  test "URI tokens retain suffix queries and metadata while quoted keys stay data":
    for source in ["file://out.json: 7", "file://players.json[0].name",
                   "file://out.txt#(content-type: 'application/json'): 7",
                   "https://api/items<- 7"]:
      let code = convertProgram(parser.parseAst(source), parser)
      check code.nodes[0].items[0].pathVal.locator
      let restored = convertProgram(parser.parseAst(formatSource(codeValue(code))), parser).nodes[0].items[0]
      check valueEqual(codeValue(code), restored)
    check evaluator.run("data: #{'file://not-a-write.json': 7}; data['file://not-a-write.json']").intVal == 7
    check not fileExists(directory / "not-a-write.json")

  test "structured file round trips create parent directories":
    for suffix in ["json", "yaml", "yml", "toml"]:
      check toJson(evaluator.run("""
        data: #{name: 'on', enabled: false, numbers: #[1, 2]}
        file://nested/data.""" & suffix & """: data
        file://nested/data.""" & suffix)) == %*{"name": "on", "enabled": false, "numbers": [1, 2]}

  test "file query continuations handles options and deletion compose normally":
    writeFile(directory / "players.json", """[{"name":"A","hp":10},{"name":"B","hp":90}]""")
    let value = evaluator.run("""
      file://out.txt#(content-type: 'application/json'): #{answer: 42}
      handle: resource `file://copy.json`
      put handle #{answer: 7}
      #[file://players.json[0].name, file://players.json[.hp < 50].name,
        get handle, file://out.txt]
    """)
    check toJson(listValue(value.listVal.items[0 .. 2])) == %*["A", ["A"], {"answer": 7}]
    check parseJson(value.listVal.items[3].strVal) == %*{"answer": 42}
    discard evaluator.run("del handle; ~file://out.txt")
    check not fileExists(directory / "copy.json") and not fileExists(directory / "out.txt")

  test "text bytes directory reads missing files and explicit encodings":
    discard evaluator.run("file://message.txt: 'hello'; file://data.bin: u8#[0, 255]")
    let files = evaluator.run("file://")
    check dictGet(files.dictVal, stringValue("message.txt")).strVal == "hello"
    check dictGet(files.dictVal, stringValue("data.bin")).kind == vkBytes
    check readFile(directory / "data.bin") == "\0\xff"
    discard evaluator.run("file://latin.txt#(encoding: 'ISO-8859-1'): 'café'")
    check readFile(directory / "latin.txt") == "caf\xe9"
    check evaluator.run("file://latin.txt#(encoding: 'ISO-8859-1')").strVal == "café"
    expect IOError: discard evaluator.run("file://missing.txt")
    expect ValueError: discard evaluator.run("~file://")

  test "reading symbolic Code has no execution and imported shadows are independent":
    writeFile(directory / "module.slip", "value: 7")
    let loaded = evaluator.run("file://module.slip")
    check loaded.kind == vkCode and loaded.codeVal.prepared == nil
    check loaded.codeVal.sourcePath == directory / "module.slip"
    check not scopeHas(evaluator.scope, "value")
    check toJson(evaluator.run("""
      code: file://module.slip
      a: import code
      b: import code
      a.value: 100
      #[a.value, b.value, a = b]
    """)) == %*[100, 7, false]

  test "module functions retain source directories through run and run-with":
    createDir(directory / "modules")
    writeFile(directory / "modules/data.json", """{"answer":42}""")
    writeFile(directory / "modules/math.slip", "add: fn {a, b} [a + b]")
    writeFile(directory / "modules/world.slip", """
      math: import `file://math.slip`
      read: fn {} [file://data.json]
      sandbox: fn {} [run [file://data.json]]
      configured: fn {} [target: scope #{}; run-with [answer: file://data.json] target; target.answer]
      add: core-function `math.add`
    """)
    check toJson(evaluator.run("""
      world: import `file://modules/world.slip`
      #[world.add 2 3, world.read, world.sandbox, world.configured]
    """)) == %*[5, {"answer": 42}, {"answer": 42}, {"answer": 42}]

  test "diamond imports execute once and unrelated modules stay isolated":
    var loads = 0
    bindLocal(evaluator.root, "count-load", nativeFunction("count-load", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc loads
        noneValue()))
    writeFile(directory / "leaf.slip", "count-load; value: 7")
    for name in ["left", "right"]:
      writeFile(directory / (name & ".slip"), "leaf: import `file://leaf.slip`; value: leaf.value")
    check toJson(evaluator.run("""
      left: import `file://left.slip`
      right: import `file://right.slip`
      #[left.value, right.value]
    """)) == %[7, 7]
    check loads == 1
    writeFile(directory / "private.slip", "private-value: 42")
    writeFile(directory / "probe.slip", "value: private-value")
    discard evaluator.run("import `file://private.slip`")
    expect KeyError: discard evaluator.run("import `file://probe.slip`")

  test "cycles and failed imports remain retryable and closed resources reject calls":
    writeFile(directory / "a.slip", "import `file://b.slip`")
    writeFile(directory / "b.slip", "import `file://a.slip`")
    expect ValueError: discard evaluator.run("import `file://a.slip`")
    check evaluator.resources.modules.len == 0
    writeFile(directory / "a.slip", "value: 7")
    check evaluator.run("module: import `file://./a.slip`; module.value").intVal == 7
    evaluator.close()
    expect ValueError: discard evaluator.run("get `file://a.slip`")

  test "binding performs no I/O and options precede one payload read":
    discard evaluator.run("read: fn {} [file://later.json]; r: ref `file://later.json`")
    writeFile(directory / "later.json", """{"answer":42}""")
    check toJson(evaluator.run("#[read, r]")) == %*[{"answer": 42}, {"answer": 42}]
    var calls: seq[string]
    bindLocal(evaluator.root, "mime", nativeFunction("mime", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add("options")
        stringValue("application/json")))
    bindLocal(evaluator.root, "payload", nativeFunction("payload", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add("payload")
        intValue(7)))
    check evaluator.run("file://out.txt#(content-type: (mime)): (payload)").intVal == 7
    check calls == @["options", "payload"]
    check parseJson(readFile(directory / "out.txt")) == %7
