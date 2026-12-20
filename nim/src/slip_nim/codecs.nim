import std/[base64, json, sets, tables]
import yaml/[data, dom, dumping, hints, loading, native, stream]
import toml_serialization
import ./[core, text, value]

proc formatName*(value: SlipValue): string =
  if value.kind in {vkString, vkIString}: return value.strVal
  if value.kind == vkPath and value.pathVal.mode == pmGet and
      value.pathVal.options == nil and value.pathVal.keys.len == 1 and
      value.pathVal.keys[0].kind == psName: return value.pathVal.keys[0].name

proc identity(value: SlipValue): pointer =
  case value.kind
  of vkList: cast[pointer](value.listVal)
  of vkDict: cast[pointer](value.dictVal)
  of vkScope: cast[pointer](value.scopeVal)
  else: nil

proc jsonData*(value: SlipValue): JsonNode =
  # This boundary rejects executable/opaque values; diagnostic toJson is distinct.
  var active: HashSet[pointer]
  proc convert(value: SlipValue): JsonNode =
    let address = identity(value)
    if address != nil:
      if address in active: raise newException(ValueError, "Circular data is not JSON serializable")
      active.incl(address)
    defer:
      if address != nil: active.excl(address)
    case value.kind
    of vkNone, vkBool, vkInt, vkFloat, vkString, vkIString: result = toJson(value)
    of vkList:
      result = newJArray()
      for item in value.listVal.items: result.add(convert(item))
    of vkScope:
      result = newJObject()
      for name, item in value.scopeVal.bindings: result[name] = convert(item)
    of vkDict:
      result = newJObject()
      for key, item in value.dictVal.entries:
        let name = case key.kind
          of dkString: key.strVal
          of dkInt: $key.intVal
          of dkFloat: $key.floatVal
          of dkBool: (if key.boolVal: "true" else: "false")
          of dkNone: "null"
          else: raise newException(ValueError, "Dictionary key is not JSON serializable")
        result[name] = convert(item)
    else: raise newException(ValueError, "Value is not JSON serializable: " & $value.kind)
  convert(value)

proc yamlData(value: SlipValue): YamlNode =
  var copies: Table[pointer, YamlNode]
  proc convert(value: SlipValue): YamlNode =
    let address = identity(value)
    if address != nil and copies.hasKey(address): return copies[address]
    case value.kind
    of vkNone: result = newYamlNode("null", yTagQuestionMark)
    of vkBool: result = newYamlNode($value.boolVal, yTagQuestionMark)
    of vkInt: result = newYamlNode($value.intVal, yTagQuestionMark)
    of vkFloat:
      # Native representation handles infinities, NaN and negative zero.
      var events = represent(value.floatVal)
      discard events.next()
      discard events.next()
      result = newYamlNode(events.next().scalarContent, yTagFloat)
    of vkString, vkIString:
      result = newYamlNode(value.strVal,
        if guessType(value.strVal) == yTypeUnknown: yTagQuestionMark else: yTagString)
    of vkBytes: result = newYamlNode(base64.encode(value.strVal), yTagBinary)
    of vkList:
      result = newYamlNode(newSeq[YamlNode](), yTagQuestionMark)
      copies[address] = result
      for item in value.listVal.items: result.elems.add(convert(item))
    of vkDict, vkScope:
      result = newYamlNode(newSeq[(YamlNode, YamlNode)](), yTagQuestionMark)
      copies[address] = result
      if value.kind == vkDict:
        for key, item in value.dictVal.entries:
          if key.kind == dkRef: raise newException(ValueError, "Reference key is not YAML serializable")
          result[convert(keyValue(key))] = convert(item)
      else:
        for name, item in value.scopeVal.bindings:
          result[convert(stringValue(name))] = convert(item)
    else: raise newException(ValueError, "Value is not YAML serializable: " & $value.kind)
  convert(value)

proc yamlScalar[T](node: YamlNode; target: typedesc[T]): T =
  # Delegate scalar construction to NimYAML; do not reimplement its grammar.
  let input = newBufferYamlStream()
  input.put(scalarEvent(node.content, node.tag))
  var context = ConstructionContext(input: input)
  context.constructObject(result)

proc decodeYaml*(text: string): SlipValue =
  var root: YamlNode
  load(text, root)
  var copies: Table[pointer, SlipValue]
  proc convert(node: YamlNode): SlipValue =
    if node.isNil: raise newException(ValueError, "YAML decoder returned an invalid alias")
    let address = cast[pointer](node)
    if copies.hasKey(address): return copies[address]
    case node.kind
    of ySequence:
      if node.tag notin [yTagQuestionMark, yTagSequence]:
        raise newException(ValueError, "Unsupported YAML sequence tag: " & $node.tag)
      result = listValue()
      copies[address] = result
      for item in node.elems: result.listVal.items.add(convert(item))
    of yMapping:
      if node.tag notin [yTagQuestionMark, yTagMapping]:
        raise newException(ValueError, "Unsupported YAML mapping tag: " & $node.tag)
      result = dictValue()
      copies[address] = result
      for key, item in node.fields:
        if key.kind != yScalar: raise newException(ValueError, "YAML mapping keys must be scalars")
        dictSet(result.dictVal, convert(key), convert(item))
    of yScalar:
      let hint = case node.tag
        of yTagQuestionMark: guessType(node.content)
        of yTagString, yTagExclamationMark, yTagTimestamp: yTypeUnknown
        of yTagInteger: yTypeInteger
        of yTagFloat: yTypeFloat
        of yTagBoolean: (if yamlScalar(node, bool): yTypeBoolTrue else: yTypeBoolFalse)
        of yTagNull: yTypeNull
        of yTagBinary: return bytesValue(base64.decode(node.content))
        else: raise newException(ValueError, "Unsupported YAML scalar tag: " & $node.tag)
      result = case hint
        of yTypeInteger: intValue(yamlScalar(node, int64).int)
        of yTypeFloat, yTypeFloatInf, yTypeFloatNaN: floatValue(yamlScalar(node, float))
        of yTypeBoolTrue: boolValue(true)
        of yTypeBoolFalse: boolValue(false)
        of yTypeNull: noneValue()
        of yTypeUnknown, yTypeTimestamp: stringValue(node.content)
  convert(root)

proc tomlData(value: SlipValue; root = false): TomlValueRef =
  case value.kind
  of vkInt: result = TomlValueRef(kind: TomlKind.Int, intVal: value.intVal.int64)
  of vkFloat: result = TomlValueRef(kind: TomlKind.Float, floatVal: value.floatVal)
  of vkBool: result = TomlValueRef(kind: TomlKind.Bool, boolVal: value.boolVal)
  of vkString, vkIString: result = TomlValueRef(kind: TomlKind.String, stringVal: value.strVal)
  of vkList:
    result = TomlValueRef(kind: TomlKind.Array)
    for item in value.listVal.items: result.arrayVal.add(tomlData(item))
  of vkDict, vkScope:
    result = if root: TomlValueRef(kind: TomlKind.Table, tableVal: TomlTableRef())
             else: TomlValueRef(kind: TomlKind.InlineTable, tableVal: TomlTableRef())
    if value.kind == vkDict:
      for key, item in value.dictVal.entries:
        if key.kind != dkString: raise newException(ValueError, "TOML keys must be strings")
        if item.kind != vkNone: result.tableVal[key.strVal] = tomlData(item)
    else:
      for name, item in value.scopeVal.bindings:
        if item.kind != vkNone: result.tableVal[name] = tomlData(item)
  else: raise newException(ValueError, "Value is not TOML serializable: " & $value.kind)

proc fromToml(value: TomlValueRef): SlipValue =
  case value.kind
  of TomlKind.Int: result = intValue(value.intVal.int)
  of TomlKind.Float: result = floatValue(value.floatVal)
  of TomlKind.Bool: result = boolValue(value.boolVal)
  of TomlKind.String: result = stringValue(value.stringVal)
  of TomlKind.DateTime: result = stringValue($value.dateTime)
  of TomlKind.Array:
    result = listValue()
    for item in value.arrayVal: result.listVal.items.add(fromToml(item))
  of TomlKind.Table, TomlKind.InlineTable:
    result = dictValue()
    for name, item in value.tableVal: dictSet(result.dictVal, stringValue(name), fromToml(item))
  of TomlKind.Tables:
    result = listValue()
    for item in value.tablesVal:
      result.listVal.items.add(fromToml(TomlValueRef(kind: TomlKind.Table, tableVal: item)))

proc decodeStructured*(format, text: string): SlipValue =
  case format
  of "json": fromJson(parseJson(text))
  of "yaml": decodeYaml(text)
  of "toml": fromToml(Toml.decode(text, TomlValueRef))
  else: raise newException(ValueError, "Unsupported serialization format: " & format)

proc serializeValue*(format: string; value: SlipValue): string =
  case format
  of "json": jsonData(value).pretty(2)
  of "yaml":
    var dumper = blockOnlyDumper()
    dumper.serialization.tagStyle = tsAll
    dumper.dump(yamlData(value))
  of "toml":
    if value.kind notin {vkDict, vkScope}: raise newException(ValueError, "TOML requires a mapping")
    Toml.encode(tomlData(value, true))
  else: raise newException(ValueError, "Unsupported serialization format: " & format)

proc installCodecs*(scope: ScopeRef) =
  scopeSet(scope, "to", nativeFunction("to", 2, 2,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      stringValue(serializeValue(formatName(args[0]), args[1]))))
  scopeSet(scope, "from", nativeFunction("from", 2, 2,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      let format = formatName(args[0])
      if format notin ["json", "yaml", "toml"]:
        raise newException(ValueError, "Unsupported serialization format: " & format)
      let text = if args[1].kind == vkBytes: decodeBytes(args[1].strVal) else: display(args[1])
      try: return decodeStructured(format, text)
      except CatchableError: discard # Public decoding is explicitly best-effort.
      if format == "json":
        try: return decodeYaml(text)
        except CatchableError: discard
      stringValue(text)))
