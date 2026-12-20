import std/[algorithm, math, strutils, tables, times]
import ./[ast, codecs, core, derived, parser, reflection, source, text, value, values_library]

proc requireKind(value: SlipValue; kind: ValueKind; name: string) =
  if value.kind != kind:
    raise newException(ValueError, name & " expects " & $kind)

proc number(v: SlipValue): float =
  case v.kind
  of vkInt: v.intVal.float
  of vkFloat: v.floatVal
  else: raise newException(SlipTypeError, "Expected a number")

proc nativeAdd(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let a = args[0]
  let b = args[1]
  if a.kind == vkInt and b.kind == vkInt: return intValue(a.intVal + b.intVal)
  if a.kind == vkBytes and b.kind == vkBytes: return bytesValue(a.strVal & b.strVal)
  if a.kind in {vkString, vkIString} and b.kind in {vkString, vkIString}:
    return stringValue(a.strVal & b.strVal)
  if a.kind == vkList:
    return listValue(if b.kind == vkList: a.listVal.items & b.listVal.items
                     else: a.listVal.items & b)
  floatValue(number(a) + number(b))

proc nativeSub(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind == vkInt and args[1].kind == vkInt:
    return intValue(args[0].intVal - args[1].intVal)
  floatValue(number(args[0]) - number(args[1]))
proc nativeMul(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind == vkInt and args[1].kind == vkInt:
    return intValue(args[0].intVal * args[1].intVal)
  floatValue(number(args[0]) * number(args[1]))
proc nativeDiv(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let divisor = number(args[1])
  if divisor == 0: raise newException(ZeroDivisionError, "Division by zero")
  floatValue(number(args[0]) / divisor)
proc nativePow(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind == vkInt and args[1].kind == vkInt and args[1].intVal >= 0:
    var value = 1
    var factor = args[0].intVal
    var exponent = args[1].intVal
    while exponent > 0:
      if (exponent and 1) != 0: value *= factor
      exponent = exponent shr 1
      if exponent > 0: factor *= factor
    return intValue(value)
  floatValue(pow(number(args[0]), number(args[1])))
proc nativeEq(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(valueEqual(args[0], args[1]))
proc nativeNe(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(not valueEqual(args[0], args[1]))
proc compare(a, b: SlipValue): int =
  if a.kind == vkInt and b.kind == vkInt: return cmp(a.intVal, b.intVal)
  if a.kind in {vkString, vkIString} and b.kind in {vkString, vkIString}:
    return cmp(a.strVal, b.strVal)
  cmp(number(a), number(b))
proc nativeLt(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(compare(args[0], args[1]) < 0)
proc nativeLe(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(compare(args[0], args[1]) <= 0)
proc nativeGt(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(compare(args[0], args[1]) > 0)
proc nativeGe(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(compare(args[0], args[1]) >= 0)

proc nativeAnd(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let first = if args.len > 0: args[0] else: argument(stack, scope)
  if args.len > 1: return if isTruthy(first): args[1] else: first
  if stack.len == 0 or isPiped(stack.peek): raise newException(ValueError, "and requires a right operand")
  if isTruthy(first): argument(stack, scope)
  else:
    discard stack.pop()
    first
proc nativeOr(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let first = if args.len > 0: args[0] else: argument(stack, scope)
  if args.len > 1: return if isTruthy(first): first else: args[1]
  if stack.len == 0 or isPiped(stack.peek): raise newException(ValueError, "or requires a right operand")
  if isTruthy(first):
    discard stack.pop()
    first
  else: argument(stack, scope)
proc nativeNot(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(not isTruthy(args[0]))

proc nativeIf(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args.len > 3: raise newException(ValueError, "if takes two or three arguments")
  let condition = if args.len > 0: args[0] else: argument(stack, scope)
  var branches: array[2, SlipValue]
  var count = 1
  let deferred = args.len <= 1
  if not deferred:
    branches[0] = args[1]
    if args.len == 3:
      branches[1] = args[2]
      count = 2
  else:
    if stack.len == 0 or isPiped(stack.peek): raise newException(ValueError, "if requires a branch")
    branches[0] = stack.pop()
    if stack.len > 0 and not isPiped(stack.peek):
      branches[1] = stack.pop()
      count = 2
  let accepted = if condition.kind == vkCode: execute(condition.codeVal, scope) else: condition
  let selected = if isTruthy(accepted): 0 else: 1
  if selected >= count: return noneValue()
  let value = if deferred: read(branches[selected], scope) else: branches[selected]
  if value.kind == vkCode: execute(value.codeVal, scope) else: value

proc nativeWhile(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkCode, "while condition")
  requireKind(args[1], vkCode, "while body")
  let condition = bindCode(args[0].codeVal, scope)
  let body = bindCode(args[1].codeVal, scope)
  while isTruthy(execute(condition, scope)): result = execute(body, scope)

proc parameterNames(sig: SigRef): seq[string] =
  result = newSeqOfCap[string](sig.params.len + ord(sig.rest.len > 0))
  for parameter in sig.params: result.add(parameter.name)
  if sig.rest.len > 0: result.add(sig.rest)

proc nativeForeach(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkSig, "foreach signature")
  requireKind(args[2], vkCode, "foreach body")
  let names = parameterNames(args[0].sigVal)
  let body = bindCode(args[2].codeVal, scope, names)
  let data = args[1]
  template firstSlot(entries: untyped): pointer =
    block:
      var slot: pointer
      for item in entries.mvalues:
        slot = addr item
        break
      slot
  template pairsOf(entries, convert: untyped) =
    let size = entries.len
    var first: pointer
    let marked = data.kind == vkDict and scopeMetadata(data) != nil
    for key, value in entries.mpairs:
      if first == nil: first = addr value
      let name = convert(key)
      if marked and name.reserved: continue
      if names.len notin {1, 2}:
        raise newException(SlipTypeError, "foreach destructuring requires matching lengths")
      bindLocal(scope, names[0], name)
      if names.len == 2: bindLocal(scope, names[1], value)
      discard execute(body, scope)
      if entries.len != size:
        raise newException(ValueError, "Mapping changed size during iteration")
      # OrderedTable.del rebuilds the table. Don't follow stale next indices
      # after a delete/insert pair, even when the final length is unchanged.
      if firstSlot(entries) != first: break
  case data.kind
  of vkList:
    var index = 0
    while index < data.listVal.items.len:
      let item = data.listVal.items[index]
      inc index
      if names.len == 1:
        bindLocal(scope, names[0], item)
      else:
        if item.kind != vkList or item.listVal.items.len != names.len:
          raise newException(SlipTypeError, "foreach destructuring requires matching lengths")
        for i, name in names: bindLocal(scope, name, item.listVal.items[i])
      discard execute(body, scope)
  of vkDict: pairsOf(data.dictVal.entries, keyValue)
  of vkScope: pairsOf(data.scopeVal.bindings, stringValue)
  else: raise newException(ValueError, "foreach expects a collection")

proc nativeFn(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind != vkSig or args[1].kind != vkCode:
    raise newException(ValueError, "fn requires a signature and Code")
  newMethod(args[0].sigVal, args[1].codeVal, scope)
proc nativeBind(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkCode, "core-bind Code")
  requireKind(args[1], vkScope, "core-bind scope")
  if args.len > 2: requireKind(args[2], vkSig, "core-bind signature")
  let names = if args.len > 2: parameterNames(args[2].sigVal) else: @[]
  codeValue(bindCode(args[0].codeVal, args[1].scopeVal, names))
proc nativeExecute(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkCode, "core-execute Code")
  requireKind(args[1], vkScope, "core-execute scope")
  execute(args[0].codeVal, args[1].scopeVal)
proc nativeCurrentScope(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let lexical = contextValue(scope, "lexical")
  if lexical.kind == vkScope: lexical else: scopeRefValue(scope)
proc nativeRunWith(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkCode, "run-with Code")
  let effects = scope.effects
  let lexical = nativeCurrentScope(@[], scope, stack)
  let frame = newScopeRef(scope, scope)
  frame.effects = effects
  case args[1].kind
  of vkDict: frame.target = args[1].dictVal
  of vkScope:
    frame.bindings = args[1].scopeVal.bindings
    frame.prototype = args[1].scopeVal.parent
  else: raise newException(ValueError, "run-with expects a mapping")
  dictSet(frame.meta, stringValue("lexical"), lexical)
  runIn(args[0].codeVal, scope, frame)
proc nativeRun(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkCode, "run Code")
  let frame = newScopeRef(rootScope(scope))
  frame.effects = scope.effects
  for name in ["source_dir", "imports"]:
    let key = stringValue(name)
    if dictHas(scope.meta, key): dictSet(frame.meta, key, contextValue(scope, name))
  runIn(args[0].codeVal, scope, frame)
proc nativeReturn(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args.len > 1: raise newException(ValueError, "return takes at most one value; wrap complex return expressions in parentheses")
  let value = if args.len == 1: args[0] elif stack.len > 0: argument(stack, scope) else: noneValue()
  if stack.len > 0: raise newException(ValueError, "return takes at most one value; wrap complex return expressions in parentheses")
  var signal = newException(ReturnSignal, "return")
  signal.value = value
  raise signal

proc nativeWrap(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[1], vkFunction, "wrap handler")
  result = functionValue(wrapperFunction(args[1].funcVal))
  if args.len == 3: requireKind(args[2], vkList, "wrap prefix")
  if args[0].kind != vkFunction: return
  let target = args[0].funcVal
  let methods = if target.sig == nil: target.methods else: @[target]
  if args.len == 2:
    result.funcVal.methods = methods
    return
  let bound = args[2].listVal.items
  # Reflected signatures never participate in invocation.
  for original in methods:
    let signature = copySymbolic(sigValue(original.sig)).sigVal
    let count = min(bound.len, signature.params.len)
    if count < bound.len and signature.rest.len == 0: continue
    var compatible = true
    for i in 0 ..< count:
      let p = signature.params[i]
      if p.typed and specificity(bound[i], p.annotation, original.definition) < 0:
        compatible = false
        break
    if not compatible: continue
    signature.params = signature.params[count .. ^1]
    signature.guard = nil
    let projected = FunctionRef()
    projected[] = original[]
    projected.sig = signature
    result.funcVal.methods.add(projected)

proc nativeCall(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  var named: DictRef
  var values: seq[SlipValue]
  if args.len == 2 and args[1].kind == vkDict:
    named = args[1].dictVal
  elif args.len > 1:
    requireKind(args[1], vkList, "call argument list")
    values = args[1].listVal.items
    if args.len == 3:
      requireKind(args[2], vkDict, "call named arguments")
      named = args[2].dictVal
  var target = if args[0].kind in {vkString, vkIString}:
      invoke(scopeGet(rootScope(scope), "to-path"), [args[0]], scope)
    else: args[0]
  let hasNames = named != nil and named.entries.len > 0
  if target.kind == vkPath:
    if hasNames and target.pathVal.mode != pmGet:
      raise newException(SlipTypeError, "Named arguments require a SLIP signature")
    if target.pathVal.mode in {pmSet, pmPost}:
      if values.len != 1: raise newException(SlipTypeError, "Set path requires one value")
      return putPath(target.pathVal, values[0], scope)
    if target.pathVal.mode == pmDelete:
      if values.len != 0: raise newException(ValueError, "Delete path takes no arguments")
      return deletePath(target.pathVal, scope)
    target = getPath(target.pathVal, scope)
  if hasNames: return invokeNamed(target, values, named, scope)
  invoke(target, values, scope)
proc nativeFunctionValue(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkPath, "core-function path")
  let value = getPath(args[0].pathVal, scope)
  if not isFunction(value): raise newException(ValueError, "Expected a callable path")
  value

proc nativeScope(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  markScope(if args.len == 0: dictValue() else: args[0])
proc nativeWith(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind notin {vkDict, vkScope}: raise newException(ValueError, "with expects a mapping")
  result = args[0]
  if args[1].kind == vkCode:
    discard nativeRunWith(@[args[1], result], scope, stack)
  else:
    requireKind(args[1], vkDict, "with configuration")
    for key, value in args[1].dictVal.entries:
      store(result, keyValue(key), value)
proc nativeCreate(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  result = markScope(dictValue())
  if args.len > 0 and args[0].kind != vkNone:
    if args[0].scopeMetadata == nil: raise newException(ValueError, "Expected a Scope parent")
    dictSet(result.scopeMetadata, stringValue("parent"), args[0])
  if args.len > 1: result = nativeWith(@[result, args[1]], scope, stack)
proc nativeInherit(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].scopeMetadata == nil or args[1].scopeMetadata == nil:
    raise newException(ValueError, "Expected a Scope")
  if scopeParent(args[0], scope).kind != vkNone: raise newException(ValueError, "Inheritance may only be set once")
  if specificity(args[1], args[0], scope) >= 0: raise newException(ValueError, "Cyclic prototype chain")
  let meta = memberValue(args[0], stringValue("meta"), scope)
  replaceValue(meta, stringValue("parent"), args[1])
  args[0]
proc nativeIsA(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(args[1].scopeMetadata != nil and specificity(args[0], args[1], scope) >= 0)
proc nativeTypeOf(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let name = case args[0].kind
    of vkNone: "none"
    of vkBool: "boolean"
    of vkInt: "int"
    of vkFloat: "float"
    of vkString, vkBytes: "string"
    of vkIString: "i-string"
    of vkList: "list"
    of vkDict: (if args[0].scopeMetadata == nil: "dict" else: "scope")
    of vkScope: "scope"
    of vkFunction, vkPipe: "function"
    of vkCode: "code"
    of vkSig: "sig"
    of vkPath: "path"
    of vkOpaque: "opaque"
    else: raise newException(ValueError, "No public type for prepared operation")
  pathValue(name)

proc contains(container, key: SlipValue; scope: ScopeRef): bool =
  case container.kind
  of vkOpaque:
    if container.opaqueVal of HostAccess:
      let host = HostAccess(container.opaqueVal)
      if host.contains != nil: return host.contains(key)
    raise newException(SlipTypeError, "Value is not iterable")
  of vkDict:
    let start = scopeParts(container)
    if start.meta == nil: return dictHas(container.dictVal, key)
    let name = scopeKey(key)
    not name.reserved and fieldOwner(start, name, scope).kind != vkNone
  of vkScope: scopeHas(container.scopeVal, keyName(key))
  of vkList:
    for item in container.listVal.items:
      if valueEqual(item, key): return true
    false
  of vkString, vkIString:
    if key.kind notin {vkString, vkIString}: raise newException(ValueError, "String membership expects text")
    key.strVal in container.strVal
  of vkBytes:
    if key.kind == vkInt:
      if key.intVal notin 0 .. 255: raise newException(ValueError, "Byte membership expects 0..255")
      char(key.intVal) in container.strVal
    elif key.kind == vkBytes: key.strVal in container.strVal
    else: raise newException(ValueError, "Byte membership expects bytes or an integer")
  of vkParameter:
    let name = keyName(key)
    name == "name" or (name == "type" and container.paramVal.typed)
  else: raise newException(SlipTypeError, "Value is not iterable")
proc nativeHas(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(contains(args[0], args[1], scope))
proc nativeContains(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  boolValue(contains(args[1], args[0], scope))
proc mappingLength(value: SlipValue): int =
  case value.kind
  of vkDict:
    result = value.dictVal.entries.len
    if value.scopeMetadata != nil:
      for name in ["meta", "__slip__"]:
        if dictHas(value.dictVal, stringValue(name)): dec result
  of vkScope: result = value.scopeVal.bindings.len
  else: raise newException(ValueError, "Expected a dict or scope")

proc nativeLen(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  intValue(case args[0].kind
    of vkList: args[0].listVal.items.len
    of vkDict, vkScope: mappingLength(args[0])
    of vkString, vkIString, vkBytes: args[0].strVal.len
    of vkCode: args[0].codeVal.symbols.rows.len
    else: raise newException(ValueError, "Value has no length"))

iterator mappingEntries(value: SlipValue): tuple[key, value: SlipValue] =
  case value.kind
  of vkDict:
    let marked = value.scopeMetadata != nil
    for key, item in value.dictVal.entries:
      let name = keyValue(key)
      if not marked or not name.reserved: yield (name, item)
  of vkScope:
    for key, item in value.scopeVal.bindings: yield (stringValue(key), item)
  else: raise newException(ValueError, "Expected a dict or scope")

proc nativeKeys(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  result = listValue(newSeqOfCap[SlipValue](mappingLength(args[0])))
  for key, value in mappingEntries(args[0]): result.listVal.items.add(key)
proc nativeValues(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  result = listValue(newSeqOfCap[SlipValue](mappingLength(args[0])))
  for key, value in mappingEntries(args[0]): result.listVal.items.add(value)
proc nativeItems(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  result = listValue(newSeqOfCap[SlipValue](mappingLength(args[0])))
  for key, value in mappingEntries(args[0]): result.listVal.items.add(listValue(@[key, value]))
proc nativeUpdate(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  result = args[0]
  if result.kind notin {vkDict, vkScope}: raise newException(ValueError, "update expects a dict or scope")
  if result.kind == vkDict and args[1].kind == vkDict:
    for key, value in args[1].dictVal.entries: result.dictVal.entries[key] = value
  else:
    for key, value in mappingEntries(args[1]): replaceValue(result, key, value)
proc nativeCopy(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  result = args[0]
  case result.kind
  of vkList: result = listValue(args[0].listVal.items)
  of vkDict:
    result = SlipValue(kind: vkDict, dictVal: DictRef(entries: args[0].dictVal.entries))
  of vkScope:
    let original = args[0].scopeVal
    result = scopeValue(original.parent)
    result.scopeVal.bindings[] = original.bindings[]
    for key, value in original.meta.entries: result.scopeVal.meta.entries[key] = value
    dictSet(result.scopeVal.meta, stringValue("type-id"), intValue(cast[int](result.scopeVal)))
    result.scopeVal.prototype = original.prototype
    result.scopeVal.effects = original.effects
  of vkCode:
    let code = args[0].codeVal
    discard code.nodes.len
    result = codeValue(CodeRef())
    result.codeVal[] = code[]
  else: discard
proc nativeSort(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind in {vkDict, vkScope}:
    result = nativeKeys(args, scope, stack)
    result.listVal.items.sort(compare)
    return
  requireKind(args[0], vkList, "sort data")
  result = listValue(sorted(args[0].listVal.items, compare))
proc nativeZip(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkList, "zip first list")
  requireKind(args[1], vkList, "zip second list")
  let length = min(args[0].listVal.items.len, args[1].listVal.items.len)
  result = listValue(newSeqOfCap[SlipValue](length))
  for i in 0 ..< length:
    result.listVal.items.add(listValue(@[args[0].listVal.items[i], args[1].listVal.items[i]]))

proc nativeMap(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let function = if isFunction(args[0]): args[0] else: args[1]
  let data = if isFunction(args[0]): args[1] else: args[0]
  if data.kind in {vkDict, vkScope}:
    result = listValue(newSeqOfCap[SlipValue](mappingLength(data)))
    for key, value in mappingEntries(data): result.listVal.items.add(invoke(function, [key], scope))
    return
  requireKind(data, vkList, "map data")
  result = listValue(newSeqOfCap[SlipValue](data.listVal.items.len))
  for item in data.listVal.items: result.listVal.items.add(invoke(function, [item], scope))
proc nativeFilter(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let function = if isFunction(args[0]): args[0] else: args[1]
  let data = if isFunction(args[0]): args[1] else: args[0]
  requireKind(data, vkList, "filter data")
  result = listValue(newSeqOfCap[SlipValue](data.listVal.items.len))
  for item in data.listVal.items:
    if isTruthy(invoke(function, [item], scope)): result.listVal.items.add(item)
proc nativeReduce(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[2], vkList, "reduce data")
  result = args[1]
  for item in args[2].listVal.items: result = invoke(args[0], [result, item], scope)
proc nativeReverse(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind in {vkString, vkIString, vkBytes}:
    var text = args[0].strVal
    text.reverse()
    return if args[0].kind == vkBytes: bytesValue(text) else: stringValue(text)
  requireKind(args[0], vkList, "reverse data")
  listValue(reversed(args[0].listVal.items))
proc nativeRange(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  for value in args: requireKind(value, vkInt, "range argument")
  var i = if args.len == 1: 0 else: args[0].intVal
  let last = if args.len == 1: args[0].intVal else: args[1].intVal
  let step = if args.len < 3: 1 else: args[2].intVal
  if step == 0: raise newException(ValueError, "Range step cannot be zero")
  result = listValue()
  while (step > 0 and i < last) or (step < 0 and i > last):
    result.listVal.items.add(intValue(i))
    i += step

proc nativeSig(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  sigValue(signatureValue(args[0]))
proc nativeGetSig(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let value = if args[0].kind == vkPath: getPath(args[0].pathVal, scope) else: args[0]
  requireKind(value, vkFunction, "get-sig function")
  let function = value.funcVal
  if function.sig != nil: return copySymbolic(sigValue(function.sig))
  if function.methods.len != 1: raise newException(ValueError, "get-sig requires exactly one method")
  copySymbolic(sigValue(function.methods[0].sig))
proc nativeWhere(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkFunction, "where function")
  requireKind(args[1], vkCode, "where condition")
  let function = args[0].funcVal
  let methods = if function.sig != nil: @[function] else: function.methods
  if methods.len == 0: raise newException(ValueError, "where expects a SLIP function")
  for methodRef in methods:
    methodRef.guards.add(bindCode(copyCode(args[1].codeVal, false),
                                  methodRef.definition, parameterNames(methodRef.sig)))
    let guards = metaGet(methodRef.meta, "guards")
    if guards.kind == vkList: guards.listVal.items.add(args[1])
  args[0]

proc emit(scope: ScopeRef; topics, message: SlipValue): SlipValue =
  result = dictValue()
  dictSet(result.dictVal, stringValue("topics"), if topics.kind == vkList: topics else: listValue(@[topics]))
  dictSet(result.dictVal, stringValue("message"), message)
  scope.effects.items.add(result)
  result = noneValue()
proc nativeEmit(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  var message = args[1]
  if args.len == 3 and formatName(args[1]) in ["json", "yaml", "toml"]:
    message = stringValue(serializeValue(formatName(args[1]), args[2]))
  elif args.len > 2:
    var parts = newSeqOfCap[string](args.len - 1)
    for i in 1 ..< args.len: parts.add(display(args[i]))
    message = stringValue(parts.join(" "))
  emit(scope, args[0], message)
proc nativePrint(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  emit(scope, stringValue("stdout"), args[0])
proc nativeStderr(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  emit(scope, stringValue("stderr"), args[0])
proc nativeFail(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let data = if args.len == 1: args[0] else: args[1]
  let code = if args.len == 1: "error" else: keyName(args[0])
  let message = if data.kind == vkDict:
      (if dictHas(data.dictVal, stringValue("message")): display(dictGet(data.dictVal, stringValue("message"))) else: code)
    else: display(data)
  var failure = newException(SlipFailure, message)
  failure.code = code
  failure.data = data
  raise failure
proc nativeDo(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  requireKind(args[0], vkCode, "do Code")
  let start = scope.effects.items.len
  var value, error: SlipValue
  var status = "ok"
  try: value = execute(args[0].codeVal, scope)
  except ReturnSignal: raise
  except CatchableError, OverflowDefect:
    let failure = getCurrentException()
    status = "err"
    error = failureValue(failure)
  result = dictValue()
  dictSet(result.dictVal, stringValue("status"), pathValue(status))
  dictSet(result.dictVal, stringValue("value"), value)
  dictSet(result.dictVal, stringValue("error"), error)
  dictSet(result.dictVal, stringValue("effects"), listValue(scope.effects.items[start .. ^1]))

proc nativeToString(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let value = args[0]
  stringValue(case value.kind
    of vkBytes: decodeBytes(value.strVal)
    of vkCode, vkGroup, vkListForm, vkDictForm, vkSig, vkPath, vkTemplate, vkMultiSet: formatSource(value)
    else: display(value))
proc nativeTime(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  floatValue(epochTime())
proc unsupported(name: string): SlipValue =
  nativeFunction(name, 1, 1, proc(args: seq[SlipValue]; scope: ScopeRef;
                                 stack: var Stack): SlipValue =
    raise newException(ValueError, name & " is unsupported by synchronous SLIP"))

proc libraryScope*(parser: SlipParser): ScopeRef =
  result = newScopeRef()
  for entry in [("add", nativeAdd), ("sub", nativeSub), ("mul", nativeMul),
                ("div", nativeDiv), ("pow", nativePow), ("eq", nativeEq),
                ("ne", nativeNe), ("lt", nativeLt), ("le", nativeLe),
                ("gt", nativeGt), ("ge", nativeGe)]:
    let value = nativeFunction(entry[0], 2, 2, entry[1])
    scopeSet(result, entry[0], value)
    scopeSet(result, "core-" & entry[0], value)
  for entry in [("+", "add"), ("-", "sub"), ("*", "mul"), ("/", "div"),
                ("**", "pow"), ("=", "eq"), ("!=", "ne"), ("<", "lt"),
                ("<=", "le"), (">", "gt"), (">=", "ge")]:
    scopeSet(result, entry[0], pipeValue(scopeGet(result, entry[1])))
  let logicalAnd = lazyFunction("and", nativeAnd)
  let logicalOr = lazyFunction("or", nativeOr)
  scopeSet(result, "and", pipeValue(logicalAnd))
  scopeSet(result, "or", pipeValue(logicalOr))
  scopeSet(result, "logical-and", logicalAnd)
  scopeSet(result, "logical-or", logicalOr)
  for entry in [("if", nativeIf), ("return", nativeReturn)]:
    scopeSet(result, entry[0], lazyFunction(entry[0], entry[1]))
  for entry in [("fn", 2, 2, nativeFn), ("while", 2, 2, nativeWhile),
                ("foreach", 3, 3, nativeForeach), ("core-bind", 2, 3, nativeBind),
                ("core-execute", 2, 2, nativeExecute), ("current-scope", 0, 0, nativeCurrentScope),
                ("run-with", 2, 2, nativeRunWith), ("run", 1, 1, nativeRun),
                ("call", 1, 3, nativeCall), ("wrap", 2, 3, nativeWrap),
                ("core-function", 1, 1, nativeFunctionValue),
                ("scope", 0, 1, nativeScope), ("create", 0, 2, nativeCreate),
                ("inherit", 2, 2, nativeInherit), ("with", 2, 2, nativeWith),
                ("is-a", 2, 2, nativeIsA), ("type-of", 1, 1, nativeTypeOf),
                ("has", 2, 2, nativeHas), ("contains", 2, 2, nativeContains),
                 ("len", 1, 1, nativeLen), ("not", 1, 1, nativeNot),
                 ("keys", 1, 1, nativeKeys), ("values", 1, 1, nativeValues),
                 ("items", 1, 1, nativeItems), ("update", 2, 2, nativeUpdate),
                 ("copy", 1, 1, nativeCopy), ("sort", 1, 1, nativeSort), ("zip", 2, 2, nativeZip),
                ("map", 2, 2, nativeMap), ("filter", 2, 2, nativeFilter),
                ("reduce", 3, 3, nativeReduce), ("reverse", 1, 1, nativeReverse),
                ("range", 1, 3, nativeRange), ("sig", 1, 1, nativeSig),
                ("get-sig", 1, 1, nativeGetSig), ("where", 2, 2, nativeWhere),
                ("emit", 2, high(int), nativeEmit), ("print", 1, 1, nativePrint),
                ("stderr", 1, 1, nativeStderr), ("fail", 1, 2, nativeFail),
                ("do", 1, 1, nativeDo), ("to-str", 1, 1, nativeToString),
                ("time", 0, 0, nativeTime)]:
    scopeSet(result, entry[0], nativeFunction(entry[0], entry[1], entry[2], entry[3]))
  dictSet(scopeGet(result, "foreach").funcVal.meta, stringValue("binds"), intValue(0))
  for name in ["task", "sleep"]: scopeSet(result, name, unsupported(name))
  for name in ["has", "contains"]: scopeSet(result, "core-" & name, scopeGet(result, name))
  scopeSet(result, "in", pipeValue(scopeGet(result, "contains")))
  scopeSet(result, "ok", pathValue("ok"))
  scopeSet(result, "err", pathValue("err"))
  scopeSet(result, "extract-simple-param", nativeFunction("extract-simple-param", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      requireKind(args[0], vkSig, "extract-simple-param signature")
      if args[0].sigVal.params.len != 1 or args[0].sigVal.rest.len > 0:
        raise newException(ValueError, "Expected one parameter")
      stringValue(args[0].sigVal.params[0].name)))
  scopeSet(result, "to-path", nativeFunction("to-path", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      if args[0].kind == vkPath: return args[0]
      if args[0].kind notin {vkString, vkIString}: raise newException(ValueError, "to-path expects text or a path")
      let code = convertProgram(parser.parseAst(args[0].strVal), parser)
      if code.nodes.len != 1 or code.nodes[0].items.len != 1 or code.nodes[0].items[0].kind != vkPath:
        raise newException(ValueError, "Expected one path")
      result = copySymbolic(code.nodes[0].items[0])
      result.pathVal.quoted = true))
  installValues(result)
  installReflection(result)
  installDerived(result)
  installCodecs(result)
