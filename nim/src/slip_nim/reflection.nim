import std/tables
import ./[core, value]

proc signatureValue*(value: SlipValue): SigRef =
  if value.kind == vkSig: return copySymbolic(value).sigVal
  if value.kind notin {vkDict, vkScope}:
    raise newException(ValueError, "sig expects a signature or mapping")
  let parameters = memberValue(value, stringValue("parameters"), nil)
  if parameters.kind != vkList: raise newException(ValueError, "Signature parameters must be a list")
  result = SigRef()
  for description in parameters.listVal.items:
    if description.kind == vkParameter:
      let parameter = description.paramVal
      result.params.add(SigParam(name: parameter.name, typed: parameter.typed,
        annotation: copySymbolic(parameter.annotation)))
    elif description.kind == vkDict:
      let name = keyName(dictGet(description.dictVal, stringValue("name")))
      let typed = dictHas(description.dictVal, stringValue("type"))
      result.params.add(SigParam(name: name, typed: typed,
        annotation: (if typed: copySymbolic(dictGet(description.dictVal, stringValue("type"))) else: noneValue())))
    else: raise newException(ValueError, "Signature parameter must be a parameter or mapping")
  proc field(name: string): SlipValue =
    try: memberValue(value, stringValue(name), nil)
    except KeyError: noneValue()
  let rest = field("rest")
  if rest.kind != vkNone: result.rest = keyName(rest)
  let condition = field("where")
  if condition.kind != vkNone:
    if condition.kind != vkCode: raise newException(ValueError, "Signature where must be Code")
    result.guard = copyCode(condition.codeVal)
  result.returnType = copySymbolic(field("return-annotation"))
  if result.returnType.kind == vkNone: result.returnType = copySymbolic(field("return_annotation"))

proc slipMethods(function: SlipValue): seq[FunctionRef] =
  if function.kind != vkFunction: raise newException(ValueError, "Expected a SLIP function")
  if function.funcVal.sig != nil: return @[function.funcVal]
  if function.funcVal.methods.len == 0: raise newException(ValueError, "Expected a SLIP function")
  function.funcVal.methods

proc nativeGetBody(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let signature = signatureValue(args[1])
  for parameter in signature.params:
    if parameter.typed: parameter.annotation = resolveType(parameter.annotation, scope)
  for methodRef in slipMethods(args[0]):
    if valueEqual(sigValue(methodRef.sig), sigValue(signature)): return codeValue(methodRef.body)
  raise newException(KeyError, "No matching method")

proc nativePublic(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let original = if args[0].kind == vkPath: getPath(args[0].pathVal, scope) else: args[0]
  let methods = slipMethods(original)
  var published: FunctionRef
  if original.funcVal.handler != nil:
    published = wrapperFunction(original.funcVal.handler)
    published.extensions = original.funcVal.extensions
  else:
    published = genericFunction(methods[0])
  published.methods = methods
  published.meta = DictRef(entries: original.funcVal.meta.entries)
  dictSet(published.meta, stringValue("public"), boolValue(true))
  functionValue(published)

proc nativeExample(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  discard slipMethods(args[0])
  if args[1].kind != vkSig: raise newException(ValueError, "example expects a signature")
  let meta = args[0].funcVal.meta
  var examples = metaGet(meta, "examples")
  if examples.kind == vkNone:
    examples = listValue()
    dictSet(meta, stringValue("examples"), examples)
  if examples.kind != vkList: raise newException(ValueError, "Function examples must be a list")
  examples.listVal.items.add(args[1])
  args[0]

proc exampleValue(value: SlipValue; scope: ScopeRef): SlipValue =
  if value.kind == vkPath and not value.pathVal.quoted: return getPath(value.pathVal, scope)
  if value.kind in {vkCode, vkGroup}: return execute(value.codeVal, scope)
  if value.kind in {vkListForm, vkDictForm, vkTemplate}:
    return execute(newCode(@[@[value]]), scope)
  value

proc runExamples(function: SlipValue; scope: ScopeRef): int =
  let methods = slipMethods(function)
  var descriptions: seq[SlipValue]
  proc collect(meta: DictRef) =
    let examples = metaGet(meta, "examples")
    if examples.kind == vkList: descriptions.add(examples.listVal.items)
    elif examples.kind != vkNone: raise newException(ValueError, "Function examples must be a list")
  collect(function.funcVal.meta)
  if function.funcVal.sig == nil:
    for methodRef in methods: collect(methodRef.meta)
  let failures = listValue()
  for index, description in descriptions:
    let failure = dictValue()
    dictSet(failure.dictVal, stringValue("index"), intValue(index))
    try:
      if description.kind != vkSig: raise newException(ValueError, "Invalid example signature")
      var args: seq[SlipValue]
      for parameter in description.sigVal.params:
        if parameter.typed: args.add(exampleValue(parameter.annotation, scope))
        else: args.add(dereference(scopeGet(scope, parameter.name), scope))
      let expected = exampleValue(description.sigVal.returnType, scope)
      let actual = invoke(function, args, scope)
      if valueEqual(actual, expected): continue
      dictSet(failure.dictVal, stringValue("expected"), expected)
      dictSet(failure.dictVal, stringValue("actual"), actual)
    except ReturnSignal: raise
    except CatchableError as error: dictSet(failure.dictVal, stringValue("err"), stringValue(error.msg))
    failures.listVal.items.add(failure)
  if failures.listVal.items.len > 0:
    var error = newException(SlipFailure, "test-failed: " & display(failures))
    error.code = "test-failed"
    error.data = failures
    raise error
  descriptions.len

proc nativeTest(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  intValue(runExamples(args[0], scope))

proc nativeTestAll(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
  let target = if args.len == 0: scopeRefValue(scope) else: args[0]
  var functions: seq[tuple[name: string, value: SlipValue]]
  if target.kind == vkScope:
    for name, value in target.scopeVal.bindings: functions.add((name, value))
  elif target.kind == vkDict:
    for key, value in target.dictVal.entries: functions.add((keyName(keyValue(key)), value))
  else: raise newException(ValueError, "test-all expects a scope or dict")
  var scanned, count, passed, failed = 0
  let details = listValue()
  for entry in functions:
    let function = entry.value
    if function.kind != vkFunction or
        (function.funcVal.sig == nil and function.funcVal.methods.len == 0): continue
    inc scanned
    var present = isTruthy(metaGet(function.funcVal.meta, "examples"))
    for methodRef in function.funcVal.methods:
      present = present or isTruthy(metaGet(methodRef.meta, "examples"))
    if not present: continue
    inc count
    try:
      discard runExamples(function, scope)
      inc passed
    except SlipFailure as error:
      let detail = dictValue()
      dictSet(detail.dictVal, stringValue("name"), stringValue(entry.name))
      dictSet(detail.dictVal, stringValue("err"), stringValue(error.msg))
      details.listVal.items.add(detail)
      inc failed
  result = dictValue()
  for field in [("scanned", scanned), ("with-examples", count), ("passed", passed), ("failed", failed)]:
    dictSet(result.dictVal, stringValue(field[0]), intValue(field[1]))
  dictSet(result.dictVal, stringValue("details"), details)
  if failed > 0:
    var error = newException(SlipFailure, "test-failed")
    error.code = "test-failed"
    error.data = result
    raise error

proc installReflection*(scope: ScopeRef) =
  for entry in [("get-body", 2, 2, nativeGetBody), ("public", 1, 1, nativePublic),
                ("example", 2, 2, nativeExample), ("test", 1, 1, nativeTest),
                ("test-all", 0, 1, nativeTestAll)]:
    scopeSet(scope, entry[0], nativeFunction(entry[0], entry[1], entry[2], entry[3]))
