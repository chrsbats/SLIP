import std/[json, os, strutils, tempfiles, unittest]
import slip_nim

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)

suite "native host result and diagnostic boundaries":
  test "preloaded definitions preserve live state and isolate per-call effects":
    let evaluator = newEvaluator(parser)
    defer: evaluator.close()
    check evaluator.handleScript("report: fn {value} [print value; value]").status == "ok"
    for number in [7, 8]:
      let execution = evaluator.handleScript("report " & $number)
      check execution.status == "ok" and execution.value.intVal == number
      check execution.error.kind == vkNone and execution.errorMessage == ""
      check execution.sideEffects.len == 1
      check dictGet(execution.sideEffects[0].dictVal, stringValue("message")).intVal == number
    let failed = evaluator.handleScript("print 'before'; fail `invalid` #{message: 'bad request'}")
    check failed.status == "err" and failed.errorMessage == "bad request"
    check failed.sideEffects.len == 1
    check valueEqual(metaGet(failed.error.dictVal, "kind"), pathValue("domain"))
    check evaluator.handleScript("return 12; missing").value.intVal == 12
    check evaluator.handleScript("run [print 'sandbox'; 3]").sideEffects.len == 1

  test "runtime diagnostics retain body tokens source lines and call chains":
    let evaluator = newEvaluator(parser)
    defer: evaluator.close()
    let execution = evaluator.handleScript("boom: fn {x} [x |div 0]\nouter: fn {x} [boom x]\nouter 7")
    check execution.status == "err"
    for fragment in ["ZeroDivisionError", "in line 1", "boom: fn {x}", "^", "SLIP stacktrace:"]:
      check fragment in execution.errorMessage
    let trace = metaGet(execution.error.dictVal, "trace").listVal.items
    check trace.len == 3
    for i, text in ["x", "boom", "outer"]:
      check metaGet(trace[i].dictVal, "text").strVal == text
    check execution.sideEffects.len == 1
    check metaGet(execution.sideEffects[0].dictVal, "message").strVal == execution.errorMessage
    let body = evaluator.handleScript("f: fn {} [\ncore-div 1 0\n]\nf")
    check metaGet(body.errorToken.dictVal, "line").intVal == 2
    check metaGet(body.errorToken.dictVal, "text").strVal == "core-div"
    expect ZeroDivisionError: discard evaluator.run("core-div 1 0")

  test "parse errors report once while captured errors emit no diagnostic effects":
    let evaluator = newEvaluator(parser)
    defer: evaluator.close()
    let broken = evaluator.handleScript("x : 1")
    check broken.status == "err" and "ParseError:" in broken.errorMessage
    check broken.sideEffects.len == 1
    let captured = evaluator.handleScript("do [core-div 1 0]")
    check captured.status == "ok" and captured.sideEffects.len == 0
    check metaGet(captured.value.dictVal, "effects").listVal.items.len == 0
    let extra = evaluator.handleScript("f: fn {} [return 1 = 1]; f")
    check "return takes at most one value" in extra.errorMessage
    let dispatch = evaluator.handleScript("f: fn {x: int} [x]; f 'wrong'")
    check "args: (string)" in dispatch.errorMessage and "candidates:" in dispatch.errorMessage

  test "cached imports and file-loaded execution retain nested function source":
    let directory = createTempDir("slip-diagnostics-", "", "/tmp/opencode")
    defer: removeDir(directory)
    let filename = directory / "body.slip"
    writeFile(filename, "boom: fn {} [\ncore-div 1 0\n]")
    let evaluator = newEvaluator(parser)
    defer: evaluator.close()
    evaluator.resources.sourceDir = directory
    for source in ["module: import `file://body.slip`; module.boom",
                   "code: file://body.slip; run-with code (current-scope); boom"]:
      let execution = evaluator.handleScript(source)
      check execution.status == "err" and filename in execution.errorMessage
      check metaGet(execution.errorToken.dictVal, "line").intVal == 2

  test "native host gateways preserve caller-owned identities and exact IDs":
    var person: SlipValue
    var lookups: seq[string]
    let loader = nativeFunction("load", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        lookups.add(args[0].strVal)
        person)
    let evaluator = newEvaluator(parser, hostData = loader)
    defer: evaluator.close()
    discard evaluator.run("Character: scope #{}; describe: fn {x: Character} ['typed']")
    person = evaluator.run("create Character #{hp: 77}")
    check scopeGet(evaluator.root, "host-data").funcVal == loader.funcVal
    let loaded = evaluator.handleScript("p: host-object 'id:person'; #[describe p, p.hp]")
    check loaded.status == "ok" and toJson(loaded.value) == %*["typed", 77]
    check lookups == @["id:person"]
    discard evaluator.handleScript("p.hp: 80")
    check dictGet(person.dictVal, stringValue("hp")).intVal == 80
    check evaluator.run("host-data 'id:person'").dictVal == person.dictVal
    check evaluator.run("host-object p").dictVal == person.dictVal

  test "as-slip keeps the supplied graph and recognizes nested markers at use":
    let evaluator = newEvaluator(parser)
    defer: evaluator.close()
    let raw = fromJson(%*{"__slip__": {"type": "scope", "prototype": "Visitor"}, "hp": 10})
    let shared = listValue(@[raw, raw])
    shared.listVal.items.add(shared)
    bindLocal(evaluator.scope, "input", shared)
    let converted = evaluator.run("as-slip input")
    check converted.listVal == shared.listVal
    check converted.listVal.items[0].dictVal == converted.listVal.items[1].dictVal
    check converted.listVal.items[2].listVal == converted.listVal
    check not evaluator.run("has input[0] '__slip__'").boolVal
    check dictHas(raw.dictVal, stringValue("__slip__"))
    let another = evaluator.run("as-slip input")
    check another.listVal == converted.listVal
    check not scopeHas(evaluator.root, "Visitor")
    check evaluator.run("input[0].meta.parent").dictVal == evaluator.run("input[1].meta.parent").dictVal
    bindLocal(evaluator.scope, "native", converted.listVal.items[0])
    check evaluator.run("as-slip native").dictVal == raw.dictVal

  test "conversion resolves visible prototypes and validates marker metadata":
    let evaluator = newEvaluator(parser)
    defer: evaluator.close()
    check toJson(evaluator.run("""
      Character: scope #{kind: 'local'}
      obj: as-slip #{'__slip__': #{type: 'scope', prototype: 'Character'}, hp: 10}
      #[is-a obj Character, obj.kind, obj.hp]
    """)) == %*[true, "local", 10]
    for source in ["as-slip #{'__slip__': 7}",
                   "as-slip #{'__slip__': #{type: 'unknown'}}",
                   "as-slip #{'__slip__': #{type: 'scope', version: 2}}",
                   "as-slip #{'__slip__': #{type: 'scope', prototype: ''}}",
                   "Invalid: 7; as-slip #{'__slip__': #{type: 'scope', prototype: 'Invalid'}}"]:
      check evaluator.handleScript(source).status == "err"

  test "generated prototypes and captures are isolated across evaluators":
    var prototypes: seq[DictRef]
    for number in [10, 20]:
      let evaluator = newEvaluator(parser)
      defer: evaluator.close()
      let host = nativeFunction("host", 0, 0,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(number))
      bindLocal(evaluator.root, "host", host)
      discard evaluator.run("f: fn {} [host]; as-slip #{'__slip__': #{type: 'scope', prototype: 'Visitor'}}")
      bindLocal(evaluator.root, "host", nativeFunction("replacement", 0, 0,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = intValue(-1)))
      check evaluator.run("f").intVal == number
      prototypes.add(scopeGet(evaluator.root, "Visitor").dictVal)
    check prototypes[0] != prototypes[1]

  test "closing is idempotent and prevents all evaluator execution entry points":
    let evaluator = newEvaluator(parser)
    evaluator.close()
    evaluator.close()
    expect ValueError: discard evaluator.handleScript("1")
    expect ValueError: discard evaluator.run("1")
    expect ValueError: discard evaluator.runCode(newCode())

  test "native checked overflow remains native and is captured at result boundaries":
    when compileOption("overflowChecks"):
      let evaluator = newEvaluator(parser)
      defer: evaluator.close()
      let source = $high(int) & " + 1"
      expect OverflowDefect: discard evaluator.run(source)
      let execution = evaluator.handleScript(source)
      check execution.status == "err" and "OverflowDefect" in execution.errorMessage
      check valueEqual(metaGet(execution.error.dictVal, "code"), pathValue("overflow-defect"))
      let captured = evaluator.handleScript("do [" & source & "]")
      check captured.status == "ok" and captured.sideEffects.len == 0
      check valueEqual(metaGet(metaGet(captured.value.dictVal, "error").dictVal, "code"), pathValue("overflow-defect"))
