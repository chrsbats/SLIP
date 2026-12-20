import std/[httpclient, json, os]
import ./[ast, cache, core, host, library, parser, resources, value]
import ./jobs

export core
export resources

const rootSource = staticRead(
  currentSourcePath().parentDir.parentDir.parentDir.parentDir / "slip" / "root.slip")

type
  ExecutionResult* = object
    status*: string
    value*, error*, errorToken*: SlipValue
    sideEffects*: seq[SlipValue]
  Evaluator* = ref object
    root*: ScopeRef
    scope*: ScopeRef
    parser*: SlipParser
    library*: CodeRef
    loaded: bool
    resources*: Resources
    ownerThread: int

proc standardLibrary(parser: SlipParser): CodeRef =
  if not parser.isLoaded:
    return newCodeCache().loadSource("<stdlib>", rootSource, parser)
  # The cached graph is unbound and private. Even the first session gets
  # its own editable rows, signatures and paths.
  var saved {.threadvar.}: tuple[pipeline, directory: string, code: CodeRef]
  let pipeline = pipelineFingerprint(parser)
  let directory = cacheRoot()
  if saved.code == nil or saved.pipeline != pipeline or saved.directory != directory:
    saved = (pipeline, directory, newCodeCache().loadSource("<stdlib>", rootSource, parser))
  copyCode(saved.code, false)

proc newEvaluator*(parser = defaultParser(); httpClient: HttpClient = nil;
                   hostData = noneValue(); backgroundIO = true): Evaluator =
  let root = libraryScope(parser)
  result = Evaluator(root: root, scope: newScopeRef(root), parser: parser, ownerThread: getThreadId())
  installHost(root, hostData)
  result.library = standardLibrary(parser)
  result.resources = newResources(root, parser, httpClient, backgroundIO)

proc close*(evaluator: Evaluator) = evaluator.resources.close()

proc effects*(evaluator: Evaluator): seq[SlipValue] = evaluator.scope.effects.items

proc checkOpen*(evaluator: Evaluator) =
  if getThreadId() != evaluator.ownerThread:
    raise newException(ValueError, "Local SLIP execution must stay on its owning host thread")
  if evaluator.resources.closed: raise newException(ValueError, "Evaluator is closed")

proc initialize*(evaluator: Evaluator) =
  evaluator.checkOpen()
  if not evaluator.loaded:
    discard execute(evaluator.library, evaluator.root)
    evaluator.loaded = true

proc pollIO*(evaluator: Evaluator) =
  evaluator.checkOpen()
  evaluator.resources.pollIO()

proc submit*(evaluator: Evaluator; operation: SlipValue;
             arguments = noneValue()): JobFuture =
  evaluator.checkOpen()
  evaluator.resources.submit(operation, evaluator.scope, arguments)

proc submit*(evaluator: Evaluator; operation: string;
             arguments = noneValue()): JobFuture =
  evaluator.submit(stringValue(operation), arguments)

proc submit*(evaluator: Evaluator; operation: IOOperation;
             arguments: JsonNode = newJArray()): JobFuture =
  evaluator.submit(ioFunction(operation), fromJson(arguments))

proc errorMessage*(execution: ExecutionResult): string =
  if execution.error.kind == vkDict: metaGet(execution.error.dictVal, "message").strVal else: ""

proc runOperation*(evaluator: Evaluator;
                   operation: proc(frame: ScopeRef): SlipValue {.closure.};
                   sourcePath = ""): ExecutionResult =
  evaluator.checkOpen()
  let frame = newScopeRef(evaluator.root)
  frame.bindings = evaluator.scope.bindings
  frame.effects = EffectsRef()
  evaluator.scope.effects = frame.effects
  let directory = if sourcePath.len > 0: resolvedFile(sourcePath).parentDir
                  elif evaluator.resources.sourceDir.len > 0: evaluator.resources.sourceDir
                  else: getCurrentDir()
  dictSet(frame.meta, stringValue("source_dir"), stringValue(directory))
  dictSet(frame.meta, stringValue("source_path"), stringValue(if sourcePath.len > 0: sourcePath else: "<script>"))
  result.status = "ok"
  try:
    evaluator.initialize()
    result.value = operation(frame)
  except ReturnSignal as signal: result.value = signal.value
  except CatchableError, OverflowDefect:
    let failure = getCurrentException()
    result.status = "err"
    result.error = failureValue(failure)
    if not (failure of SlipFailure):
      let message = stringValue(formatError(failure))
      dictSet(result.error.dictVal, stringValue("message"), message)
      let effect = dictValue()
      dictSet(effect.dictVal, stringValue("topics"), listValue(@[stringValue("stderr")]))
      dictSet(effect.dictVal, stringValue("message"), message)
      frame.effects.items.add(effect)
    let trace = sourceTrace(failure)
    if trace.len > 0: result.errorToken = locationValue(trace[0])
    elif failure of ParseError: result.errorToken = locationValue(cast[ref ParseError](failure).location)
  result.sideEffects = frame.effects.items

proc handleScript*(evaluator: Evaluator; source: string; sourcePath = ""): ExecutionResult =
  evaluator.runOperation(proc(frame: ScopeRef): SlipValue =
    execute(parseCode(evaluator.parser, source, sourcePath), frame), sourcePath)

proc handleFile*(evaluator: Evaluator; filename: string): ExecutionResult =
  let path = resolvedFile(filename)
  evaluator.runOperation(proc(frame: ScopeRef): SlipValue =
    execute(evaluator.resources.codeCache.loadCode(path, evaluator.parser), frame), path)

proc runCode*(evaluator: Evaluator; code: CodeRef): SlipValue =
  evaluator.initialize()
  try: execute(code, evaluator.scope)
  except ReturnSignal as signal: signal.value

proc run*(evaluator: Evaluator; source: string): SlipValue =
  evaluator.checkOpen()
  evaluator.runCode(parseCode(evaluator.parser, source))
