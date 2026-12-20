import std/[json, strutils]
import ./[parser, text, value]

export value

proc tag(node: JsonNode): string = node{"tag"}.getStr
proc children(node: JsonNode): JsonNode =
  if node.hasKey("children"): node["children"] else: newJArray()

proc convertNode(node: JsonNode; parser: SlipParser): SlipValue {.gcsafe.}
proc convertExpr(node: JsonNode; parser: SlipParser): seq[SlipValue] {.gcsafe.}
proc convertProgram*(node: JsonNode; parser = SlipParser()): CodeRef {.gcsafe.}

proc location(node: JsonNode): SourceLocation =
  let first = if tag(node) == "expr" and children(node).len > 0: children(node)[0] else: node
  SourceLocation(line: node{"line"}.getInt, column: node{"col"}.getInt,
                 text: first{"text"}.getStr)

proc unescape(text: string): string =
  var i = 0
  while i < text.len:
    if text[i] == '\\' and i + 1 < text.len:
      case text[i + 1]
      of 'n': result.add('\n')
      of 'r': result.add('\r')
      of 't': result.add('\t')
      of '\\', '\'', '"': result.add(text[i + 1])
      else:
        result.add(text[i])
        inc i
        continue
      i += 2
    else:
      result.add(text[i])
      inc i

proc stringContent(text: string): string =
  result = text.replace("\r\n", "\n").replace("\r", "\n")
  if '\n' in result:
    result = dedentText(result)
    if result.startsWith("\n"): result = result[1 .. ^1]
    if result.endsWith("\n"): result.setLen(result.len - 1)
  result = unescape(result)

proc templateValue(text: string; parser: SlipParser): SlipValue =
  let text = stringContent(text)
  if "{{" notin text: return istringValue(text)
  var parts: seq[SlipValue]
  var index = 0
  while true:
    let opening = text.find("{{", index)
    if opening < 0:
      parts.add(stringValue(text[index .. ^1]))
      break
    parts.add(stringValue(text[index ..< opening]))
    let closing = text.find("}}", opening + 2)
    if closing < 0: raise newException(ValueError, "Unterminated interpolation")
    if not parser.isLoaded:
      raise newException(ValueError, "Interpolation requires a configured parser")
    parts.add(codeValue(convertProgram(
      parser.parseAst(text[opening + 2 ..< closing]), parser)))
    index = closing + 2
  SlipValue(kind: vkTemplate, listVal: ListRef(items: parts))

proc codeFrom(node: JsonNode; parser: SlipParser): CodeRef =
  case tag(node)
  of "code", "group", "meta": result = convertProgram(node, parser)
  of "expr":
    result = newCode(@[convertExpr(node, parser)])
    result.locations[0] = location(node)
  else:
    result = CodeRef(rows: newSeqOfCap[ListRef](children(node).len))
    for child in children(node):
      result.addExpression(convertExpr(child, parser), location(child))

proc pathFrom(node: JsonNode; parser: SlipParser): PathRef =
  if tag(node).startsWith("SlipPath_"): return pathFrom(children(node)[0], parser)
  result = PathRef()
  case tag(node)
  of "multi-set-path":
    result.mode = pmSet
    for child in children(node): result.destinations.add(pathFrom(child, parser))
    return
  of "set-path": result.mode = pmSet
  of "del-path": result.mode = pmDelete
  of "piped-path": result.mode = pmPipe
  of "post-path": result.mode = pmPost
  else: discard
  for child in children(node):
    case tag(child)
    of "name":
      let name = child["text"].getStr
      # The grammar emits a name for `/:` but a root for `~/`.
      if result.keys.len == 0 and name == "/" and result.mode == pmSet:
        result.keys.add(PathSegment(kind: psRoot))
        continue
      if result.keys.len == 0 and "://" in name: result.locator = true
      result.keys.add(PathSegment(kind: psName, name: name))
    of "root": result.keys.add(PathSegment(kind: psRoot))
    of "parent": result.keys.add(PathSegment(kind: psParent))
    of "pwd": result.keys.add(PathSegment(kind: psPwd))
    of "identity": result.keys.add(PathSegment(kind: psIdentity))
    of "group":
      result.keys.add(PathSegment(kind: psIndex, expression: codeFrom(child, parser)))
    of "meta": result.options = codeFrom(child, parser)
    of "query-segment":
      let query = children(child)[0]
      if tag(query) == "slice-query":
        var segment = PathSegment(kind: psSlice)
        for bound in children(query):
          if tag(bound) == "start-expr": segment.first = codeFrom(bound, parser)
          if tag(bound) == "end-expr": segment.last = codeFrom(bound, parser)
        result.keys.add(segment)
      else:
        var code: CodeRef
        var predicate = tag(query) == "filter-query"
        if predicate:
          let terms = children(query)
          let op = PathRef(keys: @[PathSegment(kind: psName, name: terms[0]["text"].getStr)])
          let dot = PathRef(keys: @[PathSegment(kind: psName, name: ".")])
          code = newCode(@[@[SlipValue(kind: vkPath, pathVal: dot),
            SlipValue(kind: vkPath, pathVal: op)] & codeFrom(terms[1], parser).rows[0].items])
        else:
          code = codeFrom(query, parser)
          for expression in code.rows:
            predicate = predicate or expression.items.len > 1
            for term in expression.items:
              if term.kind == vkPath and term.pathVal.keys.len > 0:
                let first = term.pathVal.keys[0]
                predicate = predicate or (first.kind == psName and first.name.startsWith("."))
        result.keys.add(if predicate: PathSegment(kind: psFilter, expression: code)
                        else: PathSegment(kind: psIndex, expression: code))
    else: raise newException(ValueError, "Unsupported path segment: " & tag(child))

proc signatureFrom(node: JsonNode; parser: SlipParser): SigRef =
  result = SigRef()
  for child in children(node):
    case tag(child)
    of "sig-arg":
      result.params.add(SigParam(name: children(child)[0]["text"].getStr))
    of "sig-kwarg":
      let fields = child["children"]
      var annotation = fields["value"]
      while tag(annotation) == "expr" and children(annotation).len == 1:
        annotation = children(annotation)[0]
      result.params.add(SigParam(name: fields["sig-key"]["text"].getStr,
        annotation: convertNode(annotation, parser), typed: true))
    of "sig-rest-arg": result.rest = child["text"].getStr
    of "sig-where":
      result.guard = codeFrom(child["children"]["expression"], parser)
      for row in result.guard.rows:
        for term in row.items:
          if term.kind == vkPath and term.pathVal.mode == pmPipe and
              term.pathVal.keys.len == 1 and term.pathVal.keys[0].kind == psName and
              term.pathVal.keys[0].name == "where":
            raise newException(ValueError, "Only one |where clause is allowed in a sig")
    of "sig-return":
      let code = codeFrom(children(child)[0], parser)
      result.returnType = if code.rows.len == 1 and code.rows[0].items.len == 1:
          code.rows[0].items[0]
        else: codeValue(code)
    of "sig-union", "sig-and":
      result.logic = if tag(child) == "sig-union": "or" else: "and"
      for typ in children(child): result.types.add(convertNode(typ, parser))
    else: raise newException(ValueError, "Unsupported signature: " & tag(child))

proc convertNode(node: JsonNode; parser: SlipParser): SlipValue =
  let name = tag(node)
  if name.startsWith("SlipPath_"): return convertNode(children(node)[0], parser)
  case name
  of "number":
    let text = node["text"].getStr
    if '.' in text or 'e' in text or 'E' in text: floatValue(parseFloat(text))
    else: intValue(parseInt(text))
  of "boolean": boolValue(node["value"].getBool)
  of "null": noneValue()
  of "string": stringValue(stringContent(node["text"].getStr))
  of "i-string": templateValue(node["text"].getStr, parser)
  of "name", "operator": pathValue(node["text"].getStr)
  of "get-path", "set-path", "piped-path", "del-path", "post-path":
    SlipValue(kind: vkPath, pathVal: pathFrom(node, parser))
  of "path-literal":
    let path = pathFrom(children(node)[0], parser)
    path.quoted = true
    SlipValue(kind: vkPath, pathVal: path)
  of "quoted-set-path", "quoted-raw-set-path":
    let text = node["text"].getStr
    let key = if name == "quoted-set-path": templateValue(text[1 ..< text.len - 2], parser)
              else: stringValue(unescape(text[1 ..< text.len - 2]))
    if key.kind == vkTemplate:
      SlipValue(kind: vkPath, pathVal: PathRef(mode: pmSet,
        keys: @[PathSegment(kind: psPwd),
                PathSegment(kind: psIndex, expression: newCode(@[@[key]]))]))
    else:
      SlipValue(kind: vkPath, pathVal: PathRef(mode: pmSet,
        keys: @[PathSegment(kind: psName, name: key.strVal)]))
  of "code", "group":
    codeValue(convertProgram(node, parser), if name == "group": vkGroup else: vkCode)
  of "list", "dict":
    var code = CodeRef(rows: newSeqOfCap[ListRef](children(node).len))
    for child in children(node):
      code.addExpression((if tag(child) == "expr": convertExpr(child, parser)
                          else: @[convertNode(child, parser)]), location(child))
    codeValue(code, if name == "list": vkListForm else: vkDictForm)
  of "typed-list":
    let fields = node["children"]
    let code = CodeRef(streamType: fields["t"]["text"].getStr)
    let items = fields["items"]
    if items.kind == JArray:
      for child in items: code.addExpression(convertExpr(child, parser), location(child))
    else: code.addExpression(convertExpr(items, parser), location(items))
    codeValue(code, vkListForm)
  of "sig": sigValue(signatureFrom(node, parser))
  of "sig-union", "sig-and":
    var sig = SigRef(logic: (if name == "sig-union": "or" else: "and"))
    for child in children(node): sig.types.add(convertNode(child, parser))
    sigValue(sig)
  of "multi-set-path":
    var paths = newSeqOfCap[SlipValue](children(node).len)
    for child in children(node): paths.add(SlipValue(kind: vkPath, pathVal: pathFrom(child, parser)))
    SlipValue(kind: vkMultiSet, listVal: ListRef(items: paths))
  of "expr":
    let expression = convertExpr(node, parser)
    if expression.len != 1: raise newException(ValueError, "Expected one symbolic value")
    expression[0]
  else: raise newException(ValueError, "Unsupported AST node: " & name)

proc convertExpr(node: JsonNode; parser: SlipParser): seq[SlipValue] =
  if not node.hasKey("children"):
    # The signature grammar deliberately captures general annotations as text.
    let code = convertProgram(parser.parseAst(node["text"].getStr), parser)
    if code.rows.len != 1: raise newException(ValueError, "Expected one expression")
    return code.rows[0].items
  result = newSeqOfCap[SlipValue](children(node).len)
  for child in children(node):
    if tag(child) != "comment": result.add(convertNode(child, parser))

proc convertProgram*(node: JsonNode; parser = SlipParser()): CodeRef =
  result = CodeRef(rows: newSeqOfCap[ListRef](children(node).len))
  for child in children(node):
    if tag(child) == "expr": result.addExpression(convertExpr(child, parser), location(child))
    elif tag(child) != "comment" and not tag(child).endsWith("-comment"):
      raise newException(ValueError, "Expected expression, got " & tag(child))

proc attachSource*(code: CodeRef; source: string; path = "") {.gcsafe.}
proc attachSource(value: SlipValue; source, path: string) =
  case value.kind
  of vkCode, vkGroup, vkListForm, vkDictForm: attachSource(value.codeVal, source, path)
  of vkPath:
    attachSource(value.pathVal.options, source, path)
    for key in value.pathVal.keys:
      if key.kind in {psIndex, psFilter}: attachSource(key.expression, source, path)
      if key.kind == psSlice:
        attachSource(key.first, source, path)
        attachSource(key.last, source, path)
  of vkSig:
    attachSource(value.sigVal.guard, source, path)
    attachSource(value.sigVal.returnType, source, path)
    for parameter in value.sigVal.params: attachSource(parameter.annotation, source, path)
    for item in value.sigVal.types: attachSource(item, source, path)
  of vkTemplate, vkMultiSet:
    for item in value.listVal.items: attachSource(item, source, path)
  else: discard

proc attachSource*(code: CodeRef; source: string; path = "") =
  if code == nil: return
  code.sourceText = source
  code.sourcePath = path
  for row in code.rows:
    for term in row.items: attachSource(term, source, path)

proc parseCode*(parser: SlipParser; source: string; path = ""): CodeRef =
  result = convertProgram(parser.parseAst(source), parser)
  attachSource(result, source, path)
