import std/os
import slip_nim/[cache, parser, value]

let root = getAppDir()
let args = commandLineParams()
let syntax = if getEnv("NO_PARSER") == "1": SlipParser(repoRoot: root)
             else: loadSlipParser(root)
let store = newCodeCache()
if getEnv("WAIT_FOR_START") == "1":
  stdout.writeLine("ready")
  stdout.flushFile()
  doAssert stdin.readLine() == "start"
let code = store.loadCode(args[0], syntax)
doAssert code.sourcePath == absolutePath(args[0]) and code.prepared == nil
stdout.writeLine(store.parses)
