import std/[encodings, httpclient, os, strutils, tables]
import chronos as asyncio
import ./[ast, cache, codecs, core, http_cookies, http_io, jobs, parser, source, value]

export IOOperation, JobFuture, ioFunction, jobResult

type Resources* = ref object
  root*: ScopeRef
  parser*: SlipParser
  sourceDir*: string
  closed*: bool
  httpClient*: HttpClient
  ownsHttpClient*: bool
  worker*: IOWorker
  ownerThread: int
  cookies: CookieStore
  modules*: Table[string, tuple[code: CodeRef, exports: ScopeRef]]
  codeCache*: CodeCache

proc checkOpen(resources: Resources) =
  if resources.ownerThread != getThreadId(): raise newException(ValueError, "This operation belongs to the host thread")
  if resources.closed: raise newException(ValueError, "Resources are closed")

proc path*(resources: Resources; locator: string; scope: ScopeRef): string =
  if not locator.startsWith("file://"):
    raise newException(ValueError, "Unsupported resource locator: " & locator)
  var filename = locator[7 .. ^1]
  if filename.len == 0: filename = "."
  filename = expandTilde(filename)
  let directory = contextValue(scope, "source_dir")
  let base = if directory.kind in {vkString, vkIString}: directory.strVal
             elif resources.sourceDir.len > 0: resources.sourceDir else: getCurrentDir()
  resolvedFile(absolutePath(filename, base))

proc resource*(resources: Resources; target: SlipValue; scope: ScopeRef): SlipValue =
  resources.checkOpen()
  if target.kind == vkScope and isTruthy(metaGet(target.scopeVal.meta, "resource")): return target
  var locator: string
  var options = dictValue()
  if target.kind == vkPath:
    let path = target.pathVal
    if not path.locator or path.keys.len != 1:
      raise newException(ValueError, "Expected one resource locator")
    locator = path.keys[0].name
    options = pathOptions(path, scope)
  elif target.kind in {vkString, vkIString}: locator = target.strVal
  else: raise newException(ValueError, "Expected a resource locator")
  if locator.startsWith("file://"): locator = "file://" & resources.path(locator, scope)
  elif not locator.startsWith("http://") and not locator.startsWith("https://"):
    raise newException(ValueError, "Unsupported resource locator: " & locator)
  result = scopeValue()
  dictSet(result.scopeVal.meta, stringValue("resource"), boolValue(true))
  bindLocal(result.scopeVal, "locator", stringValue(locator))
  bindLocal(result.scopeVal, "options", options)

proc configuration(handle, options: SlipValue): SlipValue =
  result = dictValue()
  let defaults = scopeGet(handle.scopeVal, "options")
  if defaults.kind != vkDict: raise newException(ValueError, "Resource options must be a dict")
  result.dictVal.entries = defaults.dictVal.entries
  if options.kind == vkNone: return
  if options.kind != vkDict: raise newException(ValueError, "Resource options must be a dict")
  for key, value in options.dictVal.entries: result.dictVal.entries[key] = value

proc readCode(resources: Resources; filename: string): CodeRef =
  resources.codeCache.loadCode(filename, resources.parser)

proc request*(resources: Resources; verb: HttpMethod; locator: string;
              config: DictRef; value = noneValue()): SlipValue =
  resources.checkOpen()
  let prepared = prepareHttp(verb, locator, config, value)
  if resources.ownsHttpClient and resources.worker != nil:
    # Foreground SLIP waits only for I/O, never pumping host callbacks mid-script.
    return resources.worker.waitResult(resources.worker.submitHttp(prepared))
  if resources.httpClient == nil: resources.httpClient = newHttpClient(timeout = 10000)
  finishHttp(prepared, sendHttp(resources.httpClient, prepared,
    if resources.ownsHttpClient: resources.cookies else: nil))

proc get*(resources: Resources; target: SlipValue; scope: ScopeRef;
          options = noneValue()): SlipValue =
  let handle = resources.resource(target, scope)
  let config = configuration(handle, options).dictVal
  let locator = scopeGet(handle.scopeVal, "locator").strVal
  if not locator.startsWith("file://"): return resources.request(HttpGet, locator, config)
  let filename = resources.path(locator, scope)
  if dirExists(filename):
    result = dictValue()
    for kind, child in walkDir(filename):
      if kind in {pcFile, pcLinkToFile}:
        dictSet(result.dictVal, stringValue(child.extractFilename), bytesValue(readFile(child)))
    return
  let encoding = metaGet(config, "encoding")
  if encoding.kind != vkNone:
    return stringValue(convert(readFile(filename), "UTF-8", display(encoding)))
  let suffix = filename.splitFile.ext.toLowerAscii()
  case suffix
  of ".slip": codeValue(resources.readCode(filename))
  of ".json": decodeStructured("json", readFile(filename))
  of ".yaml", ".yml": decodeStructured("yaml", readFile(filename))
  of ".toml": decodeStructured("toml", readFile(filename))
  else: stringValue(readFile(filename))

proc put*(resources: Resources; target, value: SlipValue; scope: ScopeRef;
          options = noneValue()): SlipValue =
  let handle = resources.resource(target, scope)
  let config = configuration(handle, options).dictVal
  let locator = scopeGet(handle.scopeVal, "locator").strVal
  if not locator.startsWith("file://"): return resources.request(HttpPut, locator, config, value)
  let filename = resources.path(locator, scope)
  createDir(filename.parentDir)
  if value.kind == vkBytes:
    writeFile(filename, value.strVal)
    return noneValue()
  let encoding = metaGet(config, "encoding")
  if encoding.kind != vkNone:
    writeFile(filename, convert(display(value), display(encoding), "UTF-8"))
    return noneValue()
  let contentType = metaGet(config, "content-type")
  let media = if contentType.kind != vkNone: display(contentType) else: display(metaGet(config, "content_type"))
  let suffix = case media
    of "application/json": ".json"
    of "application/yaml", "application/x-yaml", "text/yaml": ".yaml"
    of "application/toml": ".toml"
    else: filename.splitFile.ext.toLowerAscii()
  let text = case suffix
    of ".json": serializeValue("json", value)
    of ".yaml", ".yml": serializeValue("yaml", value)
    of ".toml": serializeValue("toml", value)
    of ".slip": formatSource(value) & "\n"
    else: display(value)
  writeFile(filename, text)
  noneValue()

proc delete*(resources: Resources; target: SlipValue; scope: ScopeRef;
             options = noneValue()): SlipValue =
  let handle = resources.resource(target, scope)
  let config = configuration(handle, options).dictVal
  let locator = scopeGet(handle.scopeVal, "locator").strVal
  if not locator.startsWith("file://"): return resources.request(HttpDelete, locator, config)
  let filename = resources.path(locator, scope)
  if dirExists(filename): raise newException(ValueError, "Cannot delete a directory as a file: " & filename)
  removeFile(filename)
  noneValue()

proc post*(resources: Resources; target, value: SlipValue; scope: ScopeRef;
           options = noneValue()): SlipValue =
  let handle = resources.resource(target, scope)
  let locator = scopeGet(handle.scopeVal, "locator").strVal
  if locator.startsWith("file://"): raise newException(ValueError, "POST requires an HTTP resource")
  resources.request(HttpPost, locator, configuration(handle, options).dictVal, value)

proc importModule*(resources: Resources; target: SlipValue; scope: ScopeRef): SlipValue =
  resources.checkOpen()
  var code: CodeRef
  var filename, key: string
  var handle: SlipValue
  if target.kind == vkCode:
    code = target.codeVal
    filename = code.sourcePath
    key = if filename.len > 0: filename else: "code:" & $cast[int](code)
  else:
    handle = resources.resource(target, scope)
    let locator = scopeGet(handle.scopeVal, "locator").strVal
    if locator.startsWith("file://"): filename = resources.path(locator, scope)
    key = if filename.len > 0: filename else: locator
  let ancestry = contextValue(scope, "imports")
  var imports: seq[SlipValue]
  if ancestry.kind == vkList: imports = ancestry.listVal.items
  for item in imports:
    if valueEqual(item, stringValue(key)): raise newException(ValueError, "circular import: " & key)
  if not resources.modules.hasKey(key):
    if code == nil:
      var loaded = resources.get(handle, scope)
      if filename.len == 0 and loaded.kind in {vkString, vkIString}:
        loaded = codeValue(parseCode(resources.parser, loaded.strVal,
          scopeGet(handle.scopeVal, "locator").strVal))
      if loaded.kind != vkCode: raise newException(SlipTypeError, "A module must contain SLIP Code")
      code = loaded.codeVal
    let exports = newScopeRef()
    let frame = newScopeRef(resources.root, scope)
    frame.bindings = exports.bindings
    imports.add(stringValue(key))
    dictSet(frame.meta, stringValue("imports"), listValue(imports))
    let sourcePath = if filename.len > 0: filename
                     elif handle.kind == vkScope: scopeGet(handle.scopeVal, "locator").strVal
                     else: "<module>"
    dictSet(frame.meta, stringValue("source_path"), stringValue(sourcePath))
    let inheritedDirectory = metaGet(scope.meta, "source_dir")
    let directory = if filename.len > 0 and "://" notin filename: filename.parentDir
                    elif inheritedDirectory.kind in {vkString, vkIString}: inheritedDirectory.strVal
                    else: resources.sourceDir
    dictSet(frame.meta, stringValue("source_dir"), stringValue(directory))
    try: discard execute(copyCode(code, false), frame)
    except ReturnSignal: discard
    resources.modules[key] = (code, exports)
  scopeValue(resources.modules[key].exports)

proc pollIO*(resources: Resources) =
  resources.checkOpen()
  if resources.worker != nil: resources.worker.pollIO()

proc submit*(resources: Resources; target: SlipValue; scope: ScopeRef;
             arguments = noneValue()): JobFuture =
  resources.checkOpen()
  if resources.worker == nil: raise newException(ValueError, "Background I/O is disabled (backgroundIO=false)")
  var operation = target
  if operation.kind in {vkString, vkIString}:
    operation = invoke(scopeGet(resources.root, "to-path"), [operation], scope)
  let args = if arguments.kind == vkNone: listValue() else: arguments
  if args.kind != vkList: raise newException(ValueError, "I/O arguments must be a list")
  if operation.kind == vkPath:
    let path = operation.pathVal
    if path.locator:
      if not resources.ownsHttpClient: raise newException(ValueError, "Background HTTP requires the Runner-owned async client")
      if path.keys.len != 1: raise newException(ValueError, "Background HTTP requires a locator without a query")
      let verb = case path.mode
        of pmGet: HttpGet
        of pmSet: HttpPut
        of pmPost: HttpPost
        of pmDelete: HttpDelete
        of pmPipe: raise newException(ValueError, "Expected a resource get/set/post/delete path")
      let count = ord(verb in {HttpPut, HttpPost})
      if args.listVal.items.len != count: raise newException(ValueError, "Background HTTP requires " & $count & " arguments")
      if not path.keys[0].name.startsWith("http://") and not path.keys[0].name.startsWith("https://"):
        raise newException(ValueError, "Background resources currently support HTTP only")
      let options = pathOptions(path, scope)
      let request = prepareHttp(verb, path.keys[0].name, options.dictVal,
        if count == 1: args.listVal.items[0] else: noneValue())
      return resources.worker.submitHttp(request)
    if path.mode != pmGet: raise newException(ValueError, "Expected a native async operation get-path")
    operation = dereference(getPath(path, scope), scope)
  resources.worker.submitNative(ioOperation(operation), jsonData(args))

proc close*(resources: Resources) =
  if resources.ownerThread != getThreadId(): raise newException(ValueError, "This operation belongs to the host thread")
  if resources.closed: return
  resources.closed = true
  if resources.worker != nil: resources.worker.close()
  if resources.ownsHttpClient and resources.httpClient != nil: resources.httpClient.close()

proc newResources*(root: ScopeRef; parser: SlipParser; httpClient: HttpClient = nil;
                   backgroundIO = true): Resources =
  result = Resources(root: root, parser: parser, httpClient: httpClient,
    ownsHttpClient: httpClient == nil, codeCache: newCodeCache(), ownerThread: getThreadId(), cookies: CookieStore())
  if backgroundIO: result.worker = newIOWorker()
  let resources = result
  scopeSet(root, "resource", nativeFunction("resource", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.resource(args[0], scope)))
  scopeSet(root, "get", nativeFunction("get", 1, 2,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.get(args[0], scope, if args.len > 1: args[1] else: noneValue())))
  scopeSet(root, "put", nativeFunction("put", 2, 3,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.put(args[0], args[1], scope, if args.len > 2: args[2] else: noneValue())))
  scopeSet(root, "del", nativeFunction("del", 1, 2,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.delete(args[0], scope, if args.len > 1: args[1] else: noneValue())))
  scopeSet(root, "post", nativeFunction("post", 2, 3,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.post(args[0], args[1], scope, if args.len > 2: args[2] else: noneValue())))
  scopeSet(root, "import", nativeFunction("import", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.importModule(args[0], scope)))
  scopeSet(root, "submit", nativeFunction("submit", 1, 2,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      opaqueValue(resources.submit(args[0], scope, if args.len > 1: args[1] else: noneValue()))))
  scopeSet(root, "job-done", nativeFunction("job-done", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.pollIO()
      if args[0].kind != vkOpaque or not (args[0].opaqueVal of JobFuture):
        raise newException(ValueError, "Expected an I/O Future")
      boolValue(JobFuture(args[0].opaqueVal).finished)))
  scopeSet(root, "job-result", nativeFunction("job-result", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      resources.pollIO()
      if args[0].kind != vkOpaque or not (args[0].opaqueVal of JobFuture):
        raise newException(ValueError, "Expected an I/O Future")
      jobResult(JobFuture(args[0].opaqueVal))))
