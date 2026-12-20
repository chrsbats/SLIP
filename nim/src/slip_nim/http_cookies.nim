import std/[options, strutils, tables, times, uri]
import cookiejar

type
  StoredCookie = object
    cookie: Cookie
    hostOnly: bool
    expires: float
  CookieStore* = ref object
    entries: OrderedTable[(string, string, string), StoredCookie]

proc storeCookies*(store: CookieStore; url: string; headers: seq[(string, string)]) =
  if store == nil: return
  let address = parseUri(url)
  let host = address.hostname.toLowerAscii()
  for (name, value) in headers:
    if name.toLowerAscii() != "set-cookie": continue
    var cookie: Cookie
    try: cookie = initCookie(value)
    except ValueError: continue # Ignore malformed server cookie headers.
    let hostOnly = cookie.domain.len == 0
    cookie.domain = if hostOnly: host else: cookie.domain.toLowerAscii()
    if cookie.domain.startsWith("."): cookie.domain = cookie.domain[1 .. ^1]
    if cookie.domain.endsWith(".") or
        (cookie.domain != host and not host.endsWith("." & cookie.domain)): continue
    if not cookie.path.startsWith("/"):
      let separator = address.path.rfind('/')
      cookie.path = if separator <= 0: "/" else: address.path[0 ..< separator]
    let key = (cookie.domain, cookie.path, cookie.name)
    var expires = 0.0
    if cookie.maxAge.isSome:
      if cookie.maxAge.get <= 0:
        store.entries.del(key)
        continue
      expires = epochTime() + cookie.maxAge.get.float
    elif cookie.expires.len > 0:
      try: expires = parse(cookie.expires, "ddd',' dd MMM yyyy HH:mm:ss 'GMT'", utc()).toTime.toUnixFloat
      except ValueError: discard
    store.entries[key] = StoredCookie(cookie: cookie, hostOnly: hostOnly, expires: expires)

proc cookieHeader*(store: CookieStore; url: string): string =
  if store == nil: return
  let address = parseUri(url)
  let host = address.hostname.toLowerAscii()
  let path = if address.path.len == 0: "/" else: address.path
  var parts: seq[string]
  for entry in store.entries.values:
    let cookie = entry.cookie
    if entry.expires > 0 and entry.expires <= epochTime(): continue
    if cookie.secure and address.scheme != "https": continue
    if host != cookie.domain and (entry.hostOnly or not host.endsWith("." & cookie.domain)): continue
    if not path.startsWith(cookie.path) or (path.len > cookie.path.len and
        not cookie.path.endsWith("/") and path[cookie.path.len] != '/'): continue
    parts.add(cookie.name & "=" & cookie.value)
  parts.join("; ")

proc requestHeaders*(store: CookieStore; url: string;
                     headers: seq[(string, string)]): seq[(string, string)] =
  result = headers
  for (name, value) in headers:
    if name.toLowerAscii() == "cookie": return
  let cookie = store.cookieHeader(url)
  if cookie.len > 0: result.add(("Cookie", cookie))
