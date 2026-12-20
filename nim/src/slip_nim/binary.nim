import std/[math, strutils]
import ./value

proc streamInteger(value: SlipValue): int =
  case value.kind
  of vkInt: value.intVal
  of vkBool: ord(value.boolVal)
  of vkString, vkIString:
    try: parseInt(value.strVal)
    except ValueError: raise newException(ValueError, "Invalid integer byte stream value")
  of vkFloat:
    let number = value.floatVal
    if number.classify in {fcNan, fcInf, fcNegInf} or
        number < low(int).float or number >= high(int).float:
      raise newException(ValueError, "Invalid integer byte stream value")
    number.int
  else: raise newException(ValueError, "Expected an integer byte stream value")

proc packBytes*(kind: string; values: seq[SlipValue]): SlipValue =
  if kind == "b1":
    var bytes = newString((values.len + 7) div 8)
    for i, value in values:
      if isTruthy(value): bytes[i div 8] = char(ord(bytes[i div 8]) or (1 shl (7 - i mod 8)))
    return bytesValue(bytes)
  let width = parseInt(kind[1 .. ^1])
  if width notin [8, 16, 32, 64] or kind[0] notin {'i', 'u', 'f'}:
    raise newException(ValueError, "Unknown byte stream type: " & kind)
  var bytes = newStringOfCap(values.len * (width div 8))
  for value in values:
    var bits: uint64
    if kind[0] == 'f':
      let number = case value.kind
        of vkInt: value.intVal.float
        of vkFloat: value.floatVal
        else: raise newException(ValueError, "Expected a number for byte stream")
      if width == 32:
        if number.classify notin {fcNan, fcInf, fcNegInf} and abs(number) > 3.4028234663852886e38:
          raise newException(ValueError, "Float32 byte stream value out of range")
        bits = cast[uint32](number.float32).uint64
      else: bits = cast[uint64](number)
    else:
      let number = streamInteger(value)
      if kind[0] == 'i' and width > 8 and width < sizeof(int) * 8:
        let limit = 1 shl (width - 1)
        if number < -limit or number >= limit:
          raise newException(ValueError, "Signed byte stream value out of range")
      bits = cast[uint64](number.int64)
    for i in 0 ..< width div 8: bytes.add(char((bits shr (8 * i)) and 255))
  bytesValue(bytes)
