import std/[hashes, json, strutils, tables]

type
  SourceLocation* = object
    line*, column*: int
    text*, file*, source*: string
  ParseError* = object of ValueError
    location*: SourceLocation
  ValueKind* = enum
    vkNone, vkBool, vkInt, vkFloat, vkString, vkIString, vkList, vkDict,
    vkScope, vkFunction, vkCode, vkSig, vkParameter, vkPath, vkGroup, vkListForm,
    vkDictForm, vkTemplate, vkMultiSet, vkGet, vkReference, vkPipe, vkBytes, vkOpaque

  SlipValue* = object
    case kind*: ValueKind
    of vkNone: discard
    of vkBool: boolVal*: bool
    of vkInt: intVal*: int
    of vkFloat: floatVal*: float
    of vkString, vkIString, vkBytes: strVal*: string
    of vkList, vkTemplate, vkMultiSet: listVal*: ListRef
    of vkDict: dictVal*: DictRef
    of vkScope: scopeVal*: ScopeRef
    of vkFunction: funcVal*: FunctionRef
    of vkCode, vkGroup, vkListForm, vkDictForm: codeVal*: CodeRef
    of vkSig: sigVal*: SigRef
    of vkParameter: paramVal*: SigParam
    of vkPath: pathVal*: PathRef
    of vkGet, vkReference: getVal*: GetterRef
    of vkPipe: pipeVal*: ref SlipValue
    of vkOpaque: opaqueVal*: RootRef

  ListRef* = ref object
    items*: seq[SlipValue]

  AsyncOperation* = object of RootObj
  HostAccess* = ref object of RootObj
    ## Optional operations on a host-owned object. Keys are passed unchanged.
    namesBindings*: bool  # A host frame names anonymous Scope definitions.
    read*: proc(key: SlipValue): SlipValue
    write*: proc(key, value: SlipValue)
    delete*: proc(key: SlipValue)
    contains*: proc(key: SlipValue): bool

  DictKeyKind* = enum
    dkString, dkInt, dkBool, dkFloat, dkNone, dkRef, dkBytes
  DictKey* = object
    case kind*: DictKeyKind
    of dkString, dkBytes: strVal*: string
    of dkInt: intVal*: int
    of dkBool: boolVal*: bool
    of dkFloat: floatVal*: float
    of dkNone: discard
    of dkRef:
      refVal*: pointer
      reference*: SlipValue # Native ownership retains identity-backed keys.
  DictRef* = ref object
    entries*: OrderedTable[DictKey, SlipValue]
    reflection*: ReflectionRef
  ReflectionRef* = ref object
    owner*, marker*: DictRef
    scope*: ScopeRef

  EffectsRef* = ref object
    items*: seq[SlipValue]
  ScopeRef* = ref object
    bindings*: OrderedTableRef[string, SlipValue]
    target*: DictRef           # run-with writes through to this mapping.
    meta*: DictRef
    prototype*: ScopeRef # Target inheritance while an overlay keeps lexical parent.
    effects*: EffectsRef

  Stack* = object
    prepared: PreparedRef
    row, position: int
    pending: seq[SlipValue] # Private, pop-last storage for writable native stacks.
  NativeFn* = proc(args: seq[SlipValue]; scope: ScopeRef;
                   stack: var seq[SlipValue]): SlipValue {.closure.}
  StackFn* = proc(args: seq[SlipValue]; scope: ScopeRef;
                  stack: var Stack): SlipValue {.closure.}
  ArgumentReader* = proc(stack: var Stack; scope: ScopeRef;
                         supplied: openArray[SlipValue]): seq[SlipValue] {.closure.}
  FunctionRef* = ref object
    name*: string
    native*: StackFn
    readArguments*: ArgumentReader
    minimum*, maximum*: int
    meta*: DictRef
    sig*: SigRef             # A method before assignment into a generic.
    body*, code*: CodeRef
    definition*: ScopeRef
    methods*: seq[FunctionRef]
    handler*: FunctionRef     # wrap receives the supplied arguments before binding.
    extensions*: seq[FunctionRef] # Only methods added directly to a wrapper dispatch.
    guards*: seq[CodeRef]

  GetterRef* = ref object
    read*: proc(scope: ScopeRef): SlipValue {.closure.}
    piped*: bool
  PreparedRef* = ref object
    expressions*: seq[seq[SlipValue]]
  CodeRef* = ref object
    rows*: seq[ListRef]
    original*: CodeRef
    exposed*: bool
    editedIn*: ScopeRef
    locals*: seq[string]
    prepared*: PreparedRef
    streamType*: string
    sourcePath*, sourceText*: string
    locations*: seq[SourceLocation]
  SigParam* = ref object
    name*: string
    annotation*: SlipValue
    typed*: bool
  SigRef* = ref object
    params*: seq[SigParam]
    rest*: string
    guard*: CodeRef
    returnType*: SlipValue
    logic*: string
    types*: seq[SlipValue]

  PathMode* = enum
    pmGet, pmSet, pmDelete, pmPipe, pmPost
  SegmentKind* = enum
    psName, psRoot, psParent, psPwd, psIdentity, psIndex, psSlice, psFilter
  PathSegment* = object
    case kind*: SegmentKind
    of psName: name*: string
    of psIndex, psFilter: expression*: CodeRef
    of psSlice: first*, last*: CodeRef
    of psRoot, psParent, psPwd, psIdentity: discard
  PathRef* = ref object
    keys*: seq[PathSegment]
    destinations*: seq[PathRef] # Quoted multi-set path.
    mode*: PathMode
    quoted*: bool
    locator*: bool # An actual URI token, never a quoted dictionary key.
    options*: CodeRef

proc stackFor*(prepared: PreparedRef; row: int): Stack {.inline.} =
  ## Keep this preparation alive even if a nested execution rebinds the Code.
  Stack(prepared: prepared, row: row)

proc len*(stack: Stack): int {.inline.} =
  if stack.prepared == nil: stack.pending.len
  else: stack.prepared.expressions[stack.row].len - stack.position

proc peek*(stack: var Stack): lent SlipValue {.inline.} =
  if stack.prepared == nil: return stack.pending[stack.pending.high]
  return stack.prepared.expressions[stack.row][stack.position]

proc pop*(stack: var Stack): SlipValue {.inline.} =
  if stack.prepared == nil: return stack.pending.pop()
  result = stack.prepared.expressions[stack.row][stack.position]
  inc stack.position

proc writable*(stack: var Stack): var seq[SlipValue] =
  ## A native callback may replace the next pipe, consume terms or add more.
  if stack.prepared != nil:
    stack.pending = newSeqOfCap[SlipValue](stack.len)
    let row = stack.row
    for i in countdown(stack.prepared.expressions[row].high, stack.position):
      stack.pending.add(stack.prepared.expressions[row][i])
    stack.prepared = nil
  stack.pending

proc hash*(key: DictKey): Hash =
  result = hash(ord(key.kind))
  case key.kind
  of dkString, dkBytes: result = result !& hash(key.strVal)
  of dkInt: result = result !& hash(key.intVal)
  of dkBool: result = result !& hash(key.boolVal)
  of dkFloat: result = result !& hash(key.floatVal)
  of dkNone: discard
  of dkRef: result = result !& hash(cast[int](key.refVal))
  result = !$result

proc `==`*(a, b: DictKey): bool =
  if a.kind != b.kind: return false
  case a.kind
  of dkString, dkBytes: a.strVal == b.strVal
  of dkInt: a.intVal == b.intVal
  of dkBool: a.boolVal == b.boolVal
  of dkFloat: a.floatVal == b.floatVal
  of dkNone: true
  of dkRef: a.refVal == b.refVal

proc noneValue*(): SlipValue {.inline.} = SlipValue(kind: vkNone)
proc symbols*(code: CodeRef): CodeRef {.inline.} =
  if code.original != nil and not code.exposed: code.original else: code

proc newCode*(expressions: seq[seq[SlipValue]] = @[]): CodeRef =
  result = CodeRef(rows: newSeqOfCap[ListRef](expressions.len),
                   locations: newSeq[SourceLocation](expressions.len))
  for expression in expressions: result.rows.add(ListRef(items: expression))
proc addExpression*(code: CodeRef; expression: seq[SlipValue]; location = SourceLocation()) =
  code.rows.add(ListRef(items: expression))
  code.locations.add(location)
proc boolValue*(x: bool): SlipValue {.inline.} = SlipValue(kind: vkBool, boolVal: x)
proc intValue*(x: int): SlipValue {.inline.} = SlipValue(kind: vkInt, intVal: x)
proc floatValue*(x: float): SlipValue {.inline.} = SlipValue(kind: vkFloat, floatVal: x)
proc stringValue*(x: string): SlipValue = SlipValue(kind: vkString, strVal: x)
proc istringValue*(x: string): SlipValue = SlipValue(kind: vkIString, strVal: x)
proc bytesValue*(x: string): SlipValue = SlipValue(kind: vkBytes, strVal: x)
proc opaqueValue*(x: RootRef): SlipValue = SlipValue(kind: vkOpaque, opaqueVal: x)
proc listValue*(items: seq[SlipValue] = @[]): SlipValue =
  SlipValue(kind: vkList, listVal: ListRef(items: items))
proc dictValue*(): SlipValue =
  SlipValue(kind: vkDict, dictVal: DictRef())
proc scopeRefValue*(scope: ScopeRef): SlipValue =
  if scope == nil: noneValue()
  else: SlipValue(kind: vkScope, scopeVal: scope)
proc codeValue*(code: CodeRef; kind = vkCode): SlipValue =
  case kind
  of vkCode, vkGroup, vkListForm, vkDictForm: SlipValue(kind: kind, codeVal: code)
  else: raise newException(ValueError, "Expected a Code value kind")
proc sigValue*(sig: SigRef): SlipValue = SlipValue(kind: vkSig, sigVal: sig)
proc pathValue*(name: string): SlipValue =
  SlipValue(kind: vkPath, pathVal: PathRef(
    keys: @[PathSegment(kind: psName, name: name)], quoted: true))
proc functionValue*(function: FunctionRef): SlipValue =
  SlipValue(kind: vkFunction, funcVal: function)
proc pipeValue*(target: SlipValue): SlipValue =
  result = SlipValue(kind: vkPipe)
  new(result.pipeVal)
  result.pipeVal[] = target
proc getterValue*(read: proc(scope: ScopeRef): SlipValue {.closure.};
                  reference = false; piped = false): SlipValue =
  let getter = GetterRef(read: read, piped: piped)
  if reference: SlipValue(kind: vkReference, getVal: getter)
  else: SlipValue(kind: vkGet, getVal: getter)

proc keyOf*(v: SlipValue): DictKey =
  case v.kind
  of vkString, vkIString: DictKey(kind: dkString, strVal: v.strVal)
  of vkBytes: DictKey(kind: dkBytes, strVal: v.strVal)
  of vkInt: DictKey(kind: dkInt, intVal: v.intVal)
  of vkBool: DictKey(kind: dkBool, boolVal: v.boolVal)
  of vkFloat: DictKey(kind: dkFloat, floatVal: v.floatVal)
  of vkNone: DictKey(kind: dkNone)
  of vkList, vkTemplate, vkMultiSet:
    DictKey(kind: dkRef, refVal: cast[pointer](v.listVal), reference: v)
  of vkDict: DictKey(kind: dkRef, refVal: cast[pointer](v.dictVal), reference: v)
  of vkScope: DictKey(kind: dkRef, refVal: cast[pointer](v.scopeVal), reference: v)
  of vkFunction: DictKey(kind: dkRef, refVal: cast[pointer](v.funcVal), reference: v)
  of vkCode, vkGroup, vkListForm, vkDictForm:
    DictKey(kind: dkRef, refVal: cast[pointer](v.codeVal), reference: v)
  of vkSig: DictKey(kind: dkRef, refVal: cast[pointer](v.sigVal), reference: v)
  of vkParameter: DictKey(kind: dkRef, refVal: cast[pointer](v.paramVal), reference: v)
  of vkPath: DictKey(kind: dkRef, refVal: cast[pointer](v.pathVal), reference: v)
  of vkGet, vkReference:
    DictKey(kind: dkRef, refVal: cast[pointer](v.getVal), reference: v)
  of vkPipe: DictKey(kind: dkRef, refVal: cast[pointer](v.pipeVal), reference: v)
  of vkOpaque: DictKey(kind: dkRef, refVal: cast[pointer](v.opaqueVal), reference: v)

proc keyValue*(key: DictKey): SlipValue =
  case key.kind
  of dkString: stringValue(key.strVal)
  of dkBytes: bytesValue(key.strVal)
  of dkInt: intValue(key.intVal)
  of dkBool: boolValue(key.boolVal)
  of dkFloat: floatValue(key.floatVal)
  of dkNone: noneValue()
  of dkRef: key.reference

proc dictSet*(d: DictRef; key, value: SlipValue): SlipValue {.discardable.} =
  d.entries[keyOf(key)] = value
  value
proc dictGet*(d: DictRef; key: SlipValue): SlipValue = d.entries[keyOf(key)]
proc dictHas*(d: DictRef; key: SlipValue): bool = d.entries.hasKey(keyOf(key))
proc metaGet*(meta: DictRef; name: string): SlipValue =
  meta.entries.getOrDefault(DictKey(kind: dkString, strVal: name))

proc contextValue*(scope: ScopeRef; name: string): SlipValue =
  result = metaGet(scope.meta, name)
  if result.kind == vkGet: result = result.getVal.read(scope)

proc parent*(scope: ScopeRef): ScopeRef =
  let value = metaGet(scope.meta, "parent")
  case value.kind
  of vkScope: value.scopeVal
  of vkNone: nil
  else: raise newException(ValueError, "Scope parent must be a scope or none")
proc `parent=`*(scope: ScopeRef; parent: ScopeRef) =
  dictSet(scope.meta, stringValue("parent"), scopeRefValue(parent))
proc newScopeRef*(parent: ScopeRef = nil; caller: ScopeRef = nil): ScopeRef =
  let effects = if caller != nil: caller.effects
                elif parent != nil: parent.effects
                else: EffectsRef()
  result = ScopeRef(bindings: OrderedTableRef[string, SlipValue](),
                    meta: DictRef(entries: initOrderedTable[DictKey, SlipValue](3)),
                    effects: effects)
  result.parent = parent
  dictSet(result.meta, stringValue("caller"), scopeRefValue(caller))
  dictSet(result.meta, stringValue("type-id"), intValue(cast[int](result)))
  if parent != nil:
    for name in ["source_dir", "imports"]:
      let owner = if name == "imports" and caller != nil: caller else: parent
      let key = stringValue(name)
      if dictHas(owner.meta, key): dictSet(result.meta, key, contextValue(owner, name))
proc scopeValue*(parent: ScopeRef = nil): SlipValue =
  scopeRefValue(newScopeRef(parent))
iterator frames*(scope: ScopeRef): ScopeRef =
  # Brent's cycle check needs no storage proportional to chain depth.
  var current = scope
  var anchor = scope
  var span = 1
  var steps = 0
  while current != nil:
    yield current
    let parent = metaGet(current.meta, "parent")
    # Only execution frames contribute lexical namespaces. Mapping and named
    # prototypes are resolved separately by scopeChain.
    if parent.kind != vkScope: break
    current = parent.scopeVal
    if current == anchor: raise newException(ValueError, "Cyclic prototype chain")
    inc steps
    if steps == span:
      span *= 2
      steps = 0
      anchor = current

proc rootScope*(scope: ScopeRef): ScopeRef =
  for frame in frames(scope): result = frame

when defined(slipTraceWork):
  var markerReads*, prototypeProbes* {.threadvar.}: int

proc scopeMetadata*(fields: DictRef | HostAccess): DictRef =
  when fields is HostAccess:
    if fields.contains == nil or fields.read == nil:
      raise newException(ValueError, "Host metadata requires membership and lookup")
  template field(name: string): SlipValue =
    when fields is DictRef: metaGet(fields,name)
    else:
      if fields.contains(stringValue(name)): fields.read(stringValue(name))
      else: noneValue()
  let meta = field("meta")
  if meta.kind == vkDict and (dictHas(meta.dictVal, stringValue("parent")) or
      dictHas(meta.dictVal, stringValue("type-id"))): return meta.dictVal
  let marker = field("__slip__")
  if marker.kind == vkNone: return nil
  if marker.kind != vkDict: raise newException(ValueError, "__slip__ metadata must be a mapping")
  let version = metaGet(marker.dictVal, "version")
  if version.kind != vkNone and (version.kind != vkInt or version.intVal != 1):
    raise newException(ValueError, "Unsupported __slip__ version")
  let kind = metaGet(marker.dictVal, "type")
  if kind.kind notin {vkString, vkIString} or kind.strVal != "scope":
    raise newException(ValueError, "Unsupported __slip__ type")
  marker.dictVal

proc scopeMetadata*(value: SlipValue): DictRef =
  if value.kind == vkScope: return value.scopeVal.meta
  if value.kind == vkDict: return scopeMetadata(value.dictVal)

proc markScope*(value: SlipValue): SlipValue =
  if value.scopeMetadata != nil: return value
  if value.kind != vkDict: raise newException(ValueError, "scope expects a mapping")
  if dictHas(value.dictVal, stringValue("meta")):
    raise newException(ValueError, "meta is reserved for scope metadata")
  let meta = dictValue()
  for name in ["parent", "caller", "name"]: dictSet(meta.dictVal, stringValue(name), noneValue())
  dictSet(meta.dictVal, stringValue("type-id"), intValue(cast[int](value.dictVal)))
  dictSet(value.dictVal, stringValue("meta"), meta)
  value

iterator namespaces*(scope: ScopeRef): ScopeRef =
  for frame in frames(scope):
    yield frame
    # run-with on a frame retains the target's ancestry before the caller.
    if frame.prototype != nil:
      for ancestor in frames(frame.prototype): yield ancestor

proc identity*(value: SlipValue): pointer =
  if value.kind == vkDict: cast[pointer](value.dictVal)
  elif value.kind == vkScope: cast[pointer](value.scopeVal)
  else: nil

type ScopeParts* = tuple[value: SlipValue, meta: DictRef]

proc scopeParts*(value: SlipValue; known = default(ScopeParts)): ScopeParts =
  if known.meta != nil and value.identity == known.value.identity: return known
  when defined(slipTraceWork):
    if value.kind == vkDict: inc markerReads
  (value, value.scopeMetadata)

proc binding(frame: ScopeRef; name: string): SlipValue {.inline.} =
  # An explicit none is a binding. A nil reader is never a valid reference.
  let missing = SlipValue(kind: vkReference, getVal: nil)
  if frame.target == nil: frame.bindings.getOrDefault(name, missing)
  else: frame.target.entries.getOrDefault(keyOf(stringValue(name)), missing)

proc missing(value: SlipValue): bool {.inline.} =
  value.kind == vkReference and value.getVal == nil

proc parentParts(meta: DictRef; scope: ScopeRef; known: ScopeParts): ScopeParts =
  if meta == nil: return
  let parent = if dictHas(meta, stringValue("parent")): metaGet(meta, "parent")
               else: metaGet(meta, "prototype")
  if parent.kind in {vkString, vkIString}:
    let name = parent.strVal
    if name.len == 0: raise newException(ValueError, "Expected a prototype name")
    for frame in namespaces(scope):
      when defined(slipTraceWork): inc prototypeProbes
      var candidate = frame.binding(name)
      if candidate.missing: continue
      if candidate.kind == vkGet:
        try: candidate = candidate.getVal.read(frame)
        except KeyError: continue
      result = scopeParts(candidate, known)
      if result.meta != nil: return
      if frame.target == nil and metaGet(frame.meta, "lexical").kind == vkNone:
        raise newException(ValueError, "Expected scope prototype: " & name)
    result = scopeParts(markScope(dictValue()))
    dictSet(result.meta, stringValue("name"), stringValue(name))
    rootScope(scope).bindings[name] = result.value
    return
  result = scopeParts(parent, known)
  if parent.kind != vkNone and result.meta == nil:
    raise newException(ValueError, "Expected a Scope parent or prototype name")

proc reflectedParent*(meta: DictRef; scope: ScopeRef): SlipValue =
  parentParts(meta, scope, default(ScopeParts)).value

proc scopeParent*(value: SlipValue; scope: ScopeRef): SlipValue =
  reflectedParent(scopeMetadata(value), scope)

iterator scopeChain*(start: ScopeParts; scope: ScopeRef;
                     known = default(ScopeParts)): ScopeParts =
  var current = start
  var anchor = start.value.identity
  var span = 1
  var steps = 0
  while current.value.kind in {vkDict, vkScope}:
    yield current
    current = parentParts(current.meta, scope, known)
    if current.value.identity == anchor: raise newException(ValueError, "Cyclic prototype chain")
    inc steps
    if steps == span:
      anchor = current.value.identity
      span *= 2
      steps = 0

iterator scopeChain*(value: SlipValue; scope: ScopeRef): SlipValue =
  # Keep the owning tuple in a local: Nim 2.2 can omit destruction of an
  # inline iterator argument when lookup returns directly from the loop.
  let start = scopeParts(value)
  for part in scopeChain(start, scope): yield part.value

proc fieldOwner*(start: ScopeParts; key: SlipValue; scope: ScopeRef): SlipValue =
  for part in scopeChain(start, scope):
    let current = part.value
    if current.kind == vkDict:
      if dictHas(current.dictVal, key): return current
    elif key.kind in {vkString, vkIString} and current.scopeVal.bindings.hasKey(key.strVal):
      return current

proc fieldOwner*(value, key: SlipValue; scope: ScopeRef): SlipValue =
  fieldOwner(scopeParts(value), key, scope)

proc localHas*(scope: ScopeRef; name: string): bool =
  if scope.target == nil: scope.bindings.hasKey(name)
  else: dictHas(scope.target, stringValue(name))

proc localGet*(scope: ScopeRef; key: string): SlipValue =
  if scope.target == nil: return scope.bindings[key]
  let name = stringValue(key)
  let owner = fieldOwner(SlipValue(kind: vkDict, dictVal: scope.target), name, scope)
  if owner.kind == vkScope: return owner.scopeVal.bindings[key]
  if owner.kind == vkNone: raise newException(KeyError, "Unknown name: " & key)
  dictGet(owner.dictVal, name)

proc lookup*(scope: ScopeRef; key: string; value: var SlipValue): ScopeRef =
  if scope == nil: return nil
  # Local parameters and loop variables need no prototype traversal.
  if scope.target == nil:
    let local = scope.binding(key)
    if not local.missing:
      value = local
      return scope
  var frame = scope
  for namespace in scopeChain(scopeRefValue(scope), scope):
    if namespace.kind == vkDict:
      let name = stringValue(key)
      if dictHas(namespace.dictVal, name):
        value = dictGet(namespace.dictVal, name)
        return frame
      continue
    frame = namespace.scopeVal
    if frame.target != nil:
      let name = stringValue(key)
      let owner = fieldOwner(SlipValue(kind: vkDict, dictVal: frame.target), name, scope)
      if owner.kind != vkNone:
        value = if owner.kind == vkScope: owner.scopeVal.bindings[key] else: dictGet(owner.dictVal, name)
        return frame
    elif frame != scope:
      let inherited = frame.binding(key)
      if not inherited.missing:
        value = inherited
        return frame
    if frame.prototype != nil:
      let inherited = lookup(frame.prototype, key, value)
      if inherited != nil: return inherited
proc scopeFind*(scope: ScopeRef; key: string): ScopeRef =
  var value: SlipValue
  lookup(scope, key, value)
proc scopeHas*(scope: ScopeRef; key: string): bool =
  key != "meta" and scopeFind(scope, key) != nil
proc scopeGet*(scope: ScopeRef; key: string): SlipValue =
  if key == "meta": return SlipValue(kind: vkDict, dictVal: scope.meta)
  if lookup(scope, key, result) == nil: raise newException(KeyError, "Unknown name: " & key)

proc isTruthy*(v: SlipValue): bool =
  case v.kind
  of vkNone: false
  of vkBool: v.boolVal
  of vkInt: v.intVal != 0
  of vkFloat: v.floatVal != 0
  of vkString, vkIString, vkBytes: v.strVal.len > 0
  of vkList: v.listVal.items.len > 0
  of vkDict: v.dictVal.entries.len > 0
  of vkScope: v.scopeVal.bindings.len > 0
  else: true

proc equal(a, b: SlipValue; syntax: static bool): bool {.noSideEffect, gcsafe.}

proc codeEqual*(left, right: CodeRef; syntax: static bool): bool {.noSideEffect, gcsafe.} =
  if left == nil or right == nil: return left == right
  let a = left.symbols
  let b = right.symbols
  if a == b: return true
  if a.streamType != b.streamType or a.rows.len != b.rows.len: return false
  for i, row in a.rows:
    if row.items.len != b.rows[i].items.len: return false
    for j, item in row.items:
      if not equal(item, b.rows[i].items[j], syntax): return false
  true

proc valueEqual*(a, b: SlipValue): bool {.noSideEffect, gcsafe.} = equal(a, b, false)

proc equal(a, b: SlipValue; syntax: static bool): bool {.noSideEffect, gcsafe.} =
  when syntax:
    if a.kind != b.kind: return false
    if a.kind == vkList: return a.listVal == b.listVal
    if a.kind == vkDict: return a.dictVal == b.dictVal
  if a.kind in {vkString, vkIString} and b.kind in {vkString, vkIString}:
    return a.strVal == b.strVal
  if a.kind != b.kind:
    if a.kind == vkInt and b.kind == vkFloat: return a.intVal.float == b.floatVal
    if a.kind == vkFloat and b.kind == vkInt: return a.floatVal == b.intVal.float
    return false
  case a.kind
  of vkNone: true
  of vkBool: a.boolVal == b.boolVal
  of vkInt: a.intVal == b.intVal
  of vkFloat: a.floatVal == b.floatVal
  of vkString, vkIString, vkBytes: a.strVal == b.strVal
  of vkList:
    if a.listVal == b.listVal: return true
    if a.listVal.items.len != b.listVal.items.len: return false
    for i, value in a.listVal.items:
      if not valueEqual(value, b.listVal.items[i]): return false
    true
  of vkDict:
    if a.dictVal == b.dictVal: return true
    if a.dictVal.entries.len != b.dictVal.entries.len: return false
    for key, value in a.dictVal.entries:
      if not b.dictVal.entries.hasKey(key) or
          not valueEqual(value, b.dictVal.entries[key]): return false
    true
  of vkScope: a.scopeVal == b.scopeVal
  of vkFunction: a.funcVal == b.funcVal
  of vkCode, vkGroup, vkListForm, vkDictForm: codeEqual(a.codeVal, b.codeVal, syntax)
  of vkSig:
    let x = a.sigVal
    let y = b.sigVal
    if x.params.len != y.params.len or x.rest != y.rest or x.logic != y.logic or
        x.types.len != y.types.len or not codeEqual(x.guard, y.guard, syntax) or
        not equal(x.returnType, y.returnType, syntax): return false
    for i, parameter in x.params:
      let other = y.params[i]
      if parameter.name != other.name or parameter.typed != other.typed: return false
      if parameter.annotation.kind == vkDict and parameter.annotation.scopeMetadata != nil:
        if parameter.annotation.identity != other.annotation.identity: return false
      elif not equal(parameter.annotation, other.annotation, syntax): return false
    for i, item in x.types:
      if not equal(item, y.types[i], syntax): return false
    true
  of vkParameter: a.paramVal == b.paramVal
  of vkPath:
    if a.pathVal.mode != b.pathVal.mode or a.pathVal.quoted != b.pathVal.quoted or
        a.pathVal.locator != b.pathVal.locator or
        a.pathVal.keys.len != b.pathVal.keys.len or
        a.pathVal.destinations.len != b.pathVal.destinations.len or
        not codeEqual(a.pathVal.options, b.pathVal.options, syntax):
      return false
    for i, path in a.pathVal.destinations:
      if not equal(SlipValue(kind: vkPath, pathVal: path),
                   SlipValue(kind: vkPath, pathVal: b.pathVal.destinations[i]), syntax):
        return false
    for i, key in a.pathVal.keys:
      let other = b.pathVal.keys[i]
      if key.kind != other.kind: return false
      if key.kind == psName and key.name != other.name: return false
      if key.kind in {psIndex, psFilter} and not codeEqual(key.expression, other.expression, syntax): return false
      if key.kind == psSlice and (not codeEqual(key.first, other.first, syntax) or
          not codeEqual(key.last, other.last, syntax)): return false
    true
  of vkPipe: a.pipeVal == b.pipeVal
  of vkOpaque: a.opaqueVal == b.opaqueVal
  of vkGet, vkReference: a.getVal == b.getVal
  of vkTemplate, vkMultiSet:
    if a.listVal.items.len != b.listVal.items.len: return false
    for i, item in a.listVal.items:
      if not equal(item, b.listVal.items[i], syntax): return false
    true

proc display*(v: SlipValue): string =
  case v.kind
  of vkNone: "none"
  of vkBool: $v.boolVal
  of vkInt: $v.intVal
  of vkFloat: $v.floatVal
  of vkString, vkIString: v.strVal
  of vkList:
    var parts = newSeqOfCap[string](v.listVal.items.len)
    for value in v.listVal.items: parts.add(display(value))
    "#[" & parts.join(", ") & "]"
  of vkDict:
    var parts = newSeqOfCap[string](v.dictVal.entries.len)
    for key, value in v.dictVal.entries:
      let name = case key.kind
        of dkString, dkBytes: key.strVal
        of dkInt: $key.intVal
        of dkBool: $key.boolVal
        of dkFloat: $key.floatVal
        of dkNone: "none"
        of dkRef: "<ref>"
      parts.add(name & ": " & display(value))
    "#{" & parts.join(", ") & "}"
  of vkPath:
    var parts = newSeqOfCap[string](v.pathVal.keys.len)
    for key in v.pathVal.keys:
      if key.kind == psName: parts.add(key.name)
    "`" & parts.join(".") & "`"
  of vkBytes: "<bytes>"
  of vkScope: "<scope>"
  of vkFunction: "<function>"
  of vkCode: "<code>"
  of vkSig: "<sig>"
  of vkOpaque: "<opaque>"
  else: "<" & $v.kind & ">"

proc toJson*(v: SlipValue): JsonNode =
  case v.kind
  of vkNone: result = newJNull()
  of vkBool: result = newJBool(v.boolVal)
  of vkInt: result = newJInt(v.intVal)
  of vkFloat: result = newJFloat(v.floatVal)
  of vkString, vkIString: result = newJString(v.strVal)
  of vkBytes:
    result = newJArray()
    for byte in v.strVal: result.add(newJInt(ord(byte)))
  of vkList:
    result = JsonNode(kind: JArray, elems: newSeqOfCap[JsonNode](v.listVal.items.len))
    for value in v.listVal.items: result.add(toJson(value))
  of vkDict:
    result = JsonNode(kind: JObject,
      fields: initOrderedTable[string, JsonNode](v.dictVal.entries.len))
    for key, value in v.dictVal.entries:
      if key.kind != dkString:
        raise newException(ValueError, "JSON object keys must be strings")
      result[key.strVal] = toJson(value)
  else: result = newJString(display(v))

proc fromJson*(node: JsonNode): SlipValue =
  case node.kind
  of JNull: result = noneValue()
  of JBool: result = boolValue(node.getBool)
  of JInt: result = intValue(node.getInt)
  of JFloat: result = floatValue(node.getFloat)
  of JString: result = stringValue(node.getStr)
  of JArray:
    result = listValue(newSeqOfCap[SlipValue](node.len))
    for item in node: result.listVal.items.add(fromJson(item))
  of JObject:
    result = dictValue()
    if node.len > 0: result.dictVal.entries = initOrderedTable[DictKey, SlipValue](node.len)
    for key, item in node: dictSet(result.dictVal, stringValue(key), fromJson(item))
