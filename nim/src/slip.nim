import std/[os, strutils, terminal]
when defined(posix): import std/posix
import slip_nim/[ast, eval, value]

proc printEffects(runtime: Evaluator; first: int) =
  for i in first ..< runtime.effects.len:
    let effect = runtime.effects[i]
    let topics = dictGet(effect.dictVal, stringValue("topics"))
    let message = display(dictGet(effect.dictVal, stringValue("message")))
    for topic in topics.listVal.items:
      if topic.kind in {vkString, vkIString}:
        if topic.strVal == "stdout": stdout.writeLine(message)
        if topic.strVal == "stderr": stderr.writeLine(message)

proc evaluateInput(runtime: Evaluator; source: string; sourcePath = ""): bool =
  let first = runtime.effects.len
  try:
    let value = runtime.runCode(parseCode(runtime.parser, source, sourcePath))
    printEffects(runtime, first)
    if value.kind != vkNone: stdout.writeLine(display(value))
    result = true
  except CatchableError as failure:
    printEffects(runtime, first)
    stderr.writeLine("slip: " & formatError(failure))
  except OverflowDefect:
    printEffects(runtime, first)
    stderr.writeLine("slip: " & getCurrentExceptionMsg())
  finally:
    runtime.scope.effects.items.setLen(0)

when defined(posix):
  var interrupted {.volatile.}: cint
  proc stopInput(signal: cint) {.noconv.} =
    if interrupted == 0:
      interrupted = 1
      discard posix.close(STDIN_FILENO)

proc repl(): int =
  let runtime = newEvaluator()
  defer:
    runtime.close()
    when defined(slipTestCli):
      doAssert runtime.resources.closed and runtime.resources.worker.closed
      writeFile(getEnv("SLIP_CLOSED"), "closed")
  when defined(posix):
    # Let interrupted input unwind through ordinary resource cleanup.
    var handler: Sigaction
    handler.sa_handler = stopInput
    discard sigemptyset(handler.sa_mask)
    discard sigaction(SIGINT, handler)
  let interactive = stdin.isatty()
  if interactive:
    stdout.writeLine("SLIP REPL")
    stdout.writeLine("Type 'exit' or press Ctrl+D to quit.")
  var line: string
  while true:
    if interactive:
      stdout.write(">> ")
      stdout.flushFile()
    when defined(posix):
      if interrupted != 0: break
    try:
      if not stdin.readLine(line): break
    except IOError:
      when defined(posix):
        if interrupted != 0: break
      raise
    line = line.strip()
    if line == "exit":
      break
    if line.len > 0:
      discard evaluateInput(runtime, line)
      stdout.flushFile()
      stderr.flushFile()
  if interactive:
    stdout.writeLine("Exiting.")
    stdout.flushFile()
  when defined(posix):
    if interrupted != 0: return 130

proc main(): int =
  let args = commandLineParams()
  if args.len == 1 and args[0] in ["--help", "-h"]:
    stdout.writeLine("usage: slip [FILE|-]")
    stdout.writeLine("Run a SLIP file, or enter a REPL when no file is given.")
    return 0
  if args.len > 1 or (args.len == 1 and args[0].startsWith("-") and args[0] != "-"):
    stderr.writeLine("usage: slip [FILE|-]")
    return 2
  if args.len == 0: return repl()
  let source = if args[0] == "-": stdin.readAll() else: readFile(args[0])
  let runtime = newEvaluator()
  defer: runtime.close()
  if args[0] != "-": runtime.resources.sourceDir = absolutePath(args[0]).parentDir
  if evaluateInput(runtime, source, if args[0] == "-": "" else: absolutePath(args[0])): 0 else: 1

when isMainModule:
  setControlCHook(proc() {.noconv.} =
    # Signal handlers must not allocate or run ordinary cleanup callbacks.
    when defined(posix): exitnow(130)
    else: quit(130))
  try:
    let status = main()
    when defined(posix):
      if status == 130: exitnow(130)
    quit(status)
  except CatchableError:
    stderr.writeLine("slip: " & getCurrentExceptionMsg())
    quit(1)
