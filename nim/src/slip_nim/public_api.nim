import std/[algorithm, json, math, os, strutils, tables]
import ./[ast, codecs, core, eval, value]

type PublicModule* = ref object
  runner*: Evaluator
  exports*: ScopeRef
  publicExports*: OrderedTable[string, SlipValue]

proc publicNames*(module: PublicModule): seq[string] =
  for name in module.publicExports.keys: result.add(name)
  result.sort()

proc jsonType(annotation: SlipValue): JsonNode =
  if annotation.kind == vkNone: return %*{"type": "null"}
  if annotation.kind == vkSig and annotation.sigVal.logic in ["or", "and"]:
    let parts = newJArray()
    for item in annotation.sigVal.types:
      let description = jsonType(item)
      if description == nil: return nil
      parts.add(description)
    result = newJObject()
    result[if annotation.sigVal.logic == "or": "anyOf" else: "allOf"] = parts
    return
  if annotation.kind != vkPath: return nil
  let name = formatName(annotation)
  let kind = case name
    of "int": "integer"
    of "float", "number": "number"
    of "string", "i-string", "id": "string"
    of "boolean", "bool": "boolean"
    of "none": "null"
    of "list": "array"
    of "dict": "object"
    else: return nil
  result = %*{"type": kind}
  if name == "id": result["pattern"] = %"^id:.+"

proc form(methodRef: FunctionRef; hostParameters: openArray[string]): JsonNode =
    let properties = newJObject()
    let required = newJArray()
    for parameter in methodRef.sig.params:
      if parameter.name in hostParameters: continue
      let description = if parameter.typed: jsonType(parameter.annotation) else: %*{"type": "string"}
      if description == nil: return nil
      properties[parameter.name] = description
      required.add(%parameter.name)
    if methodRef.sig.rest.len > 0 and methodRef.sig.rest notin hostParameters:
      properties[methodRef.sig.rest] = %*{"type": "array"}
    result = %*{"type": "object", "required": required,
      "properties": properties, "additionalProperties": false}

proc forms(function: SlipValue; hostParameters: openArray[string]): seq[JsonNode] =
  for methodRef in function.funcVal.methods:
    let description = form(methodRef, hostParameters)
    if description != nil and description notin result: result.add(description)

proc jsonSchema*(module: PublicModule; hostParameters: openArray[string] = []): JsonNode =
  let branches = newJArray()
  for name in module.publicNames():
    let descriptions = forms(module.publicExports[name], hostParameters)
    if descriptions.len == 0: raise newException(ValueError, "no JSON-compatible signatures: " & name)
    let arguments = if descriptions.len == 1: descriptions[0] else: %*{"anyOf": descriptions}
    branches.add(%*{"type": "object", "required": ["function", "arguments"],
      "properties": {"function": {"const": name}, "arguments": arguments},
      "additionalProperties": false})
  if branches.len > 0: %*{"anyOf": branches} else: %*{"not": {}}

proc commandsSchema*(module: PublicModule; hostParameters: openArray[string] = []): JsonNode =
  %*{"type": "array", "items": module.jsonSchema(hostParameters)}

proc matches(value, description: JsonNode): bool =
  # Only the small schema vocabulary generated from SLIP signatures is needed.
  if description.hasKey("anyOf"):
    for part in description["anyOf"]:
      if matches(value, part): return true
    return false
  if description.hasKey("allOf"):
    for part in description["allOf"]:
      if not matches(value, part): return false
    return true
  let accepted = case description["type"].getStr
    of "null": value.kind == JNull
    of "boolean": value.kind == JBool
    of "string": value.kind == JString
    of "number": value.kind in {JInt, JFloat}
    of "integer": value.kind == JInt or (value.kind == JFloat and value.getFloat == floor(value.getFloat))
    of "array": value.kind == JArray
    of "object": value.kind == JObject
    else: false
  if not accepted: return false
  if description.hasKey("pattern") and not (value.getStr.startsWith("id:") and value.getStr.len > 3): return false
  if description.hasKey("properties"):
    let properties = description["properties"]
    for name in description["required"]:
      if not value.hasKey(name.getStr): return false
    for name, item in value:
      if not properties.hasKey(name) or not matches(item, properties[name]): return false
  true

proc validateJsonCommand*(module: PublicModule; command: JsonNode;
                          hostParameters: openArray[string] = []) =
  if command.kind != JObject or command.len != 2 or not command.hasKey("function") or
      command["function"].kind != JString or not command.hasKey("arguments") or
      command["arguments"].kind != JObject:
    raise newException(ValueError, "invalid public command: expected function and arguments")
  let name = command["function"].getStr
  if not module.publicExports.hasKey(name): raise newException(ValueError, "invalid public command: " & name)
  for description in forms(module.publicExports[name], hostParameters):
    if matches(command["arguments"], description): return
  raise newException(ValueError, "invalid public command: arguments for " & name)

proc invokeCommand(module: PublicModule; command: JsonNode; hostArguments: SlipValue;
                   frame: ScopeRef): SlipValue =
  if hostArguments.kind notin {vkNone, vkDict}:
    raise newException(ValueError, "Host arguments must be a dict")
  var host: DictRef
  var hosts: seq[string]
  if hostArguments.kind == vkDict:
    host = hostArguments.dictVal
    for key in host.entries.keys: hosts.add(keyName(keyValue(key)))
  module.validateJsonCommand(command, hosts)
  let function = module.publicExports[command["function"].getStr]
  invokeNamed(function, @[], fromJson(command["arguments"]).dictVal, frame, host)

proc runJsonCommand*(module: PublicModule; command: JsonNode;
                     hostArguments = noneValue()): ExecutionResult =
  module.runner.runOperation(proc(frame: ScopeRef): SlipValue =
    invokeCommand(module, command, hostArguments, frame))

proc runJsonCommand*(module: PublicModule; command: string;
                     hostArguments = noneValue()): ExecutionResult =
  module.runner.runOperation(proc(frame: ScopeRef): SlipValue =
    var parsed: JsonNode
    try: parsed = parseJson(command)
    except ValueError as error: raise newException(ValueError, "invalid command JSON: " & error.msg)
    invokeCommand(module, parsed, hostArguments, frame))

proc runJsonCommands*(module: PublicModule; commands: JsonNode;
                      hostArguments = noneValue()): seq[ExecutionResult] =
  if commands.kind != JArray: raise newException(ValueError, "Commands must be an array")
  for command in commands: result.add(module.runJsonCommand(command, hostArguments))

proc runJsonCommands*(module: PublicModule; commands: string;
                      hostArguments = noneValue()): seq[ExecutionResult] =
  module.runJsonCommands(parseJson(commands), hostArguments)

proc literal(value: SlipValue): SlipValue =
  case value.kind
  of vkNone, vkBool, vkInt, vkFloat, vkString, vkIString: result = value
  of vkListForm:
    if value.codeVal.streamType.len > 0: raise newException(ValueError, "Public source calls require literals")
    result = listValue()
    for row in value.codeVal.nodes:
      if row.items.len != 1: raise newException(ValueError, "Public source calls require literals")
      result.listVal.items.add(literal(row.items[0]))
  of vkDictForm:
    result = dictValue()
    for row in value.codeVal.nodes:
      if row.items.len != 2 or row.items[0].kind != vkPath:
        raise newException(ValueError, "Public source calls require literal mappings")
      let path = row.items[0].pathVal
      if path.locator or path.mode != pmSet or path.options != nil or path.keys.len != 1 or path.keys[0].kind != psName:
        raise newException(ValueError, "Public source calls require literal mappings")
      dictSet(result.dictVal, stringValue(path.keys[0].name), literal(row.items[1]))
  else: raise newException(ValueError, "Public source calls require literals")

proc jsonCommandFromSource*(module: PublicModule; source: string;
                            hostParameters: openArray[string] = []): JsonNode =
  module.runner.checkOpen()
  let code = parseCode(module.runner.parser, source)
  if code.nodes.len != 1 or code.nodes[0].items.len == 0: raise newException(ValueError, "Expected one expression")
  let row = code.nodes[0].items
  let head = row[0]
  if head.kind != vkPath or head.pathVal.quoted or head.pathVal.locator or
      head.pathVal.mode != pmGet or head.pathVal.keys.len != 1 or head.pathVal.keys[0].kind != psName or
      not module.publicExports.hasKey(head.pathVal.keys[0].name):
    raise newException(ValueError, "unknown public command")
  var values: seq[SlipValue]
  for i in 1 ..< row.len: values.add(literal(row[i]))
  let name = head.pathVal.keys[0].name
  for methodRef in module.publicExports[name].funcVal.methods:
    var parameters: seq[SigParam]
    for parameter in methodRef.sig.params:
      if parameter.name notin hostParameters: parameters.add(parameter)
    if values.len < parameters.len or (methodRef.sig.rest.len == 0 and values.len != parameters.len): continue
    let arguments = newJObject()
    for i, parameter in parameters: arguments[parameter.name] = jsonData(values[i])
    if methodRef.sig.rest.len > 0 and methodRef.sig.rest notin hostParameters:
      arguments[methodRef.sig.rest] = jsonData(listValue(values[parameters.len .. ^1]))
    let description = form(methodRef, hostParameters)
    if description != nil and matches(arguments, description):
      return %*{"function": name, "arguments": arguments}
  raise newException(ValueError, "No matching public call with literal arguments")

proc importPublicModule*(runner: Evaluator; target: SlipValue): PublicModule =
  runner.initialize()
  let frame = newScopeRef(runner.root)
  frame.bindings = runner.scope.bindings
  frame.effects = EffectsRef()
  runner.scope.effects = frame.effects
  dictSet(frame.meta, stringValue("source_dir"), stringValue(
    if runner.resources.sourceDir.len > 0: runner.resources.sourceDir else: getCurrentDir()))
  let exports = runner.resources.importModule(target, frame).scopeVal
  result = PublicModule(runner: runner, exports: exports)
  for name in exports.parent.bindings.keys:
    let value = scopeGet(exports, name)
    if value.kind == vkFunction and isTruthy(metaGet(value.funcVal.meta, "public")):
      result.publicExports[name] = value

proc importPublicModule*(runner: Evaluator; locator: string): PublicModule =
  runner.importPublicModule(stringValue(locator))
