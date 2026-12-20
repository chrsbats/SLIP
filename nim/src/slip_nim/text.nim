import std/strutils

proc dedentText*(text: string): string =
  # Common-prefix indentation includes tabs; strutils.dedent only handles spaces.
  let lines = text.split('\n')
  var margin = ""
  var found = false
  for line in lines:
    var width = 0
    while width < line.len and line[width] in {' ', '\t'}: inc width
    if width == line.len: continue
    if not found:
      margin = line[0 ..< width]
      found = true
    else:
      var common = 0
      while common < min(margin.len, width) and margin[common] == line[common]: inc common
      margin.setLen(common)
  var output = newSeqOfCap[string](lines.len)
  for line in lines:
    if line.strip(chars = {' ', '\t'}).len == 0: output.add("")
    else: output.add(line[margin.len .. ^1])
  output.join("\n")

proc quoteText*(text: string; delimiter = '\''): string =
  result.add(delimiter)
  for character in text:
    case character
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    of '\t': result.add("\\t")
    of '\\': result.add("\\\\")
    else:
      if character == delimiter: result.add('\\')
      result.add(character)
  result.add(delimiter)

proc decodeBytes*(text: string): string =
  # UTF-8 replacement decoding is explicit at the binary-to-text boundary.
  var index = 0
  while index < text.len:
    let first = ord(text[index])
    if first < 128:
      result.add(text[index])
      inc index
      continue
    let width = if first in 0xC2 .. 0xDF: 2
                elif first in 0xE0 .. 0xEF: 3
                elif first in 0xF0 .. 0xF4: 4 else: 0
    if width == 0:
      result.add("�")
      inc index
      continue
    var consumed = 1
    while consumed < width and index + consumed < text.len:
      let byte = ord(text[index + consumed])
      if byte notin 0x80 .. 0xBF: break
      if consumed == 1 and ((first == 0xE0 and byte < 0xA0) or
          (first == 0xED and byte >= 0xA0) or (first == 0xF0 and byte < 0x90) or
          (first == 0xF4 and byte >= 0x90)): break
      inc consumed
    if consumed == width: result.add(text[index ..< index + width])
    else: result.add("�")
    index += consumed
