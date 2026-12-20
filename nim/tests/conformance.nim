## Test-only line transport. Each setup owns a fresh evaluator until close or EOF.
import std/[httpclient, json, os, sequtils, sets, tables]
import chronos
import slip_nim
import slip_nim/http_io

type HostToken = ref object of RootObj
  id: int

proc callableFixture(root: ScopeRef) =
  let keep = nativeFunction("keep", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      args[0])
  for name in ["keep", "take", "identity"]: bindLocal(root, name, keep)
  bindLocal(root, "keep-pipe", pipeValue(keep))
  bindLocal(root, "target", scopeGet(root, "add"))
  proc counted(name: string; arity: int): SlipValue =
    nativeFunction(name, arity, arity,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        discard invoke(scopeGet(root, "emit"), [stringValue("calls"), stringValue(name)], scope)
        if name == "make": return scopeGet(root, "zero")
        if arity == 0: return intValue(7)
        if arity == 1: return args[0]
        invoke(scopeGet(root, "add"), args, scope))
  for name in ["zero", "time", "make"]: bindLocal(root, name, counted(name, 0))
  bindLocal(root, "one", counted("one", 1))
  bindLocal(root, "two", counted("two", 2))
  let box = dictValue()
  for name in ["time", "zero", "keep"]: dictSet(box.dictVal, stringValue(name), scopeGet(root, name))
  bindLocal(root, "box", box)
  bindLocal(root, "optional", nativeFunction("optional", 1, 3,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
      result = listValue(args)
      if args.len < 2: result.listVal.items.add(intValue(10))
      if args.len < 3: result.listVal.items.add(intValue(20))))

proc encode(value: SlipValue; ancestors = default(HashSet[pointer])): JsonNode =
  # Tag the transport, never the user dictionary. Identity assertions belong
  # in native tests; do not turn executable values into display strings.
  case value.kind
  of vkPath: result = %*["path", formatPath(value.pathVal)]
  of vkCode: result = %*["code", formatSource(value)]
  of vkOpaque:
    if not (value.opaqueVal of HostToken): raise newException(ValueError, "Expected host data")
    result = %*["opaque", HostToken(value.opaqueVal).id]
  of vkBytes: result = %*["bytes", toJson(value)]
  of vkIString: result = %*["i-string", value.strVal]
  of vkList:
    let id = cast[pointer](value.listVal)
    if id in ancestors: raise newException(ValueError, "Native cycle assertion required")
    var nested = ancestors
    nested.incl(id)
    var items = newJArray()
    for item in value.listVal.items: items.add(encode(item, nested))
    result = %*["list", items]
  of vkDict:
    if value.identity in ancestors: raise newException(ValueError, "Native cycle assertion required")
    var nested = ancestors
    nested.incl(value.identity)
    var items = newJArray()
    for key, item in value.dictVal.entries:
      items.add(%*[encode(keyValue(key), nested), encode(item, nested)])
    result = %*["dict", items]
  of vkFunction: result = %*["function", cast[int](value.funcVal)]
  of vkScope: result = %*["frame", cast[int](value.scopeVal)]
  of vkNone, vkBool, vkInt, vkFloat, vkString: result = toJson(value)
  else: raise newException(ValueError, "Native assertion required for " & $value.kind)

proc response(answer: ExecutionResult): JsonNode =
  var effects = newJArray()
  for effect in answer.sideEffects: effects.add(encode(effect))
  %*{"status": answer.status, "value": encode(answer.value),
     "error": encode(answer.error), "side_effects": effects,
     "error_token": encode(answer.errorToken)}

proc run(setup: JsonNode) =
  let parser = if setup{"noParser"}.getBool: SlipParser(repoRoot: getAppDir())
               else: defaultParser()
  var inputs: Table[int, SlipValue]
  proc input(node: JsonNode): SlipValue
  proc callback(id: int; args: openArray[SlipValue]): SlipValue =
    echo $(%*{"callback": id, "args": args.mapIt(encode(it))})
    flushFile(stdout)
    let reply = parseJson(stdin.readLine())
    if reply.hasKey("exception"): raise newException(ValueError, reply["exception"].getStr)
    input(reply["result"])
  proc input(node: JsonNode): SlipValue =
    if node.kind != JArray: return fromJson(node)
    let id = node[1].getInt
    case node[0].getStr
    of "ref": return inputs[id]
    of "opaque":
      result = opaqueValue(HostToken(id: id))
      inputs[id] = result
    of "bytes":
      var data = ""
      for item in node[2]: data.add(char(item.getInt))
      result = bytesValue(data)
      inputs[id] = result
    of "list":
      result = listValue()
      inputs[id] = result
      for item in node[2]: result.listVal.items.add(input(item))
    of "dict":
      result = dictValue()
      inputs[id] = result
      for pair in node[2]: dictSet(result.dictVal, input(pair[0]), input(pair[1]))
    of "host":
      let host = HostAccess()
      host.read = proc(key: SlipValue): SlipValue = callback(id, [stringValue("read"), key])
      host.write = proc(key, value: SlipValue) = discard callback(id, [stringValue("write"), key, value])
      host.delete = proc(key: SlipValue) = discard callback(id, [stringValue("delete"), key])
      host.contains = proc(key: SlipValue): bool = callback(id, [stringValue("contains"), key]).boolVal
      result = opaqueValue(host)
      inputs[id] = result
    of "callback":
      result = nativeFunction(node[2].getStr, node[3].getInt, node[4].getInt,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
          callback(id, args))
      inputs[id] = result
    else: raise newException(ValueError, "Unknown host input")
  let loader = if setup.hasKey("loader"): input(setup["loader"]) else: noneValue()
  let client = if setup{"borrowed"}.getBool: newHttpClient() else: nil
  defer:
    if client != nil: client.close()
  let evaluator = newEvaluator(parser, httpClient = client, hostData = loader,
                               backgroundIO = setup["background"].getBool)
  defer: evaluator.close()
  var modules: seq[PublicModule]
  var jobs: seq[JobFuture]
  if setup.hasKey("callables"):
    evaluator.initialize()
    callableFixture(evaluator.root)
  for line in stdin.lines:
    let request = parseJson(line)
    if request.hasKey("closeSession"): return
    let source = request["source"].getStr
    try:
      if request.hasKey("submit"):
        let args = fromJson(request["args"])
        jobs.add(evaluator.submit(request["submit"].getStr, args))
        echo $(%*{"job": jobs.high})
      elif request.hasKey("job"):
        let job = jobs[request["job"].getInt]
        evaluator.pollIO()
        case request["action"].getStr
        of "done": echo $(%*{"done": job.finished})
        of "cancel":
          waitFor job.cancelAndWait()
          echo $(%*{"cancelled": job.cancelled})
        of "result":
          try:
            if not job.finished and not waitFor job.withTimeout(chronos.milliseconds(request["ms"].getInt)):
              echo """{"timeout":true}"""
            else:
              echo $(%*{"value": encode(jobResult(job))})
          except SlipFailure as failure:
            echo $(%*{"failure": encode(failureValue(failure))})
        else: raise newException(ValueError, "Unknown job request")
      elif request.hasKey("library"):
        let code = evaluator.library
        echo $(%*{"path": code.sourcePath, "unbound": code.prepared == nil,
                  "source": formatSource(codeValue(code))})
        if request.hasKey("clear"): code.nodes.setLen(0)
      elif request.hasKey("invoke"):
        let fn = scopeGet(evaluator.scope, request["invoke"].getStr)
        echo $(%*{"value": encode(invoke(fn, [], evaluator.scope))})
      elif request.hasKey("httpOptions"):
        let options = fromJson(request["httpOptions"])
        let prepared = prepareHttp(HttpPost, source, options.dictVal, stringValue("body"))
        echo $(%*{"timeout": prepared.timeout})
      elif request.hasKey("import"):
        evaluator.resources.sourceDir = request["directory"].getStr
        modules.add(evaluator.importPublicModule(request["import"].getStr))
        echo $(%*{"module": modules.high})
      elif request.hasKey("module"):
        let api = modules[request["module"].getInt]
        let params = request["params"].getElems.mapIt(it.getStr)
        let host = fromJson(request["host"])
        let command = request["command"]
        case request["operation"].getStr
        of "names": echo $(%api.publicNames())
        of "validate":
          api.validateJsonCommand(command, params)
          echo "{}"
        of "markers":
          let original = scopeGet(scopeGet(api.exports, "mechanics").scopeVal, source)
          let exported = api.publicExports[source]
          echo $(%*{"original": encode(metaGet(original.funcVal.meta, "public")),
                    "export": encode(metaGet(exported.funcVal.meta, "public"))})
        of "prototype":
          let item = markScope(metaGet(host.dictVal, "object"))
          dictSet(item.scopeMetadata, stringValue("parent"), scopeGet(api.exports, source))
          echo $response(api.runJsonCommand(command, host))
        of "schema": echo $api.jsonSchema(params)
        of "schemas": echo $api.commandsSchema(params)
        of "convert": echo $api.jsonCommandFromSource(source, params)
        of "run":
          let answer = if command.kind == JString: api.runJsonCommand(command.getStr, host)
                       else: api.runJsonCommand(command, host)
          echo $response(answer)
        of "batch": echo $(%api.runJsonCommands(command, host).mapIt(response(it)))
        else: raise newException(ValueError, "Unknown module request")
      elif request.hasKey("roundTrip"):
        let code = parseCode(parser, source)
        let rendered = formatSource(codeValue(code))
        let restored = parseCode(parser, rendered).nodes[0].items[0]
        echo $(%*{"code": restored.kind == vkCode,
                  "equal": valueEqual(restored, codeValue(code)),
                  "stable": formatSource(restored) == rendered,
                  "unbound": code.prepared == nil, "rendered": rendered})
      elif request.hasKey("addition"):
        let left = fromJson(request["left"])
        let right = fromJson(request["right"])
        bindLocal(evaluator.scope, "left", left)
        bindLocal(evaluator.scope, "right", right)
        let value = evaluator.run(source)
        let fresh = left.kind != vkList or (value.kind == vkList and
          value.listVal != left.listVal and (right.kind != vkList or value.listVal != right.listVal))
        echo $(%*{"value": toJson(value), "fresh": fresh,
                  "left": toJson(scopeGet(evaluator.scope, "left")),
                  "right": toJson(scopeGet(evaluator.scope, "right"))})
      elif request.hasKey("bind"):
        let frame = if request["root"].getBool: evaluator.root else: evaluator.scope
        bindLocal(frame, request["bind"].getStr, input(request["value"]))
        echo """{"bound":true}"""
      elif request.hasKey("lookup"):
        let frame = if request["root"].getBool: evaluator.root else: evaluator.scope
        let name = request["lookup"].getStr
        if request.hasKey("local"): echo $(%*{"present": frame.localHas(name)})
        elif scopeHas(frame, name): echo $(%*{"value": encode(scopeGet(frame, name))})
        else: echo """{"missing":true}"""
      elif request.hasKey("grammar"):
        let grammar = SlipGrammar(request["grammar"].getInt)
        let reader = loadSlipParser(grammar = grammar, placeholder = request["placeholder"].getBool)
        echo $reader.parseResult(source, request["start"].getStr)
      elif request.hasKey("parse"):
        discard parseCode(parser, source)
        echo """{"parsed":true}"""
      else:
        evaluator.resources.sourceDir = request["directory"].getStr
        var answer = if request.hasKey("file"): evaluator.handleFile(request["file"].getStr)
                     else: evaluator.handleScript(source, request["path"].getStr)
        if answer.value.kind == vkOpaque and answer.value.opaqueVal of JobFuture:
          jobs.add(JobFuture(answer.value.opaqueVal))
          answer.value = noneValue()
          let data = response(answer)
          data["job"] = %jobs.high
          echo $data
        else: echo $response(answer)
    except ParseError as error:
      echo $(%*{"syntax": error.msg})
    except CatchableError as error:
      echo $(%*{"transport": error.msg})
    flushFile(stdout)

for line in stdin.lines:
  let setup = parseJson(line)
  run(setup)
  if not setup{"reuse"}.getBool: break
  echo """{"closed":true}"""
  flushFile(stdout)
