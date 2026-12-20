import std/[httpclient, httpcore, json, monotimes, os, strutils, tables, times]
import chronos
import slip_nim
import slip_nim/jobs
from std/net import getFd
from std/nativesockets import osInvalidSocket

let syntax = loadSlipParser()

proc fetch(arguments: JsonNode): Future[JsonNode] {.async.} =
  await sleepAsync(chronos.milliseconds(1))
  return %*{"value": arguments[0], "thread": getThreadId()}

var gates {.threadvar.}: seq[Future[void]]
proc gated(arguments: JsonNode): Future[JsonNode] {.async.} =
  let gate = newFuture[void]("gated")
  gates.add(gate)
  await gate
  return %*{"key": arguments[0], "thread": getThreadId()}

proc releaseGates(arguments: JsonNode): Future[JsonNode] {.async.} =
  if gates.len != 2: raise newException(ValueError, "Expected overlapping jobs")
  for gate in gates: gate.complete()
  return %getThreadId()

proc externalFailure(arguments: JsonNode): Future[JsonNode] {.async.} =
  await sleepAsync(chronos.milliseconds(1))
  raise newException(ValueError, "external failure")

proc pending(arguments: JsonNode): Future[JsonNode] {.async.} =
  writeFile(arguments[0].getStr, "started")
  try: await sleepAsync(chronos.seconds(60))
  finally: writeFile(arguments[1].getStr, "cleaned")
  return newJNull()

proc reenter(arguments: JsonNode): Future[JsonNode] {.async.} =
  let address = cast[ptr Evaluator](cast[pointer](arguments[0].getBiggestInt))
  # Bypass static effects only to verify the runtime owner guard rejects reentry.
  {.cast(gcsafe), cast(raises: [CatchableError]), cast(tags: []).}:
    case arguments[1].getInt
    of 0: discard address[].handleScript("must-not-run: 7")
    of 1: discard address[].resources.request(HttpGet, "https://must-not-request", dictValue().dictVal)
    of 2: address[].close()
    of 3: discard address[].resources.importModule(stringValue("file://must-not-load.slip"), address[].scope)
    of 4: discard address[].submit("https://must-not-request#(headers: (mark))")
    of 5: discard address[].resources.resource(scopeGet(address[].scope, "url"), address[].scope)
    else: discard address[].resources.importModule(scopeGet(address[].scope, "module"), address[].scope)
  return newJNull()

proc taskCount(): int =
  when defined(linux):
    for kind, path in walkDir("/proc/self/task"): inc result

proc fdCount(): int =
  when defined(linux):
    for kind, path in walkDir("/proc/self/fd"): inc result

proc waitFile(path: string) =
  let started = getMonoTime()
  while not fileExists(path):
    doAssert (getMonoTime() - started).inSeconds < 5
    sleep(1)

proc overlap(url: string) =
  let runner = newEvaluator(syntax)
  defer: runner.close()
  let first = runner.submit(url & "/first")
  let launched = runner.handleScript("job: submit `" & url & "/second`; job")
  doAssert launched.status == "ok", launched.errorMessage
  let second = JobFuture(launched.value.opaqueVal)
  doAssert not first.finished and not second.finished
  try:
    discard jobResult(first)
    doAssert false
  except ValueError as error: doAssert "not complete" in error.msg
  doAssert not runner.handleScript("job-done job").value.boolVal
  doAssert "not complete" in runner.handleScript("job-result job").errorMessage
  doAssert runner.handleScript("hp: 100; hp: - 7; hp").value.intVal == 93
  stdout.writeLine("ready")
  stdout.flushFile()
  doAssert stdin.readLine() == "release"
  doAssert toJson(waitFor first) == %*{"path": "/first"}
  doAssert toJson(waitFor second) == %*{"path": "/second"}
  let collected = runner.handleScript("#[job-done job, job-result job]")
  doAssert collected.status == "ok", collected.errorMessage
  doAssert toJson(collected.value) == %*[true, {"path": "/second"}]

proc nativeOperations() =
  let runner = newEvaluator(syntax)
  defer: runner.close()
  bindLocal(runner.root, "fetch", ioFunction(gated))
  doAssert ioOperation(scopeGet(runner.root, "fetch")) == gated
  let a = runner.submit(scopeGet(runner.root, "fetch"), fromJson(%["first"]))
  let b = runner.handleScript("start: fn {key} [submit `fetch` #[key]]; start 'second'")
  doAssert b.status == "ok", b.errorMessage
  let launched = JobFuture(b.value.opaqueVal)
  doAssert not a.finished and not launched.finished
  let workerId = (waitFor runner.submit(releaseGates)).intVal
  doAssert workerId != getThreadId()
  doAssert toJson(waitFor a) == %*{"key":"first","thread":workerId}
  doAssert toJson(waitFor launched) == %*{"key":"second","thread":workerId}
  let operation = ioFunction(fetch)
  doAssert ioOperation(operation) == fetch
  bindLocal(runner.scope, "operations", listValue(@[operation]))
  bindLocal(runner.scope, "index", intValue(0))
  for path in ["operations[0]", "operations(index)"]:
    let direct = waitFor runner.submit(path, fromJson(%[7]))
    doAssert metaGet(direct.dictVal, "value").intVal == 7
    let bound = runner.handleScript("submit `" & path & "` #[8]")
    doAssert bound.status == "ok", bound.errorMessage
    doAssert metaGet((waitFor JobFuture(bound.value.opaqueVal)).dictVal, "value").intVal == 8
  discard runner.handleScript("launch: fn {position} [submit `operations[position]` #[9]]")
  let first = waitFor runner.submit(fetch, %*[7])
  let started = runner.handleScript("launch 0")
  doAssert started.status == "ok", started.errorMessage
  let second = waitFor JobFuture(started.value.opaqueVal)
  doAssert metaGet(first.dictVal, "value").intVal == 7
  doAssert metaGet(second.dictVal, "value").intVal == 9
  doAssert metaGet(first.dictVal, "thread").intVal != getThreadId()
  doAssert metaGet(first.dictVal, "thread").intVal == metaGet(second.dictVal, "thread").intVal
  let failed = runner.submit(externalFailure)
  try:
    discard waitFor failed
    doAssert false
  except ValueError as error: doAssert error.msg == "external failure"
  bindLocal(runner.scope, "failed", opaqueValue(failed))
  for _ in 0 .. 1:
    let captured = runner.handleScript("do [job-result failed]")
    doAssert captured.status == "ok" and captured.sideEffects.len == 0
    let error = metaGet(captured.value.dictVal, "error")
    doAssert metaGet(error.dictVal, "message").strVal == "external failure"
    doAssert metaGet(error.dictVal, "trace").listVal.items.len == 1
  let borrowed = chronos.newFuture[SlipValue]("borrowed-host-value")
  bindLocal(runner.root, "opaque", nativeFunction("opaque", 0, 0,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = opaqueValue(borrowed)))
  let data = runner.handleScript("opaque")
  doAssert data.status == "ok" and data.value.opaqueVal == RootRef(borrowed)
  doAssert not borrowed.finished
  runner.close()
  doAssert not borrowed.finished
  borrowed.complete(intValue(7))

proc shutdown(directory: string) =
  let threads = taskCount()
  let runner = newEvaluator(syntax)
  let worker = runner.resources.worker
  let entered = directory / "entered"
  let cleaned = directory / "cleaned"
  let job = runner.submit(pending, %*[entered, cleaned])
  waitFile(entered)
  runner.close()
  doAssert worker.closed and runner.resources.closed
  when defined(linux): doAssert taskCount() == threads
  doAssert fileExists(cleaned) and job.cancelled
  try:
    discard jobResult(job)
    doAssert false
  except chronos.CancelledError: discard
  runner.close()
  try:
    discard runner.submit(pending)
    doAssert false
  except ValueError as error: doAssert "closed" in error.msg

proc bounded(directory: string) =
  let runner = newEvaluator(syntax)
  defer: runner.close()
  var jobs: seq[JobFuture]
  for i in 0 .. 127:
    jobs.add(runner.submit(pending, %*[directory / ("entered-" & $i), directory / ("cleaned-" & $i)]))
  for i in 0 .. 31: waitFile(directory / ("entered-" & $i))
  doAssert not fileExists(directory / "entered-127")
  try:
    discard runner.submit(pending, %*[directory / "must-not-start", directory / "unused"])
    doAssert false
  except ValueError as error: doAssert "queue is full" in error.msg
  waitFor jobs[127].cancelAndWait()
  doAssert jobs[127].cancelled and not fileExists(directory / "entered-127")
  runner.close()
  for i in 0 .. 31: doAssert fileExists(directory / ("cleaned-" & $i))
  for i in 32 .. 127: doAssert not fileExists(directory / ("entered-" & $i))

proc foreground(url: string) =
  let runner = newEvaluator(syntax)
  defer: runner.close()
  var callbackRan = false
  callSoon(proc(_: pointer) {.gcsafe, raises: [].} = callbackRan = true)
  doAssert runner.handleScript(url & "/ping").value.strVal == "pong"
  doAssert not callbackRan
  waitFor sleepAsync(chronos.milliseconds(1))
  doAssert callbackRan

proc optout(url: string) =
  let threads = taskCount()
  let data = fromJson(%*{"hp":10})
  let runner = newEvaluator(syntax, backgroundIO = false, hostData = nativeFunction("load",1,1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = data))
  defer: runner.close()
  doAssert runner.resources.worker == nil
  bindLocal(runner.root, "fetch", ioFunction(fetch))
  try:
    discard runner.submit(fetch)
    doAssert false
  except ValueError as error: doAssert "Background I/O is disabled" in error.msg
  let disabled = runner.handleScript("submit `fetch`")
  doAssert disabled.status == "err" and "Background I/O is disabled" in disabled.errorMessage
  doAssert toJson(listValue(disabled.sideEffects)) == %*[{"topics":["stderr"],"message":disabled.errorMessage}]
  var calls = 0
  bindLocal(runner.root, "mark", nativeFunction("mark", 0, 0,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      inc calls
      intValue(7)))
  for target in ["missing-name", url & "/none#(headers: (mark))"]:
    try:
      discard runner.submit(target)
      doAssert false
    except ValueError as error: doAssert "Background I/O is disabled" in error.msg
  let failed = runner.handleScript("submit `" & url & "/none#(headers: (mark))`")
  doAssert failed.status == "err" and calls == 0
  doAssert "Background I/O is disabled" in failed.errorMessage
  doAssert toJson(listValue(failed.sideEffects)) == %*[{"topics":["stderr"],"message":failed.errorMessage}]
  doAssert runner.handleScript("mark").value.intVal == 7
  var owners: seq[int]
  bindLocal(runner.root,"host-number",nativeFunction("host-number",0,0,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      owners.add(getThreadId())
      intValue(40)))
  let result = runner.handleScript("person: host-object 'item'; for {i} 0 3 [person.hp: - 1]; person.hp")
  doAssert result.status == "ok" and result.value.intVal == 7 and toJson(data) == %*{"hp":7}
  let path = getAppDir() / "optout.slip"
  writeFile(path,"answer: fn {n: `int`} [(host-number) + n] |public")
  defer: removeFile(path)
  let module = runner.importPublicModule("file://" & path)
  let answer = module.runJsonCommand(%*{"function":"answer","arguments":{"n":2}})
  doAssert answer.status == "ok" and answer.value.intVal == 42 and owners == @[getThreadId()]
  doAssert runner.handleScript(url & "/login").status == "ok"
  doAssert runner.handleScript(url & "/session").value.strVal == "session=one"
  doAssert runner.resources.worker == nil
  runner.close()
  runner.close()
  try:
    discard runner.handleScript("1")
    doAssert false
  except ValueError as error: doAssert "closed" in error.msg
  try:
    discard runner.submit(fetch)
    doAssert false
  except ValueError as error: doAssert "closed" in error.msg
  when defined(linux): doAssert taskCount() == threads

proc session(url: string) =
  let runner = newEvaluator(syntax)
  defer: runner.close()
  doAssert runner.handleScript(url & "/login").status == "ok"
  doAssert (waitFor runner.submit(url & "/session")).strVal == "session=one"

proc verbs(url: string) =
  let runner = newEvaluator(syntax)
  defer: runner.close()
  var evaluated: seq[string]
  let hostThread = getThreadId()
  bindLocal(runner.root, "headers", nativeFunction("headers", 0, 0,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      doAssert getThreadId() == hostThread
      evaluated.add("metadata")
      fromJson(%*{"X-Test": "one"})))
  bindLocal(runner.root, "payload", nativeFunction("payload", 0, 0,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      evaluated.add("payload")
      fromJson(%*{"value": 7})))
  let started = runner.handleScript("""
    start: fn {timeout} [submit """ & "\"" & url & "/items#(content-type: 'application/json'; timeout: timeout; headers: (headers))<-\" #[(payload)]]\nstart 2")
  doAssert started.status == "ok", started.errorMessage
  doAssert toJson(waitFor JobFuture(started.value.opaqueVal)) == %*{"ok": true}
  doAssert evaluated == @["payload", "metadata"]
  for mode in [":", "", "~"]:
    let target = if mode == "~": "~" & url & "/items" else: url & "/items" & mode
    let arguments = if mode == ":": fromJson(%*["body"]) else: noneValue()
    doAssert toJson(waitFor runner.submit(target, arguments)) == %*{"ok": true}
  let missing = runner.submit(url & "/missing")
  try:
    discard waitFor missing
    doAssert false
  except SlipFailure as error:
    doAssert error.code == "http-error" and error.data.strVal == "missing"
  bindLocal(runner.scope, "missing", opaqueValue(missing))
  let captured = runner.handleScript("do [job-result missing]")
  let first = metaGet(captured.value.dictVal, "error")
  discard runner.handleScript("\ndo [job-result missing]")
  doAssert metaGet(metaGet(first.dictVal, "trace").listVal.items[0].dictVal, "line").intVal == 1
  let full = waitFor runner.submit(url & "/missing#(response-mode: `full`)")
  doAssert metaGet(full.dictVal, "status").intVal == 404
  let binary = listValue(@[bytesValue("\0\xff")])
  doAssert toJson(waitFor runner.submit(url & "/bytes<-", binary)) == %*{"ok": true}

proc backoff(url: string) =
  let runner = newEvaluator(syntax)
  defer: runner.close()
  let delayed = runner.submit(url & "/backoff#(retries: 1; backoff: 60)")
  stdout.writeLine("ready")
  stdout.flushFile()
  doAssert stdin.readLine() == "continue"
  doAssert (waitFor runner.submit(url & "/quick")).strVal == "done"
  doAssert not delayed.finished
  waitFor delayed.cancelAndWait()

proc reentry() =
  var runner = newEvaluator(syntax)
  defer: runner.close()
  let address = cast[BiggestInt](addr runner)
  var marks = 0
  bindLocal(runner.root, "mark", nativeFunction("mark", 0, 0,
    proc(args: seq[SlipValue]; frame: ScopeRef; stack: var seq[SlipValue]): SlipValue = inc marks))
  bindLocal(runner.scope, "url", runner.run("`https://must-not-request#(headers: (mark))`"))
  bindLocal(runner.scope, "module", codeValue(parseCode(syntax, "mark; value: 7")))
  for mode in 0 .. 6:
    try:
      discard waitFor runner.submit(reenter, %*[address, mode])
      doAssert false
    except ValueError as error: doAssert "host thread" in error.msg
  doAssert not scopeHas(runner.scope, "must-not-run")
  doAssert not runner.resources.closed and runner.resources.modules.len == 0
  doAssert marks == 0 and not scopeHas(runner.scope, "value")
  let client = newHttpClient()
  defer: client.close()
  var borrowed = newEvaluator(syntax, httpClient = client)
  defer: borrowed.close()
  try:
    discard waitFor borrowed.submit(reenter, %*[cast[BiggestInt](addr borrowed), 1])
    doAssert false
  except ValueError as error: doAssert "host thread" in error.msg

proc cleanup() =
  discard getThreadDispatcher()
  let before = fdCount()
  when defined(slipTestJobs):
    let threads = taskCount()
    for phase in ["loop", "client"]:
      putEnv("SLIP_FAIL_START", phase)
      try:
        discard newEvaluator(syntax)
        doAssert false
      except ValueError as error: doAssert phase & " startup failed" in error.msg
      finally: delEnv("SLIP_FAIL_START")
      when defined(linux): doAssert taskCount() == threads
  for i in 0 .. 2:
    let runner = newEvaluator(syntax)
    doAssert metaGet((waitFor runner.submit(fetch, %*[i])).dictVal, "value").intVal == i
    runner.close()
  when defined(linux): doAssert fdCount() == before

var entered {.threadvar.}: bool
proc forbidden(args: JsonNode): Future[JsonNode] {.async.} =
  entered = true
  return args

proc rejectLocalCode() =
  let operation = ioFunction(forbidden)
  let runner = newEvaluator(syntax, hostData = operation)
  defer: runner.close()
  bindLocal(runner.root, "action", operation)
  doAssert ioOperation(scopeGet(runner.root, "action")) == forbidden
  doAssert ioOperation(scopeGet(runner.root, "host-data")) == forbidden
  try:
    discard invoke(operation,[intValue(7)],runner.scope)
    doAssert false
  except SlipTypeError as e: doAssert "Async functions are unsupported" in e.msg
  for source in ["host-data 'id:x'", "host-object 'id:x'", "action", "action 7",
                 "apply-op: fn {op} [op 7]; apply-op action", "bound-op: partial action 7; bound-op"]:
    let failed = runner.handleScript(source)
    doAssert failed.status == "err" and "Async functions are unsupported" in failed.errorMessage, source & failed.errorMessage
    doAssert not entered
  var calls = 0
  let sync = nativeFunction("sync", 0, 0,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue = inc calls)
  try:
    discard runner.submit(sync)
    doAssert false
  except ValueError as error: doAssert "native async operation" in error.msg
  doAssert calls == 0
  when defined(slipTestJobs):
    submissions = 0
    let mechanics = runner.handleScript("""
      player: #{hp: 100}
      damage: fn {target, amount} [target.hp: - amount; target.hp]
      for {i} 0 3 [damage player 2]
      players: #[player]
      #[player.hp, players[.hp < 100].hp]
    """)
    doAssert mechanics.status == "ok" and toJson(mechanics.value) == %*[94,[94]]
    doAssert submissions == 0
  for source in ["submit [print 'must not run']", "submit (fn {} [print 'must not run'])"]:
    let execution = runner.handleScript(source)
    doAssert execution.status == "err" and "tasks are deferred" in execution.errorMessage
    doAssert toJson(listValue(execution.sideEffects)) == %*[{"topics":["stderr"],"message":execution.errorMessage}]
  for source in ["task [print 'must not run']", "sleep 1"]:
    doAssert runner.handleScript(source).status == "err"

proc wire(url: string) =
  static: doAssert not compiles(newEvaluator(syntax, httpClient = newAsyncHttpClient()))
  for background in [true,false]:
    let runner = newEvaluator(syntax,backgroundIO=background)
    let worker = runner.resources.worker
    doAssert (worker != nil) == background
    try:
      defer: runner.close()
      doAssert runner.handleScript(url & "/redirect").value.strVal == "pong"
      let client = runner.resources.httpClient
      doAssert runner.handleScript(url & "/ping").value.strVal == "pong"
      doAssert runner.resources.httpClient == client and runner.resources.worker == worker
      if not background:
        doAssert int(client.getSocket.getFd) != int(osInvalidSocket)
        raise newException(ValueError,"host failure")
    except ValueError as error: doAssert error.msg == "host failure"
    doAssert runner.resources.closed
    if background: doAssert worker.closed
    else: doAssert int(runner.resources.httpClient.getSocket.getFd) == int(osInvalidSocket)
  let client = newHttpClient()
  defer: client.close()
  let runner = newEvaluator(syntax,httpClient=client,backgroundIO=false)
  defer: runner.close()
  doAssert runner.handleScript(url & "/retry").value.strVal == "pong"
  let failed = runner.handleScript(url & "/down#(retries: 1; backoff: 0; response-mode: `full`)")
  doAssert failed.status == "err" and failed.errorMessage.len > 0
  doAssert valueEqual(metaGet(failed.error.dictVal,"kind"),pathValue("protocol"))
  doAssert dictGet(failed.error.dictVal,stringValue("protocol-status")).kind == vkNone
  doAssert metaGet(metaGet(failed.error.dictVal,"meta").dictVal,"method").strVal == "GET"
  bindLocal(runner.root,"payload",opaqueValue(HostAccess()))
  let posted = runner.handleScript("mime: 'application/json'; api: resource `" & url &
    "/payload#(content-type: mime)`; post api payload")
  doAssert posted.status == "ok", posted.errorMessage
  let resources = runner.resources
  let locator = stringValue(url & "/module")
  try:
    discard resources.importModule(locator,runner.scope)
    doAssert false
  except SlipTypeError as e: doAssert "A module must contain SLIP Code" in e.msg
  doAssert resources.modules.len == 0
  let first = resources.importModule(locator,runner.scope)
  let second = resources.importModule(locator,runner.scope)
  doAssert scopeGet(first.scopeVal,"value").intVal == 8 and first.scopeVal.parent == second.scopeVal.parent
  let handle = resources.resource(stringValue(url & "/original"),runner.scope)
  dictSet(runner.scope.meta,stringValue("imports"),getterValue(proc(scope: ScopeRef): SlipValue =
    bindLocal(handle.scopeVal,"locator",stringValue(url & "/changed"))
    listValue()))
  let changed = resources.importModule(handle,runner.scope)
  doAssert scopeGet(changed.scopeVal,"value").intVal == 9
  runner.close()
  doAssert int(client.getSocket.getFd) != int(osInvalidSocket) and client.getContent(url & "/ping") == "pong"

proc main() =
  let args = commandLineParams()
  case args[0]
  of "overlap": overlap(args[1])
  of "native": nativeOperations()
  of "shutdown": shutdown(args[1])
  of "bounded": bounded(args[1])
  of "optout": optout(args[1])
  of "session": session(args[1])
  of "verbs": verbs(args[1])
  of "backoff": backoff(args[1])
  of "foreground": foreground(args[1])
  of "reentry": reentry()
  of "cleanup": cleanup()
  of "reject": rejectLocalCode()
  of "wire": wire(args[1])
  else: raise newException(ValueError, "Unknown job check")
main()
