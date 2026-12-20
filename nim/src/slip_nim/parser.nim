import std/[json, os, parseutils, sha1]
import koine
import ./value

type
  SlipGrammar* = enum
    sgMain, sgPath, sgSig

  SlipParser* = object
    repoRoot*: string
    fingerprint: string
    parser: Parser

proc grammarName*(grammar: SlipGrammar): string =
  case grammar
  of sgMain: "slip_grammar"
  of sgPath: "slip_path"
  of sgSig: "slip_sig"

proc grammarPath*(repoRoot: string; grammar: SlipGrammar): string =
  repoRoot / "grammar" / (grammarName(grammar) & ".yaml")

const directory = currentSourcePath().parentDir
const pipelineSource = staticRead(directory / "value.nim") &
  staticRead(directory / "ast.nim") & staticRead(directory / "text.nim") &
  staticRead(directory / "core.nim") & staticRead(currentSourcePath()) &
  staticRead(directory / "cache.nim") & NimVersion & hostOS & hostCPU
const defaultKoine = directory.parentDir.parentDir.parentDir.parentDir / "koine/nim"

proc grammarDigest(root: string; grammar: SlipGrammar; placeholder: bool): string =
  result = $grammar & $placeholder
  for part in SlipGrammar:
    if not placeholder or part == grammar:
      result.add($secureHash(readFile(grammarPath(root, part))))

proc fingerprint(inputs: string): string =
  var runtime {.threadvar.}: string
  if runtime.len > 0: return $secureHash(runtime & inputs)
  let library = when defined(windows): "koine.dll"
                elif defined(macosx): "libkoine.dylib" else: "libkoine.so"
  let bundled = getAppDir() / library
  let native = if fileExists(bundled): bundled
               else: getEnv("KOINE_NIM_PATH", defaultKoine) / "koine" / library
  runtime = $secureHash(pipelineSource & $secureHash(readFile(native)))
  $secureHash(runtime & inputs)

proc pipelineFingerprint*(parser: SlipParser): string =
  if parser.parser != nil: parser.fingerprint
  else: fingerprint(grammarDigest(parser.repoRoot, sgMain, false))

proc loadSlipParser*(
    repoRoot = getAppDir(); grammar = sgMain; placeholder = false
): SlipParser =
  let path = grammarPath(repoRoot, grammar)
  if not fileExists(path):
    raise newException(IOError, "SLIP grammar not found: " & path)
  let inputs = grammarDigest(repoRoot, grammar, placeholder)
  result = SlipParser(repoRoot: repoRoot, fingerprint: fingerprint(inputs))
  result.parser =
    if placeholder: placeholderParserFromFile(path)
    else: parserFromFile(path)
  if inputs != grammarDigest(repoRoot, grammar, placeholder):
    raise newException(IOError, "SLIP grammar changed during parser load: " & path)

proc isLoaded*(parser: SlipParser): bool =
  not parser.parser.isNil

proc defaultParser*(): SlipParser =
  var parser {.threadvar.}: SlipParser
  if not parser.isLoaded: parser = loadSlipParser()
  parser

proc parseResult*(
    parser: SlipParser; source: string; startRule = ""
): JsonNode =
  ## Parse and return Koine's complete status envelope.
  parser.parser.parse(source, startRule)

proc parseAst*(parser: SlipParser; source: string; startRule = ""): JsonNode =
  ## Parse source and return only the AST, raising on a syntax error.
  result = parser.parseResult(source, startRule)
  if result["status"].getStr != "success":
    let message = "ParseError: " & result["message"].getStr
    var error = newException(ParseError, message)
    for i, character in message:
      if character != 'L': continue
      var line, column: int
      let count = parseInt(message, line, i + 1)
      let start = i + count + 1
      if count > 0 and start + 2 < message.len and message[start .. start + 1] == ":C" and
          parseInt(message, column, start + 2) > 0:
        error.location = SourceLocation(line: line, column: column)
        break
    raise error
  result = result["ast"]
