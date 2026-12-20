import std/[encodings, httpclient, json, math, os, strtabs, strutils, tables, uri, xmlparser, xmltree]
import ./[codecs, core, http_cookies, text, value]

type
  HttpRequest* = object
    verb*: HttpMethod
    url*, body*: string
    headers*: seq[(string, string)]
    timeout*: int # -1 retains an injected client's default.
    retries*: int
    backoff*: float
    full*: bool
  HttpReply* = object
    status*: int
    body*, failure*: string
    headers*: seq[(string, string)]

proc mediaFormat*(contentType: string): string =
  let media = contentType.toLowerAscii()
  for name in ["json", "yaml", "toml", "xml"]:
    if name in media: return name
  if "html" in media: return "xml"

proc xmlValue(node: XmlNode): SlipValue =
  result = dictValue()
  if node.attrs != nil:
    for key, text in node.attrs: dictSet(result.dictVal, stringValue("@" & key), stringValue(text))
  var text = ""
  for child in node:
    case child.kind
    of xnElement:
      let key = stringValue(child.tag)
      let item = xmlValue(child)
      if dictHas(result.dictVal, key):
        let old = dictGet(result.dictVal, key)
        if old.kind == vkList: old.listVal.items.add(item)
        else: dictSet(result.dictVal, key, listValue(@[old, item]))
      else: dictSet(result.dictVal, key, item)
    of xnText, xnVerbatimText, xnCData: text.add(child.text)
    else: discard
  text = text.strip()
  if result.dictVal.entries.len == 0:
    return if text.len == 0: noneValue() else: stringValue(text)
  if text.len > 0: dictSet(result.dictVal, stringValue("#text"), stringValue(text))

proc decodeXml(text: string): SlipValue =
  var node: XmlNode
  # The string overload documents XmlError; abstract Stream effects are broader.
  {.cast(raises: [CatchableError]).}:
    node = parseXml(text)
  result = dictValue()
  dictSet(result.dictVal, stringValue(node.tag), xmlValue(node))

proc xmlElement(name: string; value: SlipValue): XmlNode =
  result = newElement(name)
  if value.kind in {vkDict, vkScope}:
    let entries = jsonData(value)
    for key, item in entries:
      if key.startsWith("@"):
        if result.attrs == nil: result.attrs = newStringTable()
        result.attrs[key[1 .. ^1]] = display(fromJson(item))
      elif key == "#text": result.add(newText(display(fromJson(item))))
      elif item.kind == JArray:
        for child in item: result.add(xmlElement(key, fromJson(child)))
      else: result.add(xmlElement(key, fromJson(item)))
  elif value.kind != vkNone: result.add(newText(display(value)))

proc encodeXml(value: SlipValue): string =
  if value.kind == vkList:
    let root = newElement("root")
    for item in value.listVal.items: root.add(xmlElement("item", item))
    return $root
  if value.kind notin {vkDict, vkScope}: return $xmlElement("root", value)
  let data = jsonData(value)
  if data.len != 1: raise newException(ValueError, "XML requires one root element")
  for name, item in data: return $xmlElement(name, fromJson(item))

proc prepareHttp*(verb: HttpMethod; url: string; config: DictRef;
                  value = noneValue()): HttpRequest =
  result = HttpRequest(verb: verb, url: url, retries: 2, backoff: 0.2, timeout: -1)
  if '\r' in url or '\n' in url: raise newException(ValueError, "Invalid HTTP locator")
  if dictHas(config, stringValue("full")) or dictHas(config, stringValue("lite")):
    raise newException(ValueError, "Use response-mode: `full`, not legacy response flags")
  let mode = metaGet(config, "response-mode")
  if mode.kind != vkNone:
    if formatName(mode).strip(chars = {' ', '`'}).toLowerAscii() != "full":
      raise newException(ValueError, "HTTP response-mode only supports `full`")
    result.full = true
  let retries = metaGet(config, "retries")
  if retries.kind != vkNone:
    if retries.kind != vkInt: raise newException(ValueError, "HTTP retries must be an integer")
    result.retries = retries.intVal
  let backoff = metaGet(config, "backoff")
  if backoff.kind != vkNone:
    result.backoff = case backoff.kind
      of vkInt: backoff.intVal.float
      of vkFloat: backoff.floatVal
      else: raise newException(ValueError, "HTTP backoff must be a number")
  if result.retries < 0 or result.backoff < 0 or result.backoff.classify in {fcNan, fcInf, fcNegInf}:
    raise newException(ValueError, "HTTP retries and backoff must be finite and non-negative")
  let timeout = metaGet(config, "timeout")
  if timeout.kind != vkNone:
    let seconds = case timeout.kind
      of vkInt: timeout.intVal.float
      of vkFloat: timeout.floatVal
      else: raise newException(ValueError, "HTTP timeout must be a number")
    if seconds <= 0 or seconds.classify in {fcNan, fcInf, fcNegInf}:
      raise newException(ValueError, "HTTP timeout must be finite and positive")
    result.timeout = int(seconds * 1000)
  let headers = metaGet(config, "headers")
  if headers.kind != vkNone:
    if headers.kind != vkDict: raise newException(ValueError, "HTTP headers must be a dict")
    for key, item in headers.dictVal.entries:
      result.headers.add((keyName(keyValue(key)), display(item)))
  let params = metaGet(config, "params")
  if params.kind != vkNone:
    if params.kind != vkDict: raise newException(ValueError, "HTTP params must be a dict")
    var pairs: seq[(string, string)]
    for key, item in params.dictVal.entries:
      let name = keyName(keyValue(key))
      if item.kind == vkList:
        for value in item.listVal.items: pairs.add((name, display(value)))
      else: pairs.add((name, display(item)))
    var parsed = parseUri(url)
    let query = encodeQuery(pairs)
    if parsed.query.len > 0 and query.len > 0: parsed.query.add('&')
    parsed.query.add(query)
    result.url = $parsed
  var contentType = metaGet(config, "content-type")
  if contentType.kind == vkNone: contentType = metaGet(config, "content_type")
  let media = if contentType.kind == vkNone: "" else: display(contentType)
  if verb in {HttpPut, HttpPost}:
    let format = mediaFormat(media)
    if format.len > 0:
      try: result.body = if format == "xml": encodeXml(value) else: serializeValue(format, value)
      except CatchableError: result.body = display(value) # Documented wire-payload fallback.
    else: result.body = if value.kind == vkBytes: value.strVal else: display(value)
    var configured = false
    for header in result.headers:
      configured = configured or header[0].toLowerAscii() == "content-type"
    if not configured:
      result.headers.add(("Content-Type", if media.len > 0: media else: "text/plain; charset=utf-8"))
  elif verb != HttpGet and media.len > 0: result.headers.add(("Content-Type", media))

proc sendHttp*(client: HttpClient; request: HttpRequest; cookies: CookieStore = nil): HttpReply =
  let timeout = client.timeout
  if request.timeout >= 0: client.timeout = request.timeout
  defer: client.timeout = timeout
  for attempt in 0 .. request.retries:
    try:
      let response = client.request(request.url, request.verb, body = request.body,
                                    headers = newHttpHeaders(cookies.requestHeaders(request.url, request.headers)))
      result.status = response.code.int
      result.body = response.body
      for name, value in response.headers: result.headers.add((name.toLowerAscii(), value))
      cookies.storeCookies(request.url, result.headers)
      return
    except CatchableError as error:
      if attempt == request.retries:
        result.failure = error.msg
        return
      sleep(int(request.backoff * pow(2.0, attempt.float) * 1000))

proc httpFailure(request: HttpRequest; reply: HttpReply; data: SlipValue): ref SlipFailure =
  let message = if reply.failure.len > 0: reply.failure
                else: "HTTP " & $reply.status & " for " & request.url
  result = newException(SlipFailure, message)
  result.code = "http-error"
  result.data = data
  let error = dictValue()
  result.error = error
  for field in [("kind", pathValue("protocol")), ("code", pathValue("http-error")),
                ("protocol", pathValue("http")), ("message", stringValue(message)),
                ("data", data), ("protocol-status", if reply.status == 0: noneValue() else: intValue(reply.status))]:
    dictSet(error.dictVal, stringValue(field[0]), field[1])
  let meta = dictValue()
  dictSet(error.dictVal, stringValue("meta"), meta)
  dictSet(meta.dictVal, stringValue("url"), stringValue(request.url))
  dictSet(meta.dictVal, stringValue("method"), stringValue($request.verb))
  if reply.headers.len > 0:
    let headers = dictValue()
    for (name, value) in reply.headers: dictSet(headers.dictVal, stringValue(name), stringValue(value))
    dictSet(meta.dictVal, stringValue("headers"), headers)

proc finishHttp*(request: HttpRequest; reply: HttpReply): SlipValue {.raises: [CatchableError].} =
  if reply.failure.len > 0: raise httpFailure(request, reply, noneValue())
  var contentType = ""
  for (name, value) in reply.headers:
    if name == "content-type": contentType = value
  var text = decodeBytes(reply.body)
  for item in contentType.split(';'):
    let part = item.strip()
    if part.toLowerAscii().startsWith("charset="):
      try: text = convert(reply.body, "UTF-8", part[8 .. ^1].strip(chars = {' ', '\'', '"'}))
      except CatchableError: discard # Keep replacement UTF-8 if the charset is unavailable.
  result = stringValue(text)
  var format = mediaFormat(contentType)
  if format.len == 0:
    let prefix = text.strip()
    if prefix.startsWith("{") or prefix.startsWith("["): format = "json"
    elif prefix.startsWith("<"): format = "xml"
  try:
    if format == "xml": result = decodeXml(text)
    elif format.len > 0: result = decodeStructured(format, text)
  except CatchableError:
    if format == "json":
      try: result = decodeStructured("yaml", text)
      except CatchableError: discard # Wire decoding explicitly falls back to text.
  if request.full:
    let body = result
    result = dictValue()
    let meta = dictValue()
    let headers = dictValue()
    for (name, value) in reply.headers: dictSet(headers.dictVal, stringValue(name), stringValue(value))
    dictSet(meta.dictVal, stringValue("headers"), headers)
    for field in [("status", intValue(reply.status)), ("value", body), ("meta", meta)]:
      dictSet(result.dictVal, stringValue(field[0]), field[1])
  elif reply.status notin 200 .. 299: raise httpFailure(request, reply, result)
