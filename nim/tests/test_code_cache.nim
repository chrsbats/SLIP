import std/[json, os, strutils, tables, tempfiles, times, unittest]
import slip_nim
import slip_nim/cache

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)
let noParser = SlipParser(repoRoot: root)

type ReadRequest = object
  path: string
  parses: int
  code: CodeRef

proc readCold(request: ptr ReadRequest) {.thread.} =
  let cache = newCodeCache()
  request.code = cache.loadCode(request.path,loadSlipParser(root))
  request.parses = cache.parses

proc files(directory, suffix: string): seq[string] =
  for kind, path in walkDir(directory):
    if kind == pcFile and path.endsWith(suffix): result.add(path)

suite "native portable unbound Code cache":
  setup:
    let directory = createTempDir("slip-code-cache-", "")
    let previous = getEnv("SLIP_CACHE_DIR", "\0")
    putEnv("SLIP_CACHE_DIR", directory / "cache")
    let cache = newCodeCache()
    let filename = directory / "program.slip"
    let artifacts = directory / "cache/transformed-nim/artifacts"
  teardown:
    if previous == "\0": delEnv("SLIP_CACHE_DIR")
    else: putEnv("SLIP_CACHE_DIR", previous)
    removeDir(directory)

  test "test_concurrent_file_reads_share_cold_compilation":
    writeFile(filename,"value: 7\n")
    var requests: array[4,ReadRequest]
    var readers: array[4,Thread[ptr ReadRequest]]
    for i in 0..3:
      requests[i].path = filename
      createThread(readers[i],readCold,addr requests[i])
    joinThreads(readers)
    var parses = 0
    for i,request in requests:
      parses += request.parses
      check codeEqual(request.code,requests[0].code,true)
      for j in 0..<i: check request.code != requests[j].code
    check parses == 1

  test "test_import_respects_host_resolution_at_each_boundary":
    let handle = directory / "handle"
    let key = directory / "key"
    writeFile(filename,"value: 3")
    writeFile(key,"value: 2")
    writeFile(handle,"value: 1")
    let vm = newEvaluator(parser,backgroundIO=false)
    defer: vm.close()
    var resolutions = 0
    dictSet(vm.scope.meta,stringValue("source_dir"),getterValue(proc(scope: ScopeRef): SlipValue =
      inc resolutions
      if resolutions in [2,3]:
        removeFile(handle)
        createSymlink(if resolutions == 2: key else: filename,handle)
      stringValue(directory)))
    let module = vm.resources.importModule(stringValue("file://handle"),vm.scope)
    check resolutions == 3 and scopeGet(module.scopeVal,"value").intVal == 3
    check vm.resources.modules.len == 1 and vm.resources.modules.hasKey(key)

  test "test_invalid_fetched_module_can_be_retried_with_code":
    writeFile(filename,"value: 8")
    writeFile(directory / "module.txt","value: 1")
    writeFile(directory / "module.json","""{"value":1}""")
    for suffix in ["txt","json"]:
      let vm = newEvaluator(parser,backgroundIO=false)
      defer: vm.close()
      vm.resources.sourceDir = directory
      let locator = "file://module." & suffix
      let handle = vm.resources.resource(stringValue(locator),vm.scope)
      try:
        discard vm.resources.importModule(handle,vm.scope)
        fail()
      except SlipTypeError as e: check "A module must contain SLIP Code" in e.msg
      check vm.resources.modules.len == 0
      dictSet(vm.scope.meta,stringValue("imports"),getterValue(proc(scope: ScopeRef): SlipValue =
        bindLocal(handle.scopeVal,"locator",stringValue("file://" & filename))
        listValue()))
      let first = vm.resources.importModule(handle,vm.scope)
      let second = vm.resources.importModule(stringValue(locator),vm.scope)
      check scopeGet(first.scopeVal,"value").intVal == 8
      check first.scopeVal.parent == second.scopeVal.parent

  test "test_handle_file_keeps_name_but_follows_host_directory_change":
    let nested = directory / "nested"
    createDir(nested)
    let redirect = nested / "live.slip"
    writeFile(filename, "1")
    writeFile(redirect, "capture")
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    check vm.handleFile(filename).value.intVal == 1
    bindLocal(vm.root, "capture", nativeFunction("capture", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        listValue(@[metaGet(scope.meta,"source_path"),metaGet(scope.meta,"source_dir")])))
    dictSet(vm.root.meta, stringValue("imports"), getterValue(proc(scope: ScopeRef): SlipValue =
      removeFile(filename)
      createSymlink(redirect, filename)
      listValue()))
    let result = vm.handleFile(filename)
    check result.status == "ok" and toJson(result.value) == %[filename,nested]

  test "test_library_can_redirect_file_before_code_is_loaded":
    let redirect = directory / "redirect.slip"
    writeFile(filename, "1")
    writeFile(redirect, "missing-word")
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    let init = nativeFunction("initialize", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        removeFile(filename)
        createSymlink(redirect, filename))
    vm.library = newCode(@[@[init]])
    let result = vm.handleFile(filename)
    check result.status == "err" and redirect in result.errorMessage

  test "test_command_and_public_module_only_inherit_root_imports":
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    check vm.handleScript("1").status == "ok"
    vm.resources.sourceDir = directory
    var seen, reads: seq[string]
    var imports: SlipValue
    let capture = nativeFunction("capture", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        seen.add(metaGet(scope.meta,"source_dir").strVal)
        imports = metaGet(scope.meta, "imports"))
    bindLocal(vm.root, "capture", capture)
    dictSet(vm.root.meta, stringValue("source_dir"), stringValue("unused"))
    dictSet(vm.root.meta, stringValue("imports"), getterValue(proc(scope: ScopeRef): SlipValue =
      reads.add("imports")
      fromJson(%["outer"])))
    check vm.handleScript("capture", directory / "commands/example.slip").status == "ok"
    check seen == @[directory / "commands"] and toJson(imports) == %["outer"] and reads == @["imports"]
    let module = newCode(@[@[capture]])
    discard vm.importPublicModule(codeValue(module))
    check seen[^1] == directory and reads == @["imports","imports"]
    check toJson(imports) == %["outer","code:" & $cast[int](module)]

  test "test_overridden_root_context_is_observable_even_when_replaced":
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    check vm.handleScript("1").status == "ok"
    var reads = 0
    var imports: SlipValue
    let capture = nativeFunction("capture", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        imports = metaGet(scope.meta, "imports"))
    bindLocal(vm.root, "capture", capture)
    dictSet(vm.root.meta, stringValue("source_dir"), getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      dictSet(scope.meta,stringValue("imports"),fromJson(%["changed"]))
      stringValue("root")))
    check vm.handleScript("capture").status == "ok"
    check toJson(imports) == %["changed"] and reads == 1
    let module = newCode(@[@[capture]])
    discard vm.importPublicModule(codeValue(module))
    check toJson(imports) == %["changed","code:" & $cast[int](module)] and reads == 3

  test "test_file_import_observes_a_handle_changed_during_lookup":
    writeFile(directory / "first.slip","value: 1")
    writeFile(directory / "second.slip","value: 2")
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    vm.resources.sourceDir = directory
    let handle = vm.resources.resource(stringValue("file://first.slip"), vm.scope)
    dictSet(vm.scope.meta, stringValue("imports"), getterValue(proc(scope: ScopeRef): SlipValue =
      bindLocal(handle.scopeVal, "locator", stringValue("file://second.slip"))
      listValue()))
    let module = vm.resources.importModule(handle, vm.scope)
    check scopeGet(module.scopeVal, "value").intVal == 2
    check vm.resources.modules.len == 1 and vm.resources.modules.hasKey(directory / "first.slip")

  test "test_direct_module_uses_code_without_fetching_or_parsing":
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    vm.resources.parser = noParser
    let code = codeValue(parseCode(parser, "value: 7"))
    let module = vm.resources.importModule(code, vm.scope)
    check scopeGet(module.scopeVal,"value").intVal == 7 and vm.resources.codeCache.parses == 0

  test "test_completed_imports_share_exports_and_cycles_fail":
    writeFile(directory / "shared.slip","count-load\nvalue: 7")
    writeFile(directory / "a.slip","import `file://b.slip`")
    writeFile(directory / "b.slip","import `file://a.slip`")
    let vm = newEvaluator(parser)
    defer: vm.close()
    vm.resources.sourceDir = directory
    var loads = 0
    bindLocal(vm.root,"count-load",nativeFunction("count-load",0,0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = inc loads))
    let first = vm.handleScript("import `file://shared.slip`")
    let second = vm.handleScript("import `file://shared.slip`")
    require first.status == "ok" and second.status == "ok"
    check first.value.scopeVal != second.value.scopeVal and loads == 1
    check first.value.scopeVal.parent == second.value.scopeVal.parent
    check first.value.scopeVal.parent == vm.resources.modules[directory / "shared.slip"].exports
    let failed = vm.handleScript("import `file://a.slip`")
    check failed.status == "err" and "circular import" in failed.errorMessage

  test "test_failed_import_does_not_leave_a_failed_cache_entry":
    writeFile(filename, "explode")
    let vm = newEvaluator(parser)
    defer: vm.close()
    vm.resources.sourceDir = directory
    var failures = 0
    bindLocal(vm.root,"explode",nativeFunction("explode",0,0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc failures
        raise newException(ValueError,"load failed")))
    let failed = vm.handleScript("import `file://program.slip`")
    check failed.status == "err" and "load failed" in failed.errorMessage
    check failures == 1 and vm.resources.modules.len == 0
    writeFile(filename, "value: 7")
    check vm.handleScript("module: import `file://./program.slip`; module.value").value.intVal == 7

  test "test_deferred_async_module_body_is_not_executed_or_cached":
    writeFile(filename, "task [emit 'audit' 'must not run']; value: 7")
    let vm = newEvaluator(parser)
    vm.resources.sourceDir = directory
    let failed = vm.handleScript("import `file://program.slip`")
    check failed.status == "err" and "unsupported" in failed.errorMessage
    check toJson(listValue(failed.sideEffects)) == %*[{"topics":["stderr"],"message":failed.errorMessage}]
    check vm.resources.modules.len == 0
    writeFile(filename, "value: 7")
    check vm.handleScript("module: import `file://program.slip`; module.value").value.intVal == 7
    vm.close()
    expect ValueError: discard vm.resources.importModule(stringValue("file://program.slip"), vm.scope)

  test "test_uri_paths_keep_write_suffix_queries_and_metadata_structural":
    template row(source: string): untyped = parseCode(parser, source).rows[0].items
    let write = row("file://out.json: 7")[0].pathVal
    check write.mode == pmSet and write.keys.len == 1 and write.keys[0].name == "file://out.json"
    let query = row("file://players.json[0].name")
    check query.len == 1 and query[0].pathVal.keys[^1].name == "name"
    let configured = row("file://out.txt#(content-type: 'application/json'): 7")[0].pathVal
    check configured.mode == pmSet and configured.options != nil
    check row("file://data.slip [1]").len == 2

  test "test_resource_metadata_values_and_read_prefix_execute_once":
    writeFile(directory / "players.json", """[{"name":"A","hp":10}]""")
    let vm = newEvaluator(parser)
    defer: vm.close()
    vm.resources.sourceDir = directory
    var calls: seq[string]
    let original = scopeGet(vm.root,"get")
    bindLocal(vm.root,"get",nativeFunction("get",1,2,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add("read")
        invoke(original,args,scope)))
    bindLocal(vm.root,"content-type",nativeFunction("content-type",0,0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add("options")
        stringValue("application/json")))
    bindLocal(vm.root,"payload",nativeFunction("payload",0,0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        calls.add("value")
        fromJson(%*{"answer":42})))
    check vm.handleScript("query: fn {} [file://players.json[.hp < 50].name]").status == "ok"
    check calls.len == 0
    let answer = vm.handleScript("file://out.txt#(content-type: (content-type)): (payload); query")
    check answer.status == "ok" and toJson(answer.value) == %["A"]
    check calls == @["options","value","read"]

  test "lazy file operands read only when consumed":
    writeFile(directory / "value.json","7")
    let vm = newEvaluator(parser)
    defer: vm.close()
    vm.resources.sourceDir = directory
    var reads = 0
    let original = scopeGet(vm.root,"get")
    bindLocal(vm.root,"get",nativeFunction("get",1,2,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        inc reads
        invoke(original,args,scope)))
    for (prefix,expected,count) in [("0 |core-add ",%7,1),("saved: ",%7,1),
                                    ("false and ",%false,0),("true or ",%true,0)]:
      reads = 0
      let answer = vm.handleScript("sample: cell {} [emit 'cell' 7; 7]; " & prefix & "file://value.json")
      check answer.status == "ok" and toJson(answer.value) == expected
      check reads == count and answer.sideEffects.len == 0

  test "test_repeated_reads_parse_once_and_recursively_isolate_syntax":
    writeFile(filename, """
      f: fn {x: `number` |where x > 0} [x + 1]
      data: #{items: #[1, 2]}
      query: [data.items[.hp > 1][1:5]]
      configured: [file://data.json#(encoding: 'utf-8')]
      text: "hello {{f 1}}"
    """)
    let first = cache.loadCode(filename, parser)
    let second = cache.loadCode(filename, noParser)
    check first != second and codeEqual(first, second, true)
    check first.sourcePath == filename and second.sourcePath == filename
    let original = formatSource(codeValue(second))
    first.nodes[0].items[2].sigVal.params[0].annotation.pathVal.keys[0].name = "string"
    first.nodes[0].items[3].codeVal.nodes[0].items[1].pathVal.keys[0].name = "-"
    first.nodes[1].items[1].codeVal.nodes.setLen(0)
    first.nodes[2].items[1].codeVal.nodes[0].items[0].pathVal.keys[^1].last.nodes[0].items[0] = intValue(9)
    first.nodes[3].items[1].codeVal.nodes[0].items[0].pathVal.options.nodes.setLen(0)
    first.nodes[4].items[1].listVal.items[1].codeVal.nodes.setLen(0)
    check formatSource(codeValue(second)) == original
    let third = cache.loadCode(filename, noParser)
    check formatSource(codeValue(third)) == original and third.prepared == nil
    check cache.parses == 1

  test "test_cached_code_binds_in_each_receiving_runner":
    writeFile(filename, "read: fn {x} [(host-number) + x]")
    for number in [10,20]:
      let vm = newEvaluator(parser, backgroundIO = false)
      vm.resources.sourceDir = directory
      bindLocal(vm.root, "host-number", nativeFunction("host-number", 0, 0,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(number)))
      check vm.handleScript("m: import `file://program.slip`; m.read 3").value.intVal == number + 3
      check vm.resources.codeCache.parses == ord(number == 10)
      vm.close()
    check cache.loadCode(filename, noParser).prepared == nil

  test "test_handle_file_preloads_runner_scope_and_preserves_file_errors":
    writeFile(filename, "read: fn {} [host-number]")
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    bindLocal(vm.root, "host-number", nativeFunction("host-number", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(17)))
    check vm.handleFile(filename).status == "ok" and vm.handleScript("read").value.intVal == 17
    let missing = vm.handleFile(directory / "missing.slip")
    check missing.status == "err" and "cannot open" in missing.errorMessage and "missing.slip" in missing.errorMessage
    writeFile(filename, "[unterminated")
    check vm.handleFile(filename).status == "err"

  test "test_source_errors_propagate_and_encoding_override_returns_text":
    let vm = newEvaluator(parser, backgroundIO = false)
    defer: vm.close()
    let locator = stringValue("file://" & filename)
    expect IOError: discard vm.resources.get(locator, vm.scope)
    writeFile(filename, "[unterminated")
    expect ParseError: discard vm.resources.get(locator, vm.scope)
    let options = dictValue()
    dictSet(options.dictVal, stringValue("encoding"), stringValue("utf-8"))
    check vm.resources.get(locator, vm.scope, options).strVal == "[unterminated"

  test "test_content_changes_invalidate_despite_unchanged_file_stats":
    writeFile(filename, "value: 7\nvalue\n")
    setLastModificationTime(filename, fromUnix(1700000000))
    let size = getFileSize(filename)
    let modified = getLastModificationTime(filename)
    let first = cache.loadCode(filename, parser)
    writeFile(filename, "value: 9\nvalue\n")
    setLastModificationTime(filename, modified)
    let second = cache.loadCode(filename, parser)
    check execute(first, newScopeRef()).intVal == 7
    check execute(second, newScopeRef()).intVal == 9
    check getLastModificationTime(filename) == modified and getFileSize(filename) == size

  test "test_cache_uses_xdg_default":
    let old = getEnv("XDG_CACHE_HOME", "\0")
    defer:
      if old == "\0": delEnv("XDG_CACHE_HOME")
      else: putEnv("XDG_CACHE_HOME", old)
    delEnv("SLIP_CACHE_DIR")
    putEnv("XDG_CACHE_HOME", directory / "xdg")
    writeFile(filename, "value: 7")
    discard cache.loadCode(filename, parser)
    check files(directory / "xdg/slip/transformed-nim/artifacts", ".json").len == 1

  test "shared parser keeps editable library and bindings private to each session":
    let first = newEvaluator(parser, backgroundIO = false)
    defer: first.close()
    discard first.run("add: fn {a, b} [99]")
    check first.run("add 1 2").intVal == 99
    first.library.nodes.setLen(0)
    let second = newEvaluator(parser, backgroundIO = false)
    defer: second.close()
    check second.library.nodes.len > 0 and second.library.prepared == nil
    first.close()
    check second.run("add 1 2").intVal == 3

  test "test_pipeline_change_invalidates_and_obsolete_directories_are_removed":
    let old = directory / "cache/transformed-v2"
    createDir(old)
    writeFile(old / "old.json", "obsolete")
    writeFile(filename, "value: 7")
    discard cache.loadCode(filename, parser)
    check not dirExists(old)
    copyDir(root / "grammar", directory / "grammar")
    let grammar = grammarPath(directory, sgMain)
    let loaded = loadSlipParser(directory)
    writeFile(grammar, readFile(grammar) & "\n# changed\n")
    check pipelineFingerprint(loaded) == pipelineFingerprint(parser)
    discard cache.loadCode(filename, loaded)
    check cache.parses == 1
    let changed = loadSlipParser(directory)
    check pipelineFingerprint(parser) != pipelineFingerprint(changed)
    let fresh = newCodeCache()
    discard fresh.loadCode(filename, changed)
    check cache.parses == 1 and fresh.parses == 1
    let other = directory / "other.slip"
    writeFile(other, "value: 8")
    discard cache.loadCode(other, loaded)
    discard cache.loadCode(other, changed)
    check cache.parses == 3

  test "memory and disk hits recursively isolate unbound syntax without a parser":
    writeFile(filename, "f: fn {x: `number` |where x > 0} [u16#[x, x + 1]]; \"value {{f 1}}\"")
    let first = cache.loadCode(filename, parser)
    let printed = formatSource(codeValue(first))
    let second = cache.loadCode(filename, noParser)
    check first != second and first.prepared == nil and second.prepared == nil
    first.nodes[0].items[2].sigVal.params[0].annotation.pathVal.keys[0].name = "string"
    first.nodes[0].items[3].codeVal.nodes.setLen(0)
    check formatSource(codeValue(second)) == printed
    let third = newCodeCache().loadCode(filename, noParser)
    check formatSource(codeValue(third)) == printed
    check third.sourcePath == filename and third.sourceText == readFile(filename)
    check files(artifacts, ".json").len == 1

  test "content identity shares paths and releases artifacts after the last index moves":
    writeFile(filename, "value: 7")
    let other = directory / "other.slip"
    writeFile(other, readFile(filename))
    discard cache.loadCode(filename, parser)
    discard newCodeCache().loadCode(other, noParser)
    let old = files(artifacts, ".json")[0]
    check files(artifacts, ".json").len == 1
    writeFile(filename, "value: 9")
    discard cache.loadCode(filename, parser)
    check fileExists(old) and files(artifacts, ".json").len == 2
    writeFile(other, "value: 9")
    discard newCodeCache().loadCode(other, noParser)
    check not fileExists(old) and files(artifacts, ".json").len == 1

  test "corrupt and prepared artifacts reparse without restoring executable pointers":
    writeFile(filename, "value: 7")
    discard cache.loadCode(filename, parser)
    let artifact = files(artifacts, ".json")[0]
    for payload in ["not JSON", "null", "{\"kind\":\"vkFunction\",\"funcVal\":[1,{\"native\":123}]}"]:
      writeFile(artifact, payload)
      let reader = newCodeCache()
      let fresh = reader.loadCode(filename, parser)
      check reader.parses == 1
      check fresh.prepared == nil
      check readFile(artifact) != payload
      discard newCodeCache().loadCode(filename, noParser)

  test "disabled and unavailable disks retain isolated memory hits":
    writeFile(filename, "value: 7")
    let occupied = directory / "occupied"
    writeFile(occupied, "unchanged")
    for location in ["", occupied]:
      putEnv("SLIP_CACHE_DIR", location)
      let memory = newCodeCache()
      let first = memory.loadCode(filename, parser)
      let second = memory.loadCode(filename, noParser)
      check memory.parses == 1 and first != second and codeEqual(first, second, true)
      first.nodes.setLen(0)
      check second.nodes.len == 1
      check readFile(occupied) == "unchanged"
      check not dirExists(directory / "cache")

  test "publication failure remains retryable and old content is republished":
    writeFile(filename, "value: 7")
    discard cache.loadCode(filename, parser)
    let artifact = files(artifacts, ".json")[0]
    removeFile(artifact)
    createDir(artifact)
    discard cache.loadCode(filename, noParser)
    removeDir(artifact)
    discard cache.loadCode(filename, noParser)
    check fileExists(artifact)
    writeFile(filename, "value: 9")
    discard cache.loadCode(filename, parser)
    writeFile(filename, "value: 7")
    discard cache.loadCode(filename, noParser)
    discard newCodeCache().loadCode(filename, noParser)

  test "cached source binds in each receiving runner and syntax errors propagate":
    writeFile(filename, "read: fn {x} [(host-number) + x]")
    let code = cache.loadCode(filename, parser)
    for number in [10, 20]:
      let evaluator = newEvaluator(parser)
      bindLocal(evaluator.root, "host-number", nativeFunction("host-number", 0, 0,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(number)))
      discard evaluator.resources.importModule(codeValue(code), evaluator.scope)
      let module = evaluator.resources.importModule(codeValue(code), evaluator.scope)
      check invoke(scopeGet(module.scopeVal, "read"), [intValue(3)], evaluator.scope).intVal == number + 3
      evaluator.close()
    check code.prepared == nil
    writeFile(filename, "[unterminated")
    expect ValueError: discard cache.loadCode(filename, parser)
    expect IOError: discard cache.loadCode(directory / "missing.slip", parser)
