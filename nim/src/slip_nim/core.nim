import std/[algorithm, options, sequtils, sets, strutils, tables]
import ./[binary, source, value]

when defined(slipTraceWork):
  type Work* = object
    scans*, preparedRows*, copiedRows*, evaluations*, rankings*, dynamicReads*: int
    selections*, locations*, operandChecks*: int
  var work* {.threadvar.}: Work

type
  ReturnSignal* = object of CatchableError
    value*: SlipValue
  SlipFailure* = object of CatchableError
    code*: string
    data*: SlipValue
    error*: SlipValue
  ZeroDivisionError* = object of ValueError
  SlipTypeError* = object of ValueError
  SourceTrace* = object of CatchableError
    locations*: seq[SourceLocation]

proc sourceTrace*(failure: ref Exception): seq[SourceLocation] =
  var context = failure.parent
  while context != nil:
    if context of SourceTrace: return cast[ref SourceTrace](context).locations
    context = context.parent

proc locationValue*(location: SourceLocation): SlipValue =
  result = dictValue()
  for entry in [("line", intValue(location.line)), ("col", intValue(location.column)),
                ("text", stringValue(location.text)), ("file", stringValue(location.file)),
                ("source", stringValue(location.source))]:
    dictSet(result.dictVal, stringValue(entry[0]), entry[1])

proc formatError*(failure: ref Exception): string =
  result = if failure of ParseError: failure.msg else: $failure.name & ": " & failure.msg
  let trace = sourceTrace(failure)
  if trace.len > 0:
    let first = trace[0]
    result.add("\nin line " & $first.line & " of " & first.file)
    if first.source.len > 0:
      result.add("\n" & first.source & "\n" & repeat(' ', max(0, first.column - 1)) & "^")
    result.add("\nSLIP stacktrace:")
    for i in countdown(trace.high, 0):
      result.add("\n  " & trace[i].file & ":" & $trace[i].line & " " & trace[i].text)

proc failureValue*(failure: ref Exception): SlipValue =
  if failure of SlipFailure:
    let supplied = cast[ref SlipFailure](failure).error
    if supplied.kind != vkNone:
      if supplied.kind != vkDict: raise newException(ValueError, "Failure error must be a dict")
      result = SlipValue(kind: vkDict, dictVal: DictRef(entries: supplied.dictVal.entries))
  if result.kind == vkNone:
    result = dictValue()
    let domain = failure of SlipFailure
    let code = if domain: cast[ref SlipFailure](failure).code
               elif failure of ParseError: "parse-error"
               elif failure of ZeroDivisionError: "zero-division-error"
               elif failure of SlipTypeError: "type-error"
               elif failure of OverflowDefect: "overflow-defect"
               elif failure of KeyError: "key-error" else: "value-error"
    dictSet(result.dictVal, stringValue("kind"), pathValue(if domain: "domain" else: "runtime"))
    dictSet(result.dictVal, stringValue("code"), pathValue(code))
    dictSet(result.dictVal, stringValue("message"), stringValue(failure.msg))
    dictSet(result.dictVal, stringValue("data"), if domain: cast[ref SlipFailure](failure).data else: noneValue())
  let trace = listValue()
  for location in sourceTrace(failure): trace.listVal.items.add(locationValue(location))
  dictSet(result.dictVal, stringValue("trace"), trace)

proc execute*(code: CodeRef; scope: ScopeRef): SlipValue
proc nodes*(code: CodeRef): var seq[ListRef]
proc refresh(code: CodeRef; scope: ScopeRef)
proc prepare(code: CodeRef; scope: ScopeRef; names: HashSet[string];
             affected: var HashSet[string]; unknown: var bool): CodeRef
proc bindFresh(code: CodeRef; scope: ScopeRef; locals: seq[string];
               shadowed: HashSet[string] = default(HashSet[string]);
               dynamic = false): CodeRef
proc prepareRow(items: seq[SlipValue]; scope: ScopeRef; names: HashSet[string];
                affected: var HashSet[string]; unknown: var bool; raw = false): seq[SlipValue]
proc bindCode*(code: CodeRef; scope: ScopeRef; locals: seq[string] = @[];
               shadowed: HashSet[string] = default(HashSet[string]);
               dynamic = false): CodeRef
proc evaluate*(stack: var Stack; scope: ScopeRef): SlipValue
proc invoke*(function: SlipValue; args: openArray[SlipValue]; scope: ScopeRef;
             stack: var Stack): SlipValue
proc invoke*(function: SlipValue; args: openArray[SlipValue]; scope: ScopeRef): SlipValue
proc getPath*(path: PathRef; scope: ScopeRef): SlipValue
proc scopeSet*(scope: ScopeRef; key: string; value: SlipValue): SlipValue {.discardable.}
proc assignedValue(previous, value: SlipValue): SlipValue

proc bindLocal*(scope: ScopeRef; key: string; value: SlipValue) =
  if key == "meta" and scope.target == nil:
    raise newException(ValueError, "meta is reserved for scope metadata")
  if scope.target == nil: scope.bindings[key] = value
  else: dictSet(scope.target, stringValue(key), value)

proc isAsync(v: SlipValue): bool {.inline.} =
  v.kind == vkOpaque and v.opaqueVal of AsyncOperation
proc isFunction*(v: SlipValue): bool {.inline.} = v.kind in {vkFunction, vkPipe} or v.isAsync
proc isPiped*(v: SlipValue): bool {.inline.} =
  v.kind == vkPipe or (v.kind == vkReference and v.getVal.piped)
proc read*(v: SlipValue; scope: ScopeRef): SlipValue =
  if v.kind in {vkGet, vkReference}: return v.getVal.read(scope)
  if v.kind == vkPipe and v.pipeVal[].kind in {vkGet, vkReference}:
    return pipeValue(v.pipeVal[].getVal.read(scope))
  v
proc dereference*(v: SlipValue; scope: ScopeRef): SlipValue =
  result = v
  while result.kind in {vkGet, vkReference}: result = result.getVal.read(scope)
proc keyName*(key: SlipValue): string =
  if key.kind in {vkString, vkIString}: return key.strVal
  if key.kind == vkPath and key.pathVal.keys.len == 1 and
      key.pathVal.mode == pmGet and key.pathVal.options == nil and
      key.pathVal.keys[0].kind == psName: return key.pathVal.keys[0].name
  raise newException(ValueError, "Scope keys must be names")
proc indexOf(key: SlipValue; length: int): int =
  if key.kind != vkInt: raise newException(ValueError, "Expected an integer index")
  result = if key.intVal < 0: length + key.intVal else: key.intVal
  if result < 0 or result >= length: raise newException(ValueError, "Index out of range")

proc scopeKey*(key: SlipValue): SlipValue =
  if key.kind == vkPath and key.pathVal.keys.len == 1 and key.pathVal.mode == pmGet and
      key.pathVal.options == nil and key.pathVal.keys[0].kind == psName:
    return stringValue(key.pathVal.keys[0].name)
  key

proc reserved*(key: SlipValue): bool =
  key.kind in {vkString, vkIString} and key.strVal in ["meta", "__slip__"]

proc reflectedMeta(value: SlipValue; meta: DictRef; scope: ScopeRef): SlipValue =
  if value.kind == vkDict and metaGet(value.dictVal, "__slip__").kind == vkDict and
      metaGet(value.dictVal, "__slip__").dictVal == meta:
    return SlipValue(kind: vkDict, dictVal: DictRef(reflection:
      ReflectionRef(owner: value.dictVal, marker: meta, scope: scope)))
  SlipValue(kind: vkDict, dictVal: meta)

proc sameScope(a, b: SlipValue): bool =
  if a.identity == b.identity: return true
  let meta = a.scopeMetadata
  if meta == nil: return false
  let id = metaGet(meta, "type-id")
  id.kind != vkNone and valueEqual(id, metaGet(b.scopeMetadata, "type-id"))

proc storedName(parent: SlipValue; scope: ScopeRef): SlipValue =
  # A serialized name must still resolve to this prototype after the write.
  let preferred = metaGet(parent.scopeMetadata, "name")
  var seen: HashSet[string]
  if preferred.kind in {vkString, vkIString} and preferred.strVal.len > 0:
    let name = preferred.strVal
    seen.incl(name)
    for frame in namespaces(scope):
      if not frame.localHas(name): continue
      let candidate = frame.localGet(name)
      if sameScope(candidate, parent): return preferred
      if candidate.scopeMetadata != nil or metaGet(frame.meta, "lexical").kind == vkNone: break
  for frame in namespaces(scope):
    let overlay = metaGet(frame.meta, "lexical").kind != vkNone
    template consider(name: string; item: SlipValue) =
      if name.len > 0 and name notin seen:
        let candidate = item
        if sameScope(candidate, parent): return stringValue(name)
        if not overlay or candidate.scopeMetadata != nil: seen.incl(name)
    if frame.target != nil:
      for key, candidate in frame.target.entries:
        if key.kind == dkString: consider(key.strVal, candidate)
    else:
      for key, candidate in frame.bindings: consider(key, candidate)
  raise newException(ValueError, "Stored prototypes require a bound name")

proc memberValue*(container, key: SlipValue; scope: ScopeRef): SlipValue =
  case container.kind
  of vkOpaque:
    if container.opaqueVal of HostAccess:
      let host = HostAccess(container.opaqueVal)
      if host.read != nil: return host.read(key)
    raise newException(ValueError, "Host value has no readable members")
  of vkScope:
    if container.scopeVal.target != nil and key.kind notin {vkString,vkIString}:
      return dictGet(container.scopeVal.target,scopeKey(key))
    result = scopeGet(container.scopeVal, keyName(key))
  of vkDict:
    let view = container.dictVal.reflection
    if view != nil:
      if key.kind in {vkString, vkIString}:
        case key.strVal
        of "parent": return reflectedParent(view.marker, view.scope)
        of "caller": return metaGet(view.marker, "caller")
        of "type-id":
          if not dictHas(view.marker, key): return intValue(cast[int](view.owner))
        else: discard
      return dictGet(view.marker, key)
    let meta = scopeParts(container).meta
    if meta == nil: return dictGet(container.dictVal, key)
    let name = scopeKey(key)
    if reserved(name):
      if name.strVal == "meta": return reflectedMeta(container, meta, scope)
      raise newException(KeyError, "Reserved Scope key")
    let owner = fieldOwner((container,meta), name, scope)
    if owner.kind == vkScope: return owner.scopeVal.bindings[keyName(name)]
    if owner.kind == vkNone: raise newException(KeyError, "Unknown name: " & display(name))
    result = dictGet(owner.dictVal, name)
  of vkList: result = container.listVal.items[indexOf(key, container.listVal.items.len)]
  of vkString, vkIString:
    result = stringValue($container.strVal[indexOf(key, container.strVal.len)])
  of vkBytes: result = intValue(ord(container.strVal[indexOf(key, container.strVal.len)]))
  of vkCode:
    result = SlipValue(kind: vkList, listVal: container.codeVal.nodes[indexOf(key, container.codeVal.nodes.len)])
  of vkPath:
    if key.kind == vkInt:
      let segment = container.pathVal.keys[indexOf(key, container.pathVal.keys.len)]
      if segment.kind != psName: raise newException(ValueError, "Expected a name segment")
      return stringValue(segment.name)
    if keyName(key) != "keys": raise newException(KeyError, "Unknown path member")
    result = listValue()
    for i in 0 ..< container.pathVal.keys.len:
      result.listVal.items.add(memberValue(container, intValue(i), scope))
  of vkFunction:
    case keyName(key)
    of "meta": result = SlipValue(kind: vkDict, dictVal: container.funcVal.meta)
    of "methods":
      if container.funcVal.sig != nil: return listValue(@[container])
      result = listValue(newSeqOfCap[SlipValue](container.funcVal.methods.len))
      for methodRef in container.funcVal.methods: result.listVal.items.add(functionValue(methodRef))
    else: raise newException(KeyError, "Unknown function member")
  of vkSig:
    let sig = container.sigVal
    case keyName(key)
    of "parameters":
      result = listValue(newSeqOfCap[SlipValue](sig.params.len))
      for parameter in sig.params:
        result.listVal.items.add(SlipValue(kind: vkParameter, paramVal: parameter))
    of "rest": result = (if sig.rest.len > 0: stringValue(sig.rest) else: noneValue())
    of "where": result = (if sig.guard != nil: codeValue(sig.guard) else: noneValue())
    of "return-annotation", "return_annotation": result = sig.returnType
    of "positional":
      result = listValue()
      for parameter in sig.params:
        if not parameter.typed: result.listVal.items.add(stringValue(parameter.name))
    of "keywords":
      result = dictValue()
      for parameter in sig.params:
        if parameter.typed: dictSet(result.dictVal, stringValue(parameter.name), parameter.annotation)
    of "param-order", "param_order":
      result = listValue()
      for parameter in sig.params:
        result.listVal.items.add(listValue(@[stringValue(parameter.name), parameter.annotation]))
    else: raise newException(KeyError, "Unknown signature member")
  of vkParameter:
    case keyName(key)
    of "name": result = stringValue(container.paramVal.name)
    of "type":
      if not container.paramVal.typed: raise newException(KeyError, "Untyped parameter")
      result = container.paramVal.annotation
    else: raise newException(KeyError, "Unknown parameter member")
  else: raise newException(ValueError, "Value has no members: " & $container.kind)

proc replaceValue*(container, key, value: SlipValue): SlipValue {.discardable.} =
  case container.kind
  of vkOpaque:
    if not (container.opaqueVal of HostAccess) or HostAccess(container.opaqueVal).write == nil:
      raise newException(ValueError, "Host value is read-only")
    HostAccess(container.opaqueVal).write(key, value)
  of vkScope:
    if container.scopeVal.target != nil: dictSet(container.scopeVal.target,scopeKey(key),value)
    else: bindLocal(container.scopeVal, keyName(key), value)
  of vkDict:
    let view = container.dictVal.reflection
    if view != nil:
      if key.kind in {vkString, vkIString} and key.strVal == "parent":
        if value.kind == vkNone: view.marker.entries.del(keyOf(stringValue("prototype")))
        else:
          let meta = value.scopeMetadata
          if meta == nil: raise newException(ValueError, "Expected a Scope parent")
          for ancestor in scopeChain(value, view.scope):
            if sameScope(ancestor, SlipValue(kind: vkDict, dictVal: view.owner)):
              raise newException(ValueError, "Cyclic prototype chain")
          dictSet(view.marker, stringValue("prototype"), storedName(value, view.scope))
      else: dictSet(view.marker, key, value)
    elif container.scopeMetadata != nil:
      let name = scopeKey(key)
      if name.kind in {vkString, vkIString} and name.strVal == "meta":
        raise newException(ValueError, "Reserved Scope key")
      dictSet(container.dictVal, name, value)
    else: dictSet(container.dictVal, key, value)
  of vkList: container.listVal.items[indexOf(key, container.listVal.items.len)] = value
  of vkPath:
    let index = indexOf(key, container.pathVal.keys.len)
    container.pathVal.keys[index] = PathSegment(kind: psName, name: keyName(value))
  of vkParameter:
    case keyName(key)
    of "type":
      container.paramVal.annotation = value
      container.paramVal.typed = true
    of "name": container.paramVal.name = keyName(value)
    else: raise newException(KeyError, "Unknown parameter member")
  of vkSig:
    case keyName(key)
    of "parameters":
      if value.kind != vkList: raise newException(ValueError, "Signature parameters must be a list")
      var params: seq[SigParam]
      for item in value.listVal.items:
        if item.kind != vkParameter: raise newException(ValueError, "Expected a signature parameter")
        params.add(item.paramVal)
      container.sigVal.params = params
    of "where": container.sigVal.guard = if value.kind == vkNone: nil else: value.codeVal
    of "return-annotation", "return_annotation": container.sigVal.returnType = value
    else: raise newException(KeyError, "Unknown signature member")
  else: raise newException(ValueError, "Value cannot be assigned through")
  value

proc store*(container, key, value: SlipValue): SlipValue {.discardable.} =
  if value.kind == vkScope and key.kind in {vkString, vkIString}:
    discard value.scopeVal.meta.entries.hasKeyOrPut(keyOf(stringValue("name")), key)
  elif value.kind == vkDict and key.kind in {vkString, vkIString} and
      (container.kind == vkScope or (container.kind == vkOpaque and
       container.opaqueVal of HostAccess and HostAccess(container.opaqueVal).namesBindings)):
    let meta = metaGet(value.dictVal, "meta")
    if meta.kind == vkDict and dictHas(meta.dictVal, stringValue("type-id")) and
        metaGet(meta.dictVal, "name").kind == vkNone:
      dictSet(meta.dictVal, stringValue("name"), key)
  # Only definition assignment merges methods; incoming data replaces unchanged.
  case container.kind
  of vkScope:
    if container.scopeVal.target != nil and key.kind notin {vkString,vkIString}:
      let name = scopeKey(key)
      let target = container.scopeVal.target
      dictSet(target,name,assignedValue(target.entries.getOrDefault(keyOf(name)),value))
    elif key.kind in {vkString, vkIString}: scopeSet(container.scopeVal, key.strVal, value)
    else: scopeSet(container.scopeVal, keyName(key), value)
  of vkOpaque:
    var previous: SlipValue
    if value.kind == vkFunction and value.funcVal.sig != nil and container.opaqueVal of HostAccess:
      let host = HostAccess(container.opaqueVal)
      if host.read != nil and (host.contains == nil or host.contains(key)):
        try: previous = host.read(key)
        except KeyError: discard
    replaceValue(container, key, assignedValue(previous, value))
  of vkDict:
    let stored = if value.kind == vkFunction and value.funcVal.sig != nil:
        assignedValue(container.dictVal.entries.getOrDefault(keyOf(key)), value)
      else: value
    replaceValue(container, key, stored)
  of vkList: replaceValue(container, key, assignedValue(noneValue(), value))
  else: replaceValue(container, key, value)

proc remove*(container, key: SlipValue; scope: ScopeRef;
             saved = none(SlipValue)): SlipValue =
  result = if saved.isSome: saved.get else: memberValue(container, key, scope)
  case container.kind
  of vkOpaque:
    if not (container.opaqueVal of HostAccess) or HostAccess(container.opaqueVal).delete == nil:
      raise newException(ValueError, "Host value does not support deletion")
    HostAccess(container.opaqueVal).delete(key)
  of vkScope:
    let name = keyName(key)
    if not container.scopeVal.localHas(name):
      raise newException(KeyError, "No local binding: " & name)
    if container.scopeVal.target == nil: container.scopeVal.bindings.del(name)
    else: container.scopeVal.target.entries.del(keyOf(stringValue(name)))
  of vkDict:
    let name = if container.scopeMetadata != nil: scopeKey(key) else: key
    if name.reserved and container.scopeMetadata != nil: raise newException(ValueError, "Reserved Scope key")
    if not dictHas(container.dictVal, name): raise newException(KeyError, "No local binding")
    container.dictVal.entries.del(keyOf(name))
  of vkList: container.listVal.items.delete(indexOf(key, container.listVal.items.len))
  of vkParameter:
    if keyName(key) != "type" or not container.paramVal.typed:
      raise newException(KeyError, "Unknown parameter member")
    container.paramVal.typed = false
    container.paramVal.annotation = noneValue()
  else: raise newException(ValueError, "Value does not support deletion")

type
  Selector = ref object of RootObj
    segment: PathSegment
    step: int
  Coordinate = tuple[container, key: SlipValue]
  Selected = object
    entry: Coordinate
    value: Option[SlipValue] # Scalar filters keep both their address and read value.
  SliceBounds = tuple[first, last: int]
  LocationKind = enum oneEntry, finalSlice, manyEntries
  Location = object
    case kind: LocationKind
    of oneEntry: entry: Coordinate
    of finalSlice:
      container: SlipValue
      bounds: SliceBounds
    of manyEntries: entries: seq[Selected]

proc selectorValue*(segment: PathSegment; step = 1): SlipValue =
  ## A computed key can supply an already bound filter or slice.
  if segment.kind notin {psFilter, psSlice} or (segment.kind == psFilter and step != 1):
    raise newException(ValueError, "Expected a filter or slice")
  if step == 0: raise newException(ValueError, "Slice step must not be zero")
  opaqueValue(Selector(segment: segment, step: step))

proc isSelector(key: SlipValue): bool {.inline.} =
  key.kind == vkOpaque and key.opaqueVal of Selector

proc pathStart(path: PathRef; scope: ScopeRef): tuple[
    value: SlipValue, first: int, reference: Coordinate] =
  result.value = scopeRefValue(scope)
  if path.keys.len == 0: raise newException(KeyError, "Empty path")
  case path.keys[0].kind
  of psRoot:
    result.value = scopeRefValue(rootScope(scope))
    result.first = 1
  of psIndex:
    result.value = execute(path.keys[0].expression, scope)
    result.first = 1
  of psName:
    let name = path.keys[0].name
    if name.startsWith("."):
      result.reference = (scopeRefValue(scope), stringValue("."))
      result.value = scopeGet(scope, ".")
      result.first = 1
      if name.len > 1:
        result.reference = (result.value, stringValue(name[1 .. ^1]))
        if path.keys.len > 1 or path.mode in {pmGet, pmPipe}:
          result.value = memberValue(result.reference.container, result.reference.key, scope)
  else: discard

proc sliceLength(current: SlipValue): int =
  if current.kind notin {vkList, vkString, vkIString, vkBytes}:
    raise newException(ValueError, "Slice expects a list or string")
  if current.kind == vkList: current.listVal.items.len else: current.strVal.len

proc sliceBounds(current, start, finish: SlipValue): SliceBounds =
  let length = sliceLength(current)
  if start.kind notin {vkNone, vkInt} or finish.kind notin {vkNone, vkInt}:
    raise newException(ValueError, "Slice bounds must be integers")
  result.first = if start.kind == vkNone: 0 else: start.intVal
  result.last = if finish.kind == vkNone: length else: finish.intVal
  if result.first < 0: result.first += length
  if result.last < 0: result.last += length
  if result.first < 0 or result.last < result.first or result.last > length:
    raise newException(ValueError, "Slice out of range")

iterator sliceIndices(current, start, finish: SlipValue; step: int): int =
  let length = sliceLength(current)
  let low = if step < 0: -1 else: 0
  let high = length + low
  proc bound(value: SlipValue; fallback: int): int =
    if value.kind == vkNone: return fallback
    if value.kind != vkInt: raise newException(ValueError, "Slice bounds must be integers")
    let n = value.intVal
    clamp(if n < 0: length + n else: n, low, high)
  var i = bound(start, if step < 0: high else: low)
  let stop = bound(finish, if step < 0: low else: high)
  while (if step > 0: i < stop else: i > stop):
    yield i
    if step > 0 and step >= stop - i: break
    i += step

proc sliceValue(container: SlipValue; bounds: SliceBounds): SlipValue =
  if container.kind == vkList: listValue(container.listVal.items[bounds.first ..< bounds.last])
  elif container.kind == vkBytes: bytesValue(container.strVal[bounds.first ..< bounds.last])
  else: stringValue(container.strVal[bounds.first ..< bounds.last])

proc parentValue(current: SlipValue; scope: ScopeRef): Selected =
  let meta = current.scopeMetadata
  let parent = reflectedParent(meta, scope)
  if parent.kind == vkNone: raise newException(KeyError, "No parent scope")
  Selected(entry: (reflectedMeta(current, meta, scope), stringValue("parent")), value: some(parent))

proc coordinate(current, key: SlipValue): Coordinate =
  let key = if current.kind == vkList: intValue(indexOf(key, current.listVal.items.len)) else: key
  (current, key)

proc selectedValue(target: Selected; scope: ScopeRef): SlipValue =
  dereference(if target.value.isSome: target.value.get
    else: memberValue(target.entry.container, target.entry.key, scope), scope)

proc selectedTargets(value: SlipValue; keys: seq[PathSegment]; first: int;
                     scope: ScopeRef; reference: Coordinate;
                     firstKey: SlipValue): seq[Selected] =
  # Only query branches carry a sequence; the already-read prefix is never fetched again.
  when defined(slipTraceWork): inc work.selections
  result = @[Selected(entry: reference, value: some(value))]
  for i in first ..< keys.len:
    var segment = keys[i]
    if segment.kind in {psPwd, psIdentity}: continue
    let key = if i == first: firstKey
              elif segment.kind == psIndex: execute(segment.expression, scope)
              elif segment.kind == psName: stringValue(segment.name)
              else: noneValue()
    var step = 1
    if key.isSelector:
      let selector = Selector(key.opaqueVal)
      segment = selector.segment
      step = selector.step
    elif key.kind == vkPath and key.pathVal.keys.len == 1 and key.pathVal.keys[0].kind == psParent:
      segment = key.pathVal.keys[0]
    var following: seq[Selected]
    for target in result:
      let current = selectedValue(target, scope)
      case segment.kind
      of psFilter:
        if current.kind == vkList:
          let items = current.listVal.items
          for index, candidate in items:
            let item = dereference(candidate, scope)
            let frame = newScopeRef(scope)
            bindLocal(frame, ".", item)
            if isTruthy(execute(segment.expression, frame)):
              following.add(Selected(entry: (current, intValue(index)), value: some(item)))
        else:
          let frame = newScopeRef(scope)
          bindLocal(frame, ".", current)
          if isTruthy(execute(segment.expression, frame)):
            following.add(Selected(entry: target.entry, value: some(current)))
      of psSlice:
        let start = execute(segment.first, scope)
        let finish = execute(segment.last, scope)
        for index in sliceIndices(current, start, finish, step):
          following.add(Selected(entry: (current, intValue(index))))
      of psName, psIndex:
        if current.kind == vkList and key.kind in {vkString, vkIString}:
          for item in current.listVal.items: following.add(Selected(entry: (item, key)))
        else: following.add(Selected(entry: coordinate(current, key)))
      of psParent:
        following.add(parentValue(current, scope))
      of psRoot, psPwd, psIdentity: raise newException(ValueError, "Invalid query navigation")
    result = following

proc pathRead(value: SlipValue; keys: seq[PathSegment]; index: int;
              scope: ScopeRef; initial: Coordinate): SlipValue =
  var current = dereference(value, scope)
  var reference = initial
  var i = index
  while i < keys.len:
    let segment = keys[i]
    let key = if segment.kind == psIndex: execute(segment.expression, scope)
              elif segment.kind == psName: stringValue(segment.name)
              else: noneValue()
    if key.isSelector or segment.kind == psFilter or (segment.kind == psSlice and i < keys.high) or
        (current.kind == vkList and key.kind in {vkString, vkIString}):
      let targets = selectedTargets(current, keys, i, scope, reference, key)
      result = listValue(newSeqOfCap[SlipValue](targets.len))
      for target in targets:
        result.listVal.items.add(selectedValue(target, scope))
      return
    case segment.kind
    of psName, psIndex:
      reference = coordinate(current, key)
      current = memberValue(reference.container, reference.key, scope)
    of psSlice:
      let start = execute(segment.first, scope)
      let finish = execute(segment.last, scope)
      current = sliceValue(current, sliceBounds(current, start, finish))
    of psParent:
      let parent = parentValue(current, scope)
      reference = parent.entry
      current = parent.value.get
    of psPwd, psIdentity: discard
    of psRoot: current = scopeRefValue(rootScope(scope))
    of psFilter: discard # Handled at the query boundary above.
    current = dereference(current, scope)
    inc i
  current

proc pathOptions*(path: PathRef; scope: ScopeRef): SlipValue =
  result = dictValue()
  if path.options != nil:
    let frame = newScopeRef(scope)
    discard execute(path.options, frame)
    for name, value in frame.bindings: dictSet(result.dictVal, stringValue(name), value)

proc resourceRead(path: PathRef; operation: SlipValue; scope: ScopeRef): SlipValue =
  let options = pathOptions(path, scope)
  let value = invoke(operation, [stringValue(path.keys[0].name), options], scope)
  pathRead(value, path.keys, 1, scope, (noneValue(), noneValue()))

proc resourceWrite(path: PathRef; operation, options, value: SlipValue;
                   scope: ScopeRef): SlipValue =
  if path.keys.len != 1:
    raise newException(ValueError, "Resource writes require a locator without a query")
  let locator = stringValue(path.keys[0].name)
  result = if path.mode == pmDelete: invoke(operation, [locator, options], scope)
           else: invoke(operation, [locator, value, options], scope)
  if path.mode == pmSet: result = value

proc getPath*(path: PathRef; scope: ScopeRef): SlipValue =
  if path.locator: return resourceRead(path, scopeGet(rootScope(scope), "get"), scope)
  let start = pathStart(path, scope)
  pathRead(start.value, path.keys, start.first, scope, start.reference)

proc locate(path: PathRef; scope: ScopeRef): Location =
  when defined(slipTraceWork): inc work.locations
  for key in path.keys:
    if key.kind == psIdentity: raise newException(ValueError, "Identity paths are read-only")
  let start = pathStart(path, scope)
  var current = start.value
  var reference = start.reference
  for i in start.first ..< path.keys.len:
    if current.kind in {vkGet, vkReference}:
      raise newException(ValueError, "References and cells are read-only")
    let segment = path.keys[i]
    let key = if segment.kind == psIndex: execute(segment.expression, scope)
              elif segment.kind == psName: stringValue(segment.name)
              else: noneValue()
    if segment.kind == psSlice and i == path.keys.high:
      let first = execute(segment.first, scope)
      let last = execute(segment.last, scope)
      return Location(kind: finalSlice, container: current,
                      bounds: sliceBounds(current, first, last))
    if key.isSelector or segment.kind in {psFilter, psSlice} or
        (current.kind == vkList and key.kind in {vkString, vkIString}):
      return Location(kind: manyEntries,
        entries: selectedTargets(current, path.keys, i, scope, reference, key))
    case segment.kind
    of psName, psIndex: reference = coordinate(current, key)
    of psParent:
      let parent = parentValue(current, scope)
      reference = parent.entry
      current = parent.value.get
      continue
    of psPwd: continue
    of psRoot, psIdentity, psSlice, psFilter: raise newException(ValueError, "Invalid write navigation")
    if current.kind == vkPath and key.kind == vkString and key.strVal == "keys" and
        i + 1 == path.keys.high and path.keys[i + 1].kind == psIndex:
      # A symbolic path owns its segments; edit the original, not a rendered list.
      continue
    if i < path.keys.high: current = memberValue(reference.container, reference.key, scope)
  if reference.container.kind == vkNone: raise newException(KeyError, "Empty write path")
  Location(kind: oneEntry, entry: reference)

proc put(location: Location; value: SlipValue): SlipValue =
  case location.kind
  of oneEntry: result = replaceValue(location.entry.container, location.entry.key, value)
  of finalSlice:
    if location.container.kind != vkList or value.kind != vkList:
      raise newException(ValueError, "Slice assignment requires lists")
    location.container.listVal.items[location.bounds.first ..< location.bounds.last] = value.listVal.items
    result = value
  of manyEntries:
    result = listValue(newSeqOfCap[SlipValue](location.entries.len))
    for target in location.entries:
      result.listVal.items.add(replaceValue(target.entry.container, target.entry.key, value))

proc store(location: Location; value: SlipValue): SlipValue =
  case location.kind
  of oneEntry: result = store(location.entry.container, location.entry.key, value)
  of finalSlice: result = put(location, value)
  of manyEntries:
    result = listValue(newSeqOfCap[SlipValue](location.entries.len))
    for target in location.entries:
      result.listVal.items.add(store(target.entry.container, target.entry.key, value))

proc putPath*(path: PathRef; value: SlipValue; scope: ScopeRef): SlipValue =
  if path.locator:
    let operation = scopeGet(rootScope(scope), if path.mode == pmPost: "post" else: "put")
    return resourceWrite(path, operation, pathOptions(path, scope), value, scope)
  put(locate(path, scope), value)

proc deletePath*(path: PathRef; scope: ScopeRef): SlipValue =
  if path.locator:
    return resourceWrite(path, scopeGet(rootScope(scope), "del"), pathOptions(path, scope), noneValue(), scope)
  let location = locate(path, scope)
  case location.kind
  of oneEntry: result = remove(location.entry.container, location.entry.key, scope)
  of finalSlice:
    if location.container.kind != vkList: raise newException(ValueError, "Slice deletion requires a list")
    result = sliceValue(location.container, location.bounds)
    location.container.listVal.items[location.bounds.first ..< location.bounds.last] = @[]
  of manyEntries:
    var i = location.entries.high
    while i >= 0:
      let target = location.entries[i]
      let container = target.entry.container
      if container.kind == vkList and i > 0 and
          location.entries[i-1].entry.container.kind == vkList and
          location.entries[i-1].entry.container.listVal == container.listVal and
          location.entries[i-1].entry.key.intVal > target.entry.key.intVal:
        # A negative step already selected the original indexes in descending order.
        var first = i-1
        while first > 0 and location.entries[first-1].entry.container.kind == vkList and
            location.entries[first-1].entry.container.listVal == container.listVal and
            location.entries[first-1].entry.key.intVal > location.entries[first].entry.key.intVal:
          dec first
        for j in first..i:
          let item = location.entries[j]
          let removed = remove(container, item.entry.key, scope, item.value)
          if j == first: result = removed
        i = first-1
      else:
        result = remove(container, target.entry.key, scope, target.value)
        dec i
  if path.options != nil: discard execute(path.options, newScopeRef(scope))

proc argument*(stack: var Stack; scope: ScopeRef;
               required = true): SlipValue =
  if stack.len == 0 or isPiped(stack.peek):
    if required: raise newException(ValueError, "Missing argument")
    return noneValue()
  read(stack.pop(), scope)

proc takeArguments(minimum, maximum: int; stack: var Stack;
                    scope: ScopeRef; supplied: openArray[SlipValue]): seq[SlipValue] =
  result = newSeqOfCap[SlipValue](max(supplied.len, min(minimum, supplied.len + stack.len)))
  result.add(supplied)
  while stack.len > 0:
    when defined(slipTraceWork): inc work.operandChecks
    if isPiped(stack.peek): break
    result.add(read(stack.pop(), scope))
  if result.len < minimum: raise newException(SlipTypeError, "Missing arguments")
  if result.len > maximum: raise newException(SlipTypeError, "Too many arguments")

proc nativeFunction*(name: string; minimum, maximum: int;
                     native: StackFn): SlipValue =
  let function = FunctionRef(name: name, minimum: minimum, maximum: maximum,
                             native: native, meta: DictRef())
  function.readArguments = proc(stack: var Stack; scope: ScopeRef;
                             supplied: openArray[SlipValue]): seq[SlipValue] =
    takeArguments(minimum, maximum, stack, scope, supplied)
  functionValue(function)

proc lazyFunction*(name: string; native: StackFn; minimum = 0): SlipValue =
  result = functionValue(FunctionRef(name: name, minimum: minimum, maximum: high(int),
                                     native: native, meta: DictRef()))
  result.funcVal.readArguments = proc(stack: var Stack; scope: ScopeRef;
                                  supplied: openArray[SlipValue]): seq[SlipValue] =
    result = @supplied
    while result.len < minimum:
      if stack.len == 0 or isPiped(stack.peek):
        raise newException(SlipTypeError, "Missing required argument for " & name)
      result.add(read(stack.pop(), scope))

proc withWritableStack(native: NativeFn): StackFn =
  result = proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
    native(args, scope, stack.writable)

proc nativeFunction*(name: string; minimum, maximum: int; native: NativeFn): SlipValue =
  nativeFunction(name, minimum, maximum, withWritableStack(native))

proc lazyFunction*(name: string; native: NativeFn; minimum = 0): SlipValue =
  lazyFunction(name, withWritableStack(native), minimum)

proc invoke*(function: SlipValue; args: openArray[SlipValue]; scope: ScopeRef;
             stack: var Stack): SlipValue =
  var target = function
  if target.kind == vkPipe:
    target = target.pipeVal[]
    if target.kind in {vkGet, vkReference}:
      target = target.getVal.read(scope)
      if target.kind == vkPipe: target = target.pipeVal[]
  if target.kind != vkFunction:
    if target.isAsync: raise newException(SlipTypeError, "Async functions are unsupported; use submit")
    raise newException(ValueError, "Expected a callable")
  let values = target.funcVal.readArguments(stack, scope, args)
  target.funcVal.native(values, scope, stack)

proc invoke*(function: SlipValue; args: openArray[SlipValue]; scope: ScopeRef): SlipValue =
  var stack: Stack
  invoke(function, args, scope, stack)

proc pipeline(first: SlipValue; stack: var Stack; scope: ScopeRef): SlipValue =
  result = first
  while stack.len > 0:
    let term = stack.pop()
    if not isPiped(term): raise newException(ValueError, "Expected a pipe")
    let function = if term.kind == vkReference: read(term, scope) else: term
    result = invoke(function, [result], scope, stack)

proc evaluate*(stack: var Stack; scope: ScopeRef): SlipValue =
  when defined(slipTraceWork): inc work.evaluations
  if stack.len == 0: return noneValue()
  let head = stack.pop()
  if isPiped(head): raise newException(SlipTypeError, "Pipe requires a left input")
  result = read(head, scope)
  if head.kind == vkFunction or (head.kind == vkReference and result.kind == vkFunction) or
      (head.kind in {vkReference, vkOpaque} and result.isAsync):
    result = invoke(result, [], scope, stack)
  if stack.len > 0: result = pipeline(result, stack, scope)

template withPending(terms, stack, body: untyped): untyped =
  # Low-level callers supply an existing pop-last sequence and observe its tail.
  var stack: Stack
  stack.writable = move(terms)
  try: body
  finally: terms = move(stack.writable)

proc evaluate*(stack: var seq[SlipValue]; scope: ScopeRef): SlipValue =
  withPending(stack, working): result = evaluate(working, scope)

proc invoke*(function: SlipValue; args: openArray[SlipValue]; scope: ScopeRef;
             stack: var seq[SlipValue]): SlipValue =
  withPending(stack, working): result = invoke(function, args, scope, working)

proc argument*(stack: var seq[SlipValue]; scope: ScopeRef; required = true): SlipValue =
  withPending(stack, working): result = argument(working, scope, required)

proc arguments*(fn: FunctionRef; stack: var seq[SlipValue]; scope: ScopeRef;
                supplied: openArray[SlipValue]): seq[SlipValue] =
  withPending(stack, working): result = fn.readArguments(working, scope, supplied)

proc execute*(code: CodeRef; scope: ScopeRef): SlipValue =
  if code == nil: return noneValue()
  if code.exposed: refresh(code, scope)
  let prepared = code.prepared
  let count = if prepared == nil: code.rows.len else: prepared.expressions.len
  for i in 0 ..< count:
    try:
      # Top-level definitions bind only the next statement, in source order.
      var stack = if prepared == nil:
          var affected: HashSet[string]
          var unknown = false
          let terms = prepareRow(code.rows[i].items, scope, default(HashSet[string]),
                                 affected, unknown, raw = true)
          stackFor(PreparedRef(expressions: @[terms]), 0)
        else: stackFor(prepared, i)
      result = evaluate(stack, scope)
    except ReturnSignal: raise
    except CatchableError, OverflowDefect:
      let failure = getCurrentException()
      let source = code.symbols
      var location = if i < source.locations.len: source.locations[i] else: SourceLocation()
      location.file = if source.sourcePath.len > 0: source.sourcePath
                      else:
                        let path = metaGet(scope.meta, "source_path")
                        if path.kind in {vkString, vkIString}: path.strVal else: "<script>"
      let lines = source.sourceText.splitLines()
      if location.line > 0 and location.line <= lines.len: location.source = lines[location.line - 1]
      var trace: ref SourceTrace
      if failure.parent of SourceTrace: trace = cast[ref SourceTrace](failure.parent)
      else:
        trace = newException(SourceTrace, "SLIP source context")
        trace.parent = failure.parent
        failure.parent = trace
      trace.locations.add(location)
      raise

proc copySymbolic*(value: SlipValue; preparation = true): SlipValue
proc copyCode*(input: CodeRef; preparation = true): CodeRef =
  if input == nil: return nil
  let code = input.symbols
  when defined(slipTraceWork): work.copiedRows += code.rows.len
  result = CodeRef(rows: newSeqOfCap[ListRef](code.rows.len), streamType: code.streamType,
                   sourcePath: code.sourcePath, sourceText: code.sourceText)
  for i, expression in code.rows:
    var terms = newSeqOfCap[SlipValue](expression.items.len)
    for value in expression.items: terms.add(copySymbolic(value, preparation))
    result.addExpression(terms, if i < code.locations.len: code.locations[i] else: SourceLocation())
  if preparation: result.prepared = code.prepared

proc nodes*(code: CodeRef): var seq[ListRef] =
  ## Once a row escapes, it may be edited again without another accessor call.
  if code.original != nil and not code.exposed:
    let owned = copyCode(code.original, false)
    code.rows = move(owned.rows)
    code.locations = move(owned.locations)
    code.sourcePath = move(owned.sourcePath)
    code.sourceText = move(owned.sourceText)
    code.exposed = true
  code.rows

proc literal(code: CodeRef): CodeRef =
  CodeRef(original: code, prepared: code.prepared, streamType: code.streamType)

proc copySymbolic*(value: SlipValue; preparation = true): SlipValue =
  result = value
  case value.kind
  of vkCode, vkGroup, vkListForm, vkDictForm:
    result.codeVal = copyCode(value.codeVal, preparation)
  of vkPath:
    result.pathVal = PathRef(mode: value.pathVal.mode, quoted: value.pathVal.quoted,
      locator: value.pathVal.locator,
      options: copyCode(value.pathVal.options, preparation),
      keys: newSeqOfCap[PathSegment](value.pathVal.keys.len))
    for path in value.pathVal.destinations:
      result.pathVal.destinations.add(copySymbolic(SlipValue(kind: vkPath, pathVal: path),
                                                  preparation).pathVal)
    for key in value.pathVal.keys:
      var copied = key
      if key.kind in {psIndex, psFilter}: copied.expression = copyCode(key.expression, preparation)
      if key.kind == psSlice:
        copied.first = copyCode(key.first, preparation)
        copied.last = copyCode(key.last, preparation)
      result.pathVal.keys.add(copied)
  of vkTemplate, vkMultiSet:
    result.listVal = ListRef(items: newSeqOfCap[SlipValue](value.listVal.items.len))
    for item in value.listVal.items: result.listVal.items.add(copySymbolic(item, preparation))
  of vkSig:
    let source = value.sigVal
    let sig = SigRef(rest: source.rest, guard: copyCode(source.guard, preparation),
      logic: source.logic, returnType: copySymbolic(source.returnType, preparation),
      params: newSeqOfCap[SigParam](source.params.len),
      types: newSeqOfCap[SlipValue](source.types.len))
    for parameter in source.params:
      sig.params.add(SigParam(name: parameter.name, typed: parameter.typed,
        annotation: copySymbolic(parameter.annotation, preparation)))
    for typ in source.types: sig.types.add(copySymbolic(typ, preparation))
    result.sigVal = sig
  else: discard # Inserted native data, functions and Scopes keep their identity.

proc expandCode*(inputCode: CodeRef; scope: ScopeRef): CodeRef =
  let code = inputCode.symbols
  result = CodeRef(streamType: code.streamType, sourcePath: code.sourcePath, sourceText: code.sourceText)
  for i, row in code.nodes:
    var terms: seq[SlipValue]
    for term in row.items:
      var special = ""
      if term.kind == vkGroup and term.codeVal.nodes.len == 1 and
          term.codeVal.nodes[0].items.len > 0:
        let head = term.codeVal.nodes[0].items[0]
        if head.kind == vkPath and head.pathVal.keys.len == 1 and
            head.pathVal.keys[0].kind == psName and
            head.pathVal.keys[0].name in ["inject", "splice"]:
          special = head.pathVal.keys[0].name
      if special.len > 0:
        let input = term.codeVal.nodes[0].items[1 .. ^1]
        let bound = bindFresh(newCode(@[input]), scope, @[])
        var working = stackFor(bound.prepared, 0)
        let value = argument(working, scope)
        if working.len > 0:
          raise newException(SlipTypeError, special & " takes one value; group nested expressions")
        if special == "inject": terms.add(value)
        elif value.kind == vkCode:
          if row.items.len != 1: raise newException(ValueError, "Code splice requires a statement")
          let inserted = expandCode(value.codeVal, scope)
          result.nodes.add(inserted.nodes)
          result.locations.add(inserted.locations)
        elif value.kind == vkList: terms.add(value.listVal.items)
        else: raise newException(ValueError, "splice expects a list or Code")
      elif term.kind in {vkCode, vkGroup, vkListForm, vkDictForm}:
        terms.add(codeValue(expandCode(term.codeVal, scope), term.kind))
      else: terms.add(term)
    if terms.len > 0:
      result.addExpression(terms, if i < code.locations.len: code.locations[i] else: SourceLocation())

proc expressionHead(expression: seq[SlipValue]): int =
  while result < expression.len:
    let term = expression[result]
    if term.kind == vkMultiSet or
        (term.kind == vkPath and not term.pathVal.quoted and term.pathVal.mode == pmSet):
      inc result
    else: break

proc boundPipe(term: SlipValue; scope: ScopeRef; locals: HashSet[string]): bool =
  if term.kind != vkPath: return isPiped(term)
  let path = term.pathVal
  if path.quoted: return false
  if path.mode == pmPipe: return true
  if path.mode != pmGet or path.keys.len != 1 or path.keys[0].kind != psName: return false
  let name = path.keys[0].name
  if name in locals: return false
  var known: SlipValue
  lookup(scope, name, known) != nil and known.kind == vkPipe

proc namesIn(code: CodeRef; scope: ScopeRef; locals, shadowed: var HashSet[string];
             dynamic: var bool) =
  when defined(slipTraceWork): inc work.scans
  for expression in code.nodes:
    let head = expressionHead(expression.items)
    for i, term in expression.items:
      if term.kind == vkPath and not term.pathVal.quoted:
        let path = term.pathVal
        var name = ""
        var owner: ScopeRef
        var known = noneValue()
        if path.keys.len == 1 and path.keys[0].kind == psName:
          name = path.keys[0].name
          if path.mode == pmSet: locals.incl(name)
          elif name notin locals and not name.startsWith(".") and
              (i > head or i + 1 < expression.items.len):
            owner = lookup(scope, name, known)
        let piped = i > head and (path.mode == pmPipe or
          (known.kind == vkPipe and name notin locals))
        let prefix = i == head and i + 1 < expression.items.len and
          not boundPipe(expression.items[i + 1], scope, locals)
        if path.mode in {pmGet, pmPipe} and (piped or prefix):
          if name in locals: known = noneValue()
          let target = if known.kind == vkPipe: known.pipeVal[] else: known
          let binds = if target.kind == vkFunction: metaGet(target.funcVal.meta, "binds") else: noneValue()
          if binds.kind != vkNone:
            if binds.kind != vkInt or binds.intVal < 0:
              raise newException(ValueError, "Invalid binds argument index")
            let offset = i + binds.intVal + (if piped: 0 else: 1)
            let argument = if piped and binds.intVal == 0 and i == head + 1: expression.items[head]
                           elif offset < expression.items.len: expression.items[offset]
                           else: noneValue()
            if argument.kind == vkSig:
              for parameter in argument.sigVal.params: shadowed.incl(parameter.name)
            else: dynamic = true
          elif owner == nil or known.kind in {vkGet, vkReference} or name in locals:
            dynamic = true
      case term.kind
      of vkCode, vkGroup:
        namesIn(term.codeVal, scope, locals, shadowed, dynamic)
      of vkMultiSet:
        for path in term.listVal.items:
          if path.pathVal.keys.len == 1 and path.pathVal.keys[0].kind == psName:
            locals.incl(path.pathVal.keys[0].name)
      else: discard

proc capturedValue(name: string; captured: SlipValue; definition, scope: ScopeRef): SlipValue =
  when defined(slipTraceWork): inc work.dynamicReads
  var current = scope
  let root = rootScope(definition)
  while current == scope or (current != definition and current != root):
    if current.localHas(name): return dereference(current.localGet(name), scope)
    if current == definition: break
    current = current.parent
    if current == nil: break
  captured

proc bindPath(path: PathRef; scope: ScopeRef; locals, shadowed: HashSet[string];
              dynamic: bool): PathRef =
  result = PathRef(mode: path.mode, quoted: path.quoted, locator: path.locator,
                   keys: newSeqOfCap[PathSegment](path.keys.len))
  if path.options != nil and (path.locator or path.mode == pmDelete):
    result.options = bindFresh(path.options, scope, toSeq(locals), shadowed, dynamic)
  for segment in path.keys:
    var key = segment
    if key.kind in {psIndex, psFilter}:
      key.expression = bindFresh(key.expression, scope, toSeq(locals), shadowed, dynamic)
      if key.kind == psFilter and key.expression.prepared.expressions.len > 0 and
          key.expression.prepared.expressions[0].len > 0 and
          isPiped(key.expression.prepared.expressions[0][0]):
        key.expression.prepared.expressions[0].insert(
          getterValue(proc(caller: ScopeRef): SlipValue = scopeGet(caller, ".")), 0)
    elif key.kind == psSlice:
      if key.first != nil: key.first = bindFresh(key.first, scope, toSeq(locals), shadowed, dynamic)
      if key.last != nil: key.last = bindFresh(key.last, scope, toSeq(locals), shadowed, dynamic)
    result.keys.add(key)

proc referenceValue*(path: PathRef; scope: ScopeRef): SlipValue =
  if path.mode != pmGet: raise newException(ValueError, "ref expects a get-path")
  let bound = bindPath(path, scope, initHashSet[string](), initHashSet[string](), false)
  getterValue(proc(caller: ScopeRef): SlipValue = getPath(bound, newScopeRef(scope, caller)))

proc assign(location: Location; working: var Stack; scope: ScopeRef;
            saved = none(SlipValue)): SlipValue =
  var value: SlipValue
  if working.len > 0 and isPiped(working.peek):
    var current: SlipValue
    var present = false
    try:
      current = if saved.isSome: saved.get
                elif location.kind == finalSlice: sliceValue(location.container, location.bounds)
                else: memberValue(location.entry.container, location.entry.key, scope)
      present = current.kind != vkPipe
    except KeyError: discard # A new binding stores a pipe as a callable alias.
    if present:
      value = pipeline(current, working, scope)
    elif working.len == 1: value = read(working.pop(), scope)
    else: raise newException(SlipTypeError, "Pipe requires a left input")
  else: value = evaluate(working, scope)
  store(location, value)

proc pathOperation(path: PathRef): SlipValue =
  let plain = path.keys.len == 1 and path.keys[0].kind == psName and
              not path.keys[0].name.startsWith(".")
  let name = if plain: path.keys[0].name else: ""
  case path.mode
  of pmGet, pmPipe:
    if plain:
      result = getterValue(proc(scope: ScopeRef): SlipValue =
        dereference(scopeGet(scope, name), scope), true)
    else:
      result = getterValue(proc(scope: ScopeRef): SlipValue = getPath(path, scope), true)
    if path.mode == pmPipe: result = pipeValue(result)
  of pmSet:
    let key = stringValue(name)
    result = lazyFunction("assignment", proc(args: seq[SlipValue]; scope: ScopeRef;
                          stack: var Stack): SlipValue =
      var expression = move(stack)
      # Borrow the prepared name directly. Only a leading pipe needs the old value.
      if plain and (expression.len == 0 or not isPiped(expression.peek)):
        let value = evaluate(expression, scope)
        return store(scopeRefValue(scope), key, value)
      let location = if plain: Location(kind: oneEntry, entry: (scopeRefValue(scope), key))
                     else: locate(path, scope)
      if location.kind != manyEntries: return assign(location, expression, scope)
      result = listValue(newSeqOfCap[SlipValue](location.entries.len))
      if location.entries.len == 0: return
      if expression.len > 0 and isPiped(expression.peek):
        for target in location.entries:
          var working = expression
          result.listVal.items.add(assign(Location(kind: oneEntry, entry: target.entry),
                                          working, scope, target.value))
      else:
        let value = evaluate(expression, scope)
        if value.kind == vkList and value.listVal.items.len != location.entries.len:
          raise newException(ValueError, "Vector assignment requires matching lengths")
        for i, target in location.entries:
          let item = if value.kind == vkList: value.listVal.items[i] else: value
          result.listVal.items.add(store(target.entry.container, target.entry.key, item)))
  of pmDelete:
    result = nativeFunction("deletion", 0, 0, proc(args: seq[SlipValue]; scope: ScopeRef;
                           stack: var Stack): SlipValue =
      if plain:
        result = remove(scopeRefValue(scope), stringValue(name), scope)
        if path.options != nil: discard execute(path.options, newScopeRef(scope))
        return
      result = deletePath(path, scope))
  of pmPost: raise newException(ValueError, "POST requires a resource locator")

proc resourceOperation(path: PathRef; scope: ScopeRef): SlipValue =
  let name = case path.mode
    of pmGet, pmPipe: "get"
    of pmSet: "put"
    of pmPost: "post"
    of pmDelete: "del"
  let operation = scopeGet(rootScope(scope), name)
  if path.mode in {pmGet, pmPipe}:
    result = getterValue(proc(caller: ScopeRef): SlipValue = resourceRead(path, operation, caller))
    if path.mode == pmPipe: result = pipeValue(result)
  else:
    result = lazyFunction(name, proc(args: seq[SlipValue]; caller: ScopeRef;
                                    stack: var Stack): SlipValue =
      if path.keys.len != 1:
        raise newException(ValueError, "Resource writes require a locator without a query")
      let options = pathOptions(path, caller)
      if args.len > 1: raise newException(ValueError, "Resource write requires one value")
      let value = if path.mode == pmDelete: noneValue()
                  elif args.len == 1: args[0] else: evaluate(stack, caller)
      resourceWrite(path, operation, options, value, caller))

proc executeGetter(code: CodeRef): SlipValue =
  getterValue(proc(scope: ScopeRef): SlipValue = execute(code, scope))

proc isolated(code: CodeRef; scope: ScopeRef; names: HashSet[string];
              affected: var HashSet[string]; unknown: var bool): CodeRef =
  # Assignment names are private to a constructor or interpolation. A binder
  # in it can still introduce a name into the enclosing invocation.
  var local = names
  namesIn(code, scope, local, affected, unknown)
  prepare(code, scope, local, affected, unknown)

proc prepareTerm(term: SlipValue; scope: ScopeRef; names: HashSet[string];
                 affected: var HashSet[string]; unknown: var bool; raw: bool): SlipValue =
  # Each call owns its closure captures; loop variables are never captured.
  result = term
  case term.kind
  of vkPath:
    if not term.pathVal.quoted:
      let path = bindPath(term.pathVal, scope, names, affected, unknown)
      if path.locator: return resourceOperation(path, scope)
      if path.mode in {pmGet, pmPipe} and path.keys.len == 1 and
          path.keys[0].kind in {psName, psRoot}:
        let name = if path.keys[0].kind == psRoot: "/" else: path.keys[0].name
        var known: SlipValue
        if name notin names and not name.startsWith("."): discard lookup(scope, name, known)
        if isFunction(known):
          if name in affected or unknown:
            result = getterValue(proc(caller: ScopeRef): SlipValue =
              capturedValue(name, known, scope, caller), true,
              known.kind == vkPipe)
          else: result = known
          if path.mode == pmPipe:
            if known.kind == vkPipe: raise newException(ValueError, "Cannot pipe an already piped alias")
            result = pipeValue(result)
          return
      result = pathOperation(path)
  of vkCode, vkGroup, vkListForm, vkDictForm:
    let bound = if raw or term.kind in {vkListForm, vkDictForm}:
                  isolated(term.codeVal, scope, names, affected, unknown)
                else: prepare(term.codeVal, scope, names, affected, unknown)
    case term.kind
    of vkGroup: result = executeGetter(bound)
    of vkCode:
      result = getterValue(proc(caller: ScopeRef): SlipValue = codeValue(literal(bound)))
    of vkListForm:
      result = getterValue(proc(caller: ScopeRef): SlipValue =
        result = listValue(newSeqOfCap[SlipValue](bound.prepared.expressions.len))
        let prepared = bound.prepared
        for i in 0 ..< prepared.expressions.len:
          var stack = stackFor(prepared, i)
          result.listVal.items.add(evaluate(stack, caller))
        if bound.streamType.len > 0: result = packBytes(bound.streamType, result.listVal.items))
    of vkDictForm:
      result = getterValue(proc(caller: ScopeRef): SlipValue =
        let target = newScopeRef(caller)
        result = dictValue()
        result.dictVal.entries = initOrderedTable[DictKey, SlipValue](bound.prepared.expressions.len)
        target.target = result.dictVal
        discard execute(bound, target))
    else: discard
  of vkTemplate:
    var parts = newSeqOfCap[SlipValue](term.listVal.items.len)
    for part in term.listVal.items:
      if part.kind == vkCode:
        parts.add(executeGetter(isolated(part.codeVal, scope, names, affected, unknown)))
      else: parts.add(part)
    result = getterValue(proc(caller: ScopeRef): SlipValue =
      var text = ""
      for part in parts: text.add(display(read(part, caller)))
      istringValue(text))
  of vkMultiSet:
    var paths = newSeqOfCap[PathRef](term.listVal.items.len)
    for path in term.listVal.items:
      paths.add(bindPath(path.pathVal, scope, names, affected, unknown))
    result = lazyFunction("destructuring", proc(args: seq[SlipValue]; caller: ScopeRef;
                          stack: var Stack): SlipValue =
      result = evaluate(stack, caller)
      if result.kind != vkList or result.listVal.items.len != paths.len:
        raise newException(ValueError, "Destructuring requires matching lengths")
      for i, path in paths:
          if path.locator: discard putPath(path, result.listVal.items[i], caller)
          else: discard store(locate(path, caller), result.listVal.items[i]))
  else: discard

proc bareInput(term: SlipValue): SlipValue =
  case term.kind
  of vkReference: getterValue(term.getVal.read)
  of vkFunction, vkOpaque: getterValue(proc(scope: ScopeRef): SlipValue = term)
  else: term

proc prepareRow(items: seq[SlipValue]; scope: ScopeRef; names: HashSet[string];
                affected: var HashSet[string]; unknown: var bool; raw = false): seq[SlipValue] =
  when defined(slipTraceWork): inc work.preparedRows
  let head = expressionHead(items)
  result = newSeqOfCap[SlipValue](items.len)
  for term in items:
    if term.kind == vkPath and term.pathVal.mode == pmDelete and
        not term.pathVal.quoted and not term.pathVal.locator and items.len > 1:
      raise newException(ValueError, "del-path cannot be part of a larger expression")
    if raw and term.kind == vkCode: result.add(term)
    else: result.add(prepareTerm(term, scope, names, affected, unknown, raw))
  if head + 1 < result.len and isPiped(result[head + 1]) and not isPiped(result[head]):
    result[head] = bareInput(result[head])

proc prepare(code: CodeRef; scope: ScopeRef; names: HashSet[string];
             affected: var HashSet[string]; unknown: var bool): CodeRef =
  result = CodeRef(rows: code.rows, streamType: code.streamType,
    sourcePath: code.sourcePath, sourceText: code.sourceText, locations: code.locations,
    prepared: PreparedRef(expressions: newSeqOfCap[seq[SlipValue]](code.rows.len)))
  for source in code.rows:
    result.prepared.expressions.add(prepareRow(source.items, scope, names, affected, unknown))

proc bindFresh(code: CodeRef; scope: ScopeRef; locals: seq[string];
               shadowed: HashSet[string] = default(HashSet[string]);
               dynamic = false): CodeRef =
  var names = toHashSet(locals)
  var affected = shadowed
  var unknown = dynamic
  namesIn(code, scope, names, affected, unknown)
  prepare(code, scope, names, affected, unknown)

proc refresh(code: CodeRef; scope: ScopeRef) =
  if (code.editedIn != nil and code.editedIn != scope) or
      not codeEqual(code, code.original, true):
    code.original = bindFresh(copyCode(code, false), scope, code.locals)
    code.prepared = code.original.prepared
    code.editedIn = scope

proc bindCode*(code: CodeRef; scope: ScopeRef; locals: seq[string] = @[];
               shadowed: HashSet[string] = default(HashSet[string]);
               dynamic = false): CodeRef =
  if code.exposed: refresh(code, scope)
  if code.prepared != nil: return code
  result = literal(bindFresh(copyCode(code, false), scope, locals, shadowed, dynamic))
  result.locals = locals

proc runIn*(code: CodeRef; caller, frame: ScopeRef): SlipValue =
  # Expansion already owns the output rows. Rebind them directly in the
  # receiving namespace; no separately editable bound value escapes here.
  execute(bindFresh(expandCode(code, caller), frame, @[]), frame)

proc typeTarget(annotation: SlipValue; scope: ScopeRef; required = false): SlipValue =
  result = annotation
  if annotation.kind == vkPath and annotation.pathVal.keys.len > 1:
    return getPath(annotation.pathVal, scope)
  if annotation.kind == vkPath and annotation.pathVal.keys.len == 1 and
      annotation.pathVal.keys[0].kind == psName:
    let name = annotation.pathVal.keys[0].name
    if name in ["int", "float", "number", "string", "i-string", "boolean", "bool",
                "list", "dict", "scope", "code", "sig", "function", "id", "path", "none", "opaque"]: return
    if lookup(scope, name, result) == nil and required:
      raise newException(KeyError, "Unknown name: " & name)

proc resolveType*(annotation: SlipValue; scope: ScopeRef; required = false): SlipValue =
  let target = typeTarget(annotation, scope, required)
  result = target
  if target.kind == vkSig and target.sigVal.logic.len > 0:
    result = copySymbolic(target)
    for i, typ in target.sigVal.types: result.sigVal.types[i] = resolveType(typ, scope, required)
  elif target.kind == vkPath and target.pathVal.keys.len == 1 and
      target.pathVal.keys[0].kind == psName:
    result = copySymbolic(target)
    result.pathVal.quoted = true

proc specificity*(value, annotation: SlipValue; scope: ScopeRef): int =
  let annotation = typeTarget(annotation, scope)
  case annotation.kind
  of vkScope, vkDict:
    if value.scopeMetadata == nil or annotation.scopeMetadata == nil: return -1
    result = 1000
    for current in scopeChain(value, scope):
      if sameScope(current, annotation): return
      dec result
    return -1
  of vkSig:
    result = if annotation.sigVal.logic == "and": high(int) else: -1
    for i in 0 ..< annotation.sigVal.types.len:
      let score = specificity(value, annotation.sigVal.types[i], scope)
      if annotation.sigVal.logic == "and":
        if score < 0: return -1
        result = min(result, score)
      else: result = max(result, score)
  of vkPath:
    let name = keyName(annotation)
    let matches = case name
      of "int": value.kind == vkInt
      of "float": value.kind == vkFloat
      of "number": value.kind in {vkInt, vkFloat}
      of "string": value.kind in {vkString, vkBytes}
      of "i-string": value.kind == vkIString
      of "bool", "boolean": value.kind == vkBool
      of "list": value.kind == vkList
      of "dict": value.kind == vkDict and value.scopeMetadata == nil
      of "scope": value.scopeMetadata != nil
      of "code": value.kind == vkCode
      of "sig": value.kind == vkSig
      of "function": isFunction(value)
      of "path": value.kind == vkPath
      of "none": value.kind == vkNone
      of "opaque": value.kind == vkOpaque
      of "id": value.kind in {vkString, vkIString} and value.strVal.startsWith("id:")
      else: false
    return if matches: (if name == "id": 2 else: 1) else: -1
  of vkNone: return if value.kind == vkNone: 1 else: -1
  else: return -1

proc methodScope(methodRef: FunctionRef; args: seq[SlipValue]; caller: ScopeRef): ScopeRef =
  result = newScopeRef(methodRef.definition, caller)
  # The table's default first insertion reserves 32 entries even for a unary call.
  let count = methodRef.sig.params.len + ord(methodRef.sig.rest.len > 0)
  if count > 0: result.bindings[] = initOrderedTable[string, SlipValue](count)
  for i, parameter in methodRef.sig.params: bindLocal(result, parameter.name, args[i])
  if methodRef.sig.rest.len > 0:
    bindLocal(result, methodRef.sig.rest, listValue(args[methodRef.sig.params.len .. ^1]))

proc newMethod*(sig: SigRef; body: CodeRef; definition: ScopeRef): SlipValue =
  let sig = copySymbolic(sigValue(sig)).sigVal
  var names = newSeqOfCap[string](sig.params.len + ord(sig.rest.len > 0))
  for parameter in sig.params:
    names.add(parameter.name)
    if parameter.typed: parameter.annotation = resolveType(parameter.annotation, definition)
  if sig.rest.len > 0: names.add(sig.rest)
  let code = bindFresh(body.symbols, definition, names)
  let methodRef = FunctionRef(sig: sig, body: body, code: code,
    definition: definition, meta: DictRef(), minimum: sig.params.len,
    maximum: (if sig.rest.len > 0: high(int) else: sig.params.len))
  dictSet(methodRef.meta, stringValue("parent"), scopeRefValue(definition))
  dictSet(methodRef.meta, stringValue("type"), sigValue(sig))
  if sig.guard != nil:
    methodRef.guards.add(bindFresh(sig.guard.symbols, definition, names))
  let guards = listValue()
  if sig.guard != nil: guards.listVal.items.add(codeValue(sig.guard))
  dictSet(methodRef.meta, stringValue("guards"), guards)
  methodRef.readArguments = proc(stack: var Stack; scope: ScopeRef;
                              supplied: openArray[SlipValue]): seq[SlipValue] =
    takeArguments(methodRef.minimum, methodRef.maximum, stack, scope, supplied)
  methodRef.native = proc(args: seq[SlipValue]; caller: ScopeRef;
                          stack: var Stack): SlipValue =
    try: execute(code, methodScope(methodRef, args, caller))
    except ReturnSignal as signal: signal.value
  functionValue(methodRef)

type Candidate = tuple[methodRef: FunctionRef, scores: seq[int], values: seq[SlipValue]]

proc compareCandidates(a, b: Candidate): int =
  when defined(slipTraceWork): inc work.rankings
  result = cmp(a.scores.len > 0, b.scores.len > 0)
  if result != 0: return
  result = cmp(a.methodRef.sig.rest.len == 0, b.methodRef.sig.rest.len == 0)
  if result != 0: return
  for i in 0 ..< min(a.scores.len, b.scores.len):
    result = cmp(a.scores[i], b.scores[i])
    if result != 0: return
  result = cmp(a.methodRef.sig.params.len, b.methodRef.sig.params.len)
  if result == 0: result = cmp(a.methodRef.guards.len > 0, b.methodRef.guards.len > 0)

proc orderArguments(sig: SigRef; args: seq[SlipValue]; named, host: DictRef;
                    values: var seq[SlipValue]): bool =
  values = args
  var unused = named.entries.len
  for i in args.len ..< sig.params.len:
    let key = stringValue(sig.params[i].name)
    if named.dictHas(key):
      values.add(named.dictGet(key))
      dec unused
    elif host != nil and host.dictHas(key):
      values.add(host.dictGet(key))
    else: return false
  if sig.rest.len > 0:
    let key = stringValue(sig.rest)
    if named.dictHas(key) or (host != nil and host.dictHas(key)):
      let rest = if named.dictHas(key): named.dictGet(key) else: host.dictGet(key)
      if args.len > sig.params.len or rest.kind != vkList: return false
      if named.dictHas(key): dec unused
      values.add(rest.listVal.items)
  unused == 0

proc forwardCall(fn: FunctionRef; args: seq[SlipValue]; named, host: DictRef;
                 scope: ScopeRef): SlipValue

proc dispatch(methods: openArray[FunctionRef]; args: seq[SlipValue]; caller: ScopeRef;
              stack: var Stack; named: DictRef = nil; host: DictRef = nil;
              fallback: FunctionRef = nil): SlipValue =
    var candidates: seq[Candidate]
    for methodRef in methods:
      var candidate: Candidate
      candidate.methodRef = methodRef
      if named != nil and not orderArguments(methodRef.sig, args, named, host, candidate.values):
        continue
      template values: untyped = (if named == nil: args else: candidate.values)
      if values.len < methodRef.minimum or values.len > methodRef.maximum: continue
      var accepted = true
      for i, parameter in methodRef.sig.params:
        if not parameter.typed: continue
        let score = specificity(values[i], parameter.annotation, methodRef.definition)
        if score < 0:
          accepted = false
          break
        if candidate.scores.len == 0: candidate.scores.setLen(methodRef.sig.params.len)
        candidate.scores[i] = score
      if accepted: candidates.add(candidate)
    if candidates.len > 1:
      candidates.reverse()
      candidates.sort(proc(a, b: Candidate): int = compareCandidates(b, a))
    for candidate in candidates:
      let methodRef = candidate.methodRef
      template values: untyped = (if named == nil: args else: candidate.values)
      var accepted = true
      if methodRef.guards.len > 0:
        let frame = methodScope(methodRef, values, caller)
        for guard in methodRef.guards:
          if not isTruthy(execute(guard, frame)):
            accepted = false
            break
      if not accepted: continue
      return methodRef.native(values, caller, stack)
    if fallback != nil: return forwardCall(fallback, args, named, host, caller)
    var descriptions: seq[string]
    for methodRef in methods:
      try: descriptions.add(formatSource(sigValue(methodRef.sig)))
      except ValueError: descriptions.add("<native prototype signature>")
    var types: seq[string]
    for value in args:
      types.add(case value.kind
        of vkDict: (if value.scopeMetadata != nil: "scope" else: "dict")
        of vkString, vkBytes: "string"
        of vkIString: "i-string"
        else: ($value.kind)[2 .. ^1].toLowerAscii())
    raise newException(SlipTypeError, "No matching method\nargs: (" & types.join(", ") &
      ")\ncandidates: " & descriptions.join(", "))

proc forwardCall(fn: FunctionRef; args: seq[SlipValue]; named, host: DictRef;
                  scope: ScopeRef): SlipValue =
  let names = dictValue()
  if named != nil: names.dictVal.entries = named.entries
  if host != nil:
    for methodRef in fn.methods:
      template includeHost(name: string) =
        let key = stringValue(name)
        if host.dictHas(key): names.dictVal.dictSet(key, host.dictGet(key))
      for parameter in methodRef.sig.params: includeHost(parameter.name)
      if methodRef.sig.rest.len > 0: includeHost(methodRef.sig.rest)
  invoke(functionValue(fn.handler), [listValue(args), names], scope)

proc invokeNamed*(target: SlipValue; args: seq[SlipValue]; named: DictRef;
                  scope: ScopeRef; host: DictRef = nil): SlipValue =
  var stack: Stack
  let function = if target.kind == vkPipe: read(target.pipeVal[], scope) else: target
  if function.kind == vkFunction:
    let fn = function.funcVal
    if fn.handler != nil: return dispatch(fn.extensions, args, scope, stack, named, host, fn)
    if fn.sig != nil: return dispatch([fn], args, scope, stack, named, host)
    if fn.methods.len > 0: return dispatch(fn.methods, args, scope, stack, named, host)
  raise newException(SlipTypeError, "Named arguments require a SLIP signature")

proc wrapperFunction*(handler: FunctionRef): FunctionRef =
  let fn = FunctionRef(meta: DictRef(), handler: handler)
  fn.readArguments = proc(stack: var Stack; scope: ScopeRef;
                          supplied: openArray[SlipValue]): seq[SlipValue] =
    takeArguments(0, high(int), stack, scope, supplied)
  fn.native = proc(args: seq[SlipValue]; caller: ScopeRef; stack: var Stack): SlipValue =
    dispatch(fn.extensions, args, caller, stack, fallback = fn)
  fn

proc genericFunction*(methodRef: FunctionRef): FunctionRef =
  result = FunctionRef(meta: DictRef(), methods: @[methodRef])
  let function = result
  function.readArguments = proc(stack: var Stack; scope: ScopeRef;
                             supplied: openArray[SlipValue]): seq[SlipValue] =
    takeArguments(0, high(int), stack, scope, supplied)
  function.native = proc(args: seq[SlipValue]; caller: ScopeRef;
                          stack: var Stack): SlipValue =
    if function.methods.len == 1:
      let only = function.methods[0]
      if only.guards.len == 0 and only.sig.params.allIt(not it.typed) and
          args.len >= only.minimum and args.len <= only.maximum:
        return only.native(args, caller, stack)
    dispatch(function.methods, args, caller, stack)

proc assignedValue(previous, value: SlipValue): SlipValue =
  result = value
  if value.kind == vkFunction and value.funcVal.sig != nil:
    if previous.kind == vkFunction and (previous.funcVal.methods.len > 0 or previous.funcVal.handler != nil):
      result = previous
      result.funcVal.methods.add(value.funcVal)
      if result.funcVal.handler != nil: result.funcVal.extensions.add(value.funcVal)
    else: result = functionValue(genericFunction(value.funcVal))

proc scopeSet*(scope: ScopeRef; key: string; value: SlipValue): SlipValue {.discardable.} =
  result = value
  if value.kind == vkFunction and value.funcVal.sig != nil:
    result = assignedValue(if scope.localHas(key): scope.localGet(key) else: noneValue(), value)
  bindLocal(scope, key, result)
