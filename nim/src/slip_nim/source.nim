import std/[math, strutils, tables]
import ./[text, value]

proc formatSource*(value: SlipValue): string
proc inlineCode*(code: CodeRef): string

proc formatExpression(expression: seq[SlipValue]): string =
  var terms = newSeqOfCap[string](expression.len)
  for value in expression: terms.add(formatSource(value))
  terms.join(" ")

proc inlineCode*(code: CodeRef): string =
  if code == nil: return ""
  var rows = newSeqOfCap[string](code.symbols.rows.len)
  for row in code.symbols.rows: rows.add(formatExpression(row.items))
  rows.join("; ")

proc formatProgram*(code: CodeRef): string =
  var rows = newSeqOfCap[string](code.symbols.rows.len)
  for row in code.symbols.rows: rows.add(formatExpression(row.items))
  rows.join("\n")

proc formatBlock(opening: string; items: seq[string]; closing: string; separator = ","): string =
  if items.len <= 1 and (items.len == 0 or '\n' notin items[0]):
    return opening & items.join("") & closing
  opening & "\n" & items.join(separator & "\n").indent(4) & "\n" & closing

proc plainName(name: string): bool =
  if name.len == 0 or name[0] notin {'a'..'z', 'A'..'Z', '_', '-'}: return false
  for i, c in name:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-'} and
        not (c == '?' and i == name.high): return false
  true

proc formatPath*(path: PathRef): string =
  if path.destinations.len > 0:
    var parts: seq[string]
    for dest in path.destinations:
      let text = formatPath(dest)
      parts.add(text[0 ..< text.high])
    return "[" & parts.join(", ") & "]:"
  for segment in path.keys:
    case segment.kind
    of psName:
      if result.len > 0 and not result.endsWith("/") and not result.endsWith("::"): result.add('.')
      if path.mode == pmSet and path.keys.len == 1 and not path.locator and not plainName(segment.name):
        result.add(quoteText(segment.name))
      else: result.add(segment.name)
    of psRoot: result.add('/')
    of psParent:
      if result.len > 0 and not result.endsWith("/") and not result.endsWith("::"): result.add('/')
      result.add("../")
    of psPwd: result.add("./")
    of psIdentity: result.add("::")
    of psIndex:
      let index = inlineCode(segment.expression)
      if result.endsWith(")"): result.add("[" & index & "]")
      else: result.add("(" & index & ")")
    of psFilter:
      let code = segment.expression
      var filter = inlineCode(code)
      if code.symbols.rows.len == 1 and code.symbols.rows[0].items.len > 1:
        let head = code.symbols.rows[0].items[0]
        if head.kind == vkPath and head.pathVal.keys.len == 1 and
            head.pathVal.keys[0].kind == psName and head.pathVal.keys[0].name == ".":
          filter = formatExpression(code.symbols.rows[0].items[1 .. ^1])
      result.add("[" & filter & "]")
    of psSlice: result.add("[" & inlineCode(segment.first) & ":" & inlineCode(segment.last) & "]")
  if path.options != nil: result.add("#(" & inlineCode(path.options) & ")")
  case path.mode
  of pmGet: discard
  of pmSet: result.add(':')
  of pmPipe: result = "|" & result
  of pmDelete: result = "~" & result
  of pmPost: result.add("<-")

proc floatSource(number: float): string =
  if number.classify in {fcNan, fcInf, fcNegInf}:
    raise newException(ValueError, "Non-finite numbers have no SLIP source literal")
  result = $number
  let exponent = result.find({'e', 'E'})
  if exponent >= 0:
    let power = parseInt(result[exponent + 1 .. ^1])
    let negative = result[0] == '-'
    let mantissa = result[ord(negative) ..< exponent]
    let dot = mantissa.find('.')
    let position = (if dot >= 0: dot else: mantissa.len) + power
    let digits = mantissa.replace(".", "")
    if position <= 0: result = "0." & repeat('0', -position) & digits
    elif position >= digits.len: result = digits & repeat('0', position - digits.len) & ".0"
    else: result = digits[0 ..< position] & "." & digits[position .. ^1]
    if negative: result = "-" & result
  elif '.' notin result: result.add(".0")

proc formatLogic(sig: SigRef): string =
  var members: seq[string]
  for member in sig.types:
    if member.kind == vkSig and member.sigVal.logic.len > 0:
      members.add("(" & formatLogic(member.sigVal) & ")")
    elif member.kind == vkPath: members.add(formatPath(member.pathVal))
    else: members.add(formatSource(member))
  members.join(" " & sig.logic & " ")

proc formatSource*(value: SlipValue): string =
  case value.kind
  of vkNone: "none"
  of vkBool: $value.boolVal
  of vkInt: $value.intVal
  of vkFloat: floatSource(value.floatVal)
  of vkString: quoteText(value.strVal)
  of vkIString: quoteText(value.strVal, '"')
  of vkBytes:
    var items: seq[string]
    for byte in value.strVal: items.add($ord(byte))
    formatBlock("u8#[", items, "]")
  of vkCode, vkGroup, vkListForm, vkDictForm:
    var items: seq[string]
    for row in value.codeVal.symbols.rows: items.add(formatExpression(row.items))
    case value.kind
    of vkGroup: "(" & items.join("; ") & ")"
    of vkCode: formatBlock("[", items, "]", ";")
    of vkDictForm: formatBlock("#{", items, "}")
    else: formatBlock(value.codeVal.streamType & "#[", items, "]")
  of vkPath:
    let path = formatPath(value.pathVal)
    if value.pathVal.quoted: "`" & path & "`" else: path
  of vkSig:
    let sig = value.sigVal
    if sig.logic.len > 0: return "{" & formatLogic(sig) & "}"
    var items: seq[string]
    for parameter in sig.params:
      var item = parameter.name
      if parameter.typed:
        let annotation = parameter.annotation
        let text = if annotation.kind == vkSig and annotation.sigVal.logic.len > 0:
            formatLogic(annotation.sigVal)
          elif annotation.scopeMetadata != nil:
            block:
              let name = metaGet(annotation.scopeMetadata, "name")
              if name.kind notin {vkString, vkIString}:
                raise newException(ValueError, "Anonymous prototype has no source name")
              name.strVal
          else: formatSource(annotation)
        item.add(": " & text)
      items.add(item)
    if sig.rest.len > 0: items.add(sig.rest & "...")
    var content = items.join(", ")
    if sig.guard != nil: content.add(" |where " & inlineCode(sig.guard))
    if sig.returnType.kind != vkNone: content.add(" -> " & formatSource(sig.returnType))
    "{" & content & "}"
  of vkTemplate:
    var content = ""
    for part in value.listVal.items:
      let text = if part.kind == vkCode: "{{" & inlineCode(part.codeVal) & "}}" else: part.strVal
      let quoted = quoteText(text, '"')
      content.add(quoted[1 .. ^2])
    "\"" & content & "\""
  of vkMultiSet:
    var paths: seq[string]
    for path in value.listVal.items:
      var text = formatPath(path.pathVal)
      if text.endsWith(":"): text.setLen(text.len - 1)
      paths.add(text)
    "[" & paths.join(", ") & "]:"
  of vkList:
    var items: seq[string]
    for item in value.listVal.items: items.add(formatSource(item))
    formatBlock("#[", items, "]")
  of vkDict:
    var items: seq[string]
    for key, item in value.dictVal.entries:
      let text = if key.kind == dkString: quoteText(key.strVal)
                 else: "(" & formatSource(keyValue(key)) & ")"
      items.add(text & ": " & formatSource(item))
    formatBlock("#{", items, "}")
  of vkScope:
    var items: seq[string]
    for key, item in value.scopeVal.bindings: items.add(quoteText(key) & ": " & formatSource(item))
    formatBlock("#{", items, "}")
  else: raise newException(ValueError, "Value has no SLIP source literal: " & $value.kind)
