import std/tables
import ./[core, source, value]

proc schemaFields(start, base: ScopeParts; scope: ScopeRef; nested: bool): seq[SlipValue] =
  if start.meta == nil: return
  var matched = not nested
  let id = if nested: metaGet(base.meta, "type-id") else: noneValue()
  for part in scopeChain(start, scope, base):
    result.add(part.value)
    if not matched:
      matched = part.value.identity == base.value.identity or
        (id.kind != vkNone and valueEqual(metaGet(part.meta, "type-id"), id))
  if not matched: result.setLen(0)

proc fieldError(errors: var seq[SlipValue]; name, message: string) =
  let error = dictValue()
  dictSet(error.dictVal, stringValue("field"), stringValue(name))
  dictSet(error.dictVal, stringValue("error"), stringValue(message))
  errors.add(error)

proc normalize(data: SlipValue; chain: seq[SlipValue]; base: ScopeParts;
               scope: ScopeRef; errors: var seq[SlipValue]): SlipValue =
  var fields: OrderedTable[string, SlipValue]
  for i in countdown(chain.high, 0):
    if chain[i].kind == vkScope:
      for name, spec in chain[i].scopeVal.bindings: fields[name] = spec
    else:
      for key, spec in chain[i].dictVal.entries:
        let name = keyValue(key)
        if not name.reserved: fields[keyName(name)] = spec
  result = dictValue()
  for name, original in fields:
    var spec = original
    var marker: SlipValue
    if spec.kind == vkDict: marker = metaGet(spec.dictVal, "__marker__")
    elif spec.kind == vkScope: discard lookup(spec.scopeVal, "__marker__", marker)
    let optional = valueEqual(marker, pathValue("optional"))
    var value: SlipValue
    try: value = memberValue(data, stringValue(name), scope)
    except KeyError:
      if valueEqual(marker, pathValue("default")):
        dictSet(result.dictVal, stringValue(name), memberValue(spec, stringValue("value"), scope))
      elif not optional: fieldError(errors, name, "field is required")
      continue
    if optional: spec = memberValue(spec, stringValue("type"), scope)
    if spec.kind in {vkPath, vkSig}: spec = resolveType(spec, scope, required = true)
    var nested: seq[SlipValue]
    if base.meta != nil and spec.kind in {vkDict, vkScope}:
      nested = schemaFields(scopeParts(spec, base), base, scope, true)
    if nested.len > 0:
      if value.kind in {vkDict, vkScope} or (value.kind == vkOpaque and value.opaqueVal of HostAccess):
        dictSet(result.dictVal, stringValue(name), normalize(value, nested, base, scope, errors))
      else: fieldError(errors, name, "expected mapping")
    elif spec.kind in {vkPath, vkSig} and specificity(value, spec, scope) < 0:
      let actual = invoke(scopeGet(rootScope(scope), "type-of"), [value], scope)
      fieldError(errors, name, "expected type " & formatSource(spec) & ", got " & formatSource(actual))
    else: dictSet(result.dictVal, stringValue(name), value)

proc nativeValidate(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  var prototype: SlipValue
  discard lookup(rootScope(scope), "Schema", prototype)
  let base = scopeParts(prototype)
  let chain = schemaFields(scopeParts(args[1], base), base, scope, false)
  if chain.len == 0: raise newException(SlipTypeError, "validate expects a schema scope")
  if args[0].kind notin {vkDict, vkScope} and
      not (args[0].kind == vkOpaque and args[0].opaqueVal of HostAccess):
    raise newException(SlipTypeError, "validate expects a mapping")
  var errors: seq[SlipValue]
  result = normalize(args[0], chain, base, scope, errors)
  if errors.len > 0:
    var error = newException(SlipFailure, "invalid: " & display(listValue(errors)))
    error.code = "invalid"
    error.data = listValue(errors)
    raise error

proc nativeRef(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let path = if args[0].kind in {vkString, vkIString}:
      invoke(scopeGet(rootScope(scope), "to-path"), [args[0]], scope)
    else: args[0]
  if path.kind != vkPath: raise newException(ValueError, "ref expects a get-path")
  referenceValue(path.pathVal, scope)

proc nativeCell(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  if args[0].kind != vkSig or args[1].kind != vkCode:
    raise newException(ValueError, "cell expects a signature and Code")
  let sig = args[0].sigVal
  if sig.rest.len > 0: raise newException(ValueError, "cell inputs require named values or paths")
  var sources: seq[tuple[name: string, value: SlipValue]]
  var names: seq[string]
  for parameter in sig.params:
    if not parameter.typed: raise newException(ValueError, "cell inputs require named values or paths")
    let value = parameter.annotation
    sources.add((parameter.name, if value.kind == vkPath: referenceValue(value.pathVal, scope) else: value))
    names.add(parameter.name)
  let code = bindCode(copyCode(args[1].codeVal, false), scope, names)
  getterValue(proc(caller: ScopeRef): SlipValue =
    let frame = newScopeRef(scope, caller)
    for source in sources: bindLocal(frame, source.name, dereference(source.value, caller))
    execute(code, frame))

proc installDerived*(scope: ScopeRef) =
  for entry in [("validate", 2, nativeValidate), ("ref", 1, nativeRef), ("cell", 2, nativeCell)]:
    scopeSet(scope, entry[0], nativeFunction(entry[0], entry[1], entry[1], entry[2]))
