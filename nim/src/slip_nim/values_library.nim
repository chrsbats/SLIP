import std/[math, random, strutils, tables]
import ./[core, text, value]

proc number(value: SlipValue): float =
  case value.kind
  of vkInt: value.intVal.float
  of vkFloat: value.floatVal
  else: raise newException(ValueError, "Expected a number")

proc integer(value: SlipValue): int =
  case value.kind
  of vkInt: value.intVal
  of vkBool: ord(value.boolVal)
  of vkString, vkIString: parseInt(value.strVal.strip())
  of vkFloat:
    if value.floatVal.classify in {fcNan, fcInf, fcNegInf} or
        value.floatVal < low(int).float or value.floatVal >= high(int).float:
      raise newException(ValueError, "Integer conversion out of native range")
    value.floatVal.int
  else: raise newException(ValueError, "Cannot convert value to integer")

proc textValue(value: SlipValue): string =
  case value.kind
  of vkString, vkIString: value.strVal
  of vkBytes: decodeBytes(value.strVal)
  else: raise newException(ValueError, "Expected text")

proc cloneData*(value: SlipValue): SlipValue =
  var copies: Table[pointer, SlipValue]
  proc clone(value: SlipValue): SlipValue =
    let identity = case value.kind
      of vkList: cast[pointer](value.listVal)
      of vkDict: cast[pointer](value.dictVal)
      of vkScope: cast[pointer](value.scopeVal)
      else: nil
    if identity != nil and copies.hasKey(identity): return copies[identity]
    case value.kind
    of vkList:
      result = listValue(newSeqOfCap[SlipValue](value.listVal.items.len))
      copies[identity] = result
      for item in value.listVal.items: result.listVal.items.add(clone(item))
    of vkDict:
      result = dictValue()
      copies[identity] = result
      for key, item in value.dictVal.entries: dictSet(result.dictVal, clone(keyValue(key)), clone(item))
    of vkScope:
      result = scopeValue()
      copies[identity] = result
      for name, item in value.scopeVal.bindings: bindLocal(result.scopeVal, name, clone(item))
      for key, item in value.scopeVal.meta.entries: dictSet(result.scopeVal.meta, keyValue(key), clone(item))
      dictSet(result.scopeVal.meta, stringValue("type-id"), intValue(cast[int](result.scopeVal)))
      if value.scopeVal.prototype != nil:
        result.scopeVal.prototype = clone(scopeRefValue(value.scopeVal.prototype)).scopeVal
      for item in value.scopeVal.effects.items: result.scopeVal.effects.items.add(clone(item))
    else: result = copySymbolic(value) # Native procedures/getters retain their identity.
  clone(value)

proc checkedMath(operation: proc(value: float): float; input: float): float =
  result = operation(input)
  if result.classify == fcNan and input.classify != fcNan:
    raise newException(ValueError, "Math domain error")
  if result.classify in {fcInf, fcNegInf} and input.classify notin {fcNan, fcInf, fcNegInf}:
    raise newException(ValueError, "Math range error")

proc floatingFunction(name: string; operation: proc(value: float): float): SlipValue =
  nativeFunction(name, 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      floatValue(checkedMath(operation, number(args[0]))))

proc integerFunction(name: string; operation: proc(value: float): float): SlipValue =
  nativeFunction(name, 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      intValue(integer(floatValue(checkedMath(operation, number(args[0]))))))

proc nativeClone(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  cloneData(args[0])
proc nativeAbs(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind == vkInt: intValue(abs(args[0].intVal))
  else: floatValue(abs(number(args[0])))
proc nativeInt(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  try: intValue(integer(args[0]))
  except ValueError: noneValue()
proc nativeFloat(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  try:
    floatValue(case args[0].kind
      of vkString, vkIString: parseFloat(args[0].strVal.strip())
      of vkBool: ord(args[0].boolVal).float
      else: number(args[0]))
  except ValueError: noneValue()
proc nativeRound(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let input = number(args[0])
  let digits = if args.len == 1: 0 else: integer(args[1])
  if digits > 308: return args[0]
  if digits < -308: return if args[0].kind == vkInt: intValue(0) else: floatValue(0)
  let scale = pow(10.0, digits.float)
  let scaled = input * scale
  if scaled.classify in {fcNan, fcInf, fcNegInf}:
    if args.len > 1: return args[0]
    raise newException(ValueError, "Cannot round non-finite number to integer")
  let lower = floor(scaled)
  let fraction = scaled - lower
  let rounded = if fraction < 0.5 or (fraction == 0.5 and lower mod 2.0 == 0): lower else: lower + 1
  let output = rounded / scale
  if args.len == 1 or args[0].kind == vkInt: intValue(integer(floatValue(output)))
  else: floatValue(output)
proc nativeJoin(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind == vkPath:
    let path = PathRef(quoted: true, locator: args[0].pathVal.locator)
    for value in args:
      if value.kind != vkPath: raise newException(ValueError, "Path join requires paths")
      path.keys.add(value.pathVal.keys)
    return SlipValue(kind: vkPath, pathVal: path)
  if args.len != 2 or args[0].kind != vkList:
    raise newException(ValueError, "String join requires a list and separator")
  var parts: seq[string]
  for value in args[0].listVal.items:
    let text = display(value)
    parts.add(if value.kind == vkList: text[1 .. ^1] else: text)
  stringValue(parts.join(textValue(args[1])))
proc nativeSplit(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let separator = textValue(args[1])
  if separator.len == 0: raise newException(ValueError, "Empty separator")
  result = listValue()
  for part in textValue(args[0]).split(separator): result.listVal.items.add(stringValue(part))
proc nativeFind(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let text = textValue(args[0])
  var start = if args.len == 3: integer(args[2]) else: 0
  if start < 0: start = max(0, text.len + start)
  if start > text.len: return noneValue()
  let found = text.find(textValue(args[1]), start)
  if found >= 0: intValue(found) else: noneValue()
proc nativeReplace(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind in {vkString, vkIString}:
    return stringValue(args[0].strVal.replace(textValue(args[1]), textValue(args[2])))
  if args[0].kind != vkList or args[1].kind != vkList or args[2].kind != vkList or
      args[1].listVal.items.len == 0 or args[2].listVal.items.len == 0:
    raise newException(ValueError, "Sequence replace requires lists and replacement values")
  result = cloneData(args[0])
  for item in result.listVal.items.mitems:
    if valueEqual(item, args[1].listVal.items[0]): item = args[2].listVal.items[0]
proc nativeIndent(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  var lines = textValue(args[0]).split('\n')
  let prefix = textValue(args[1])
  for line in lines.mitems:
    if line.strip().len > 0: line = prefix & line
  stringValue(lines.join("\n"))
proc nativeDedent(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  stringValue(dedentText(textValue(args[0])))
proc nativeList(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind != vkCode: raise newException(ValueError, "list expects Code")
  result = listValue()
  let prepared = bindCode(args[0].codeVal, scope).prepared
  for i in 0 ..< prepared.expressions.len:
    var working = stackFor(prepared, i)
    result.listVal.items.add(evaluate(working, scope))
proc nativeDict(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind != vkCode: raise newException(ValueError, "dict expects Code")
  let frame = newScopeRef(scope)
  discard execute(bindCode(args[0].codeVal, scope), frame)
  result = dictValue()
  for name, value in frame.bindings: dictSet(result.dictVal, stringValue(name), value)
proc nativeLoop(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind != vkCode: raise newException(ValueError, "loop expects Code")
  let body = bindCode(args[0].codeVal, scope)
  while true: discard execute(body, scope)

proc installValues*(scope: ScopeRef) =
  for entry in [("clone", 1, 1, nativeClone), ("abs", 1, 1, nativeAbs),
                ("to-int", 1, 1, nativeInt), ("to-float", 1, 1, nativeFloat),
                ("round", 1, 2, nativeRound), ("join", 1, high(int), nativeJoin),
                ("split", 2, 2, nativeSplit), ("find", 2, 3, nativeFind),
                ("replace", 3, 3, nativeReplace), ("indent", 2, 2, nativeIndent),
                ("dedent", 1, 1, nativeDedent), ("list", 1, 1, nativeList),
                ("dict", 1, 1, nativeDict), ("loop", 1, 1, nativeLoop)]:
    scopeSet(scope, entry[0], nativeFunction(entry[0], entry[1], entry[2], entry[3]))
  let floating: array[4, (string, proc(value: float): float)] =
    [("sqrt", sqrt), ("exp", exp), ("log", ln), ("log10", log10)]
  for entry in floating:
    scopeSet(scope, entry[0], floatingFunction(entry[0], entry[1]))
  let integral: array[3, (string, proc(value: float): float)] =
    [("floor", floor), ("ceil", ceil), ("trunc", trunc)]
  for entry in integral:
    scopeSet(scope, entry[0], integerFunction(entry[0], entry[1]))
  for entry in [("core-abs", "abs"), ("core-len", "len"), ("core-not", "not"),
                ("core-neq", "ne"), ("core-gte", "ge"), ("core-lte", "le"),
                ("str-join", "join"), ("str-replace", "replace")]:
    scopeSet(scope, entry[0], scopeGet(scope, entry[1]))
  var rng = initRand()
  scopeSet(scope, "seed-random", nativeFunction("seed-random", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      rng = initRand(integer(args[0]).int64)
      noneValue()))
  scopeSet(scope, "random", nativeFunction("random", 0, 0,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      floatValue(rng.rand(1.0))))
  scopeSet(scope, "random-int", nativeFunction("random-int", 2, 2,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      let first = integer(args[0])
      let last = integer(args[1])
      if first > last: raise newException(ValueError, "Empty random integer range")
      intValue(rng.rand(first .. last))))
