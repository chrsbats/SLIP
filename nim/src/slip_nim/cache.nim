import std/[json, locks, marshal, os, sets, sha1, strutils, tables, tempfiles]
when defined(posix):
  import std/posix
  var noFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
import ./[ast, parser, value]
export parser.pipelineFingerprint

type CodeCache* = ref object
  memory: OrderedTable[string, string]
  guard: Lock
  parses*: int

proc newCodeCache*(): CodeCache =
  result = CodeCache()
  initLock(result.guard)

proc unbound(code: CodeRef): bool {.gcsafe.}
proc unbound(value: SlipValue): bool =
  case value.kind
  of vkNone, vkBool, vkInt, vkFloat, vkString, vkIString: true
  of vkCode, vkGroup, vkListForm, vkDictForm: value.codeVal != nil and unbound(value.codeVal)
  of vkSig:
    if value.sigVal == nil or not unbound(value.sigVal.guard) or not unbound(value.sigVal.returnType): return false
    for parameter in value.sigVal.params:
      if parameter == nil or not unbound(parameter.annotation): return false
    for item in value.sigVal.types:
      if not unbound(item): return false
    true
  of vkPath:
    if value.pathVal == nil or not unbound(value.pathVal.options): return false
    for destination in value.pathVal.destinations:
      if not unbound(SlipValue(kind: vkPath, pathVal: destination)): return false
    for key in value.pathVal.keys:
      if key.kind in {psIndex, psFilter} and not unbound(key.expression): return false
      if key.kind == psSlice and (not unbound(key.first) or not unbound(key.last)): return false
    true
  of vkTemplate, vkMultiSet:
    if value.listVal == nil: return false
    for item in value.listVal.items:
      if not unbound(item): return false
    true
  else: false

proc unbound(code: CodeRef): bool =
  if code == nil: return true
  if code.prepared != nil or code.original != nil or code.editedIn != nil or code.exposed: return false
  for row in code.rows:
    if row == nil: return false
    for value in row.items:
      if not unbound(value): return false
  true

proc validateNativeSyntax(node: JsonNode; references: var HashSet[BiggestInt]) {.gcsafe.}
proc validateReference(node: JsonNode; references: var HashSet[BiggestInt]) =
  if node.kind == JNull: return
  # Parser output is a tree. Native reference IDs must only define fresh objects.
  if node.kind != JArray or node.len != 2 or node[0].kind != JInt or node[1].kind != JObject:
    raise newException(ValueError, "Invalid symbolic cache reference")
  let identity = node[0].getBiggestInt
  if identity in references: raise newException(ValueError, "Aliased symbolic cache reference")
  references.incl(identity)
  validateNativeSyntax(node[1], references)

proc validateNativeSyntax(node: JsonNode; references: var HashSet[BiggestInt]) =
  # marshal can restore raw procedure pointers. Reject executable fields first.
  case node.kind
  of JObject:
    for name, child in node:
      if name in ["native", "arguments", "read", "refVal", "funcVal", "getVal",
                  "scopeVal", "dictVal", "pipeVal", "paramVal"]:
        raise newException(ValueError, "Executable value in symbolic Code cache")
      if name in ["prepared", "original", "editedIn"] and child.kind != JNull:
        raise newException(ValueError, "Prepared Code in symbolic cache")
      if name == "kind":
        let kind = child.getStr
        if kind notin ["vkNone", "vkBool", "vkInt", "vkFloat", "vkString", "vkIString",
            "vkCode", "vkGroup", "vkListForm", "vkDictForm", "vkSig", "vkPath",
            "vkTemplate", "vkMultiSet", "psName", "psRoot", "psParent", "psPwd",
            "psIdentity", "psIndex", "psSlice", "psFilter"]:
          raise newException(ValueError, "Invalid symbolic cache kind")
      if name in ["code", "codeVal", "sigVal", "pathVal", "listVal", "guard",
                  "options", "expression", "first", "last"]:
        validateReference(child, references)
      elif name in ["rows", "params", "destinations"]:
        if child.kind != JArray: raise newException(ValueError, "Invalid symbolic cache sequence")
        for reference in child: validateReference(reference, references)
      else: validateNativeSyntax(child, references)
  of JArray:
    for child in node: validateNativeSyntax(child, references)
  else: discard

proc restore(payload, key: string): CodeRef =
  let data = parseJson(payload)
  var references: HashSet[BiggestInt]
  validateNativeSyntax(data, references)
  let stored = to[tuple[key: string, code: CodeRef]]($data)
  if stored.key != key or stored.code == nil or not unbound(stored.code):
    raise newException(ValueError, "Invalid symbolic Code cache")
  stored.code

when defined(posix):
  proc nativeFlock(fd, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}

proc ownedDirectory(path: string): bool =
  if symlinkExists(path): return false
  createDir(path)
  when defined(posix):
    var info: Stat
    if stat(path.cstring, info) != 0 or info.st_uid != geteuid(): return false
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
  true

proc cacheRoot*(): string =
  let configured = getEnv("SLIP_CACHE_DIR", "\0")
  if configured == "": return
  if configured != "\0": expandTilde(configured)
  else: getEnv("XDG_CACHE_HOME", getHomeDir() / ".cache") / "slip"

proc cacheDirectory(): string =
  let root = cacheRoot()
  if root.len == 0: return
  let path = root / "transformed-nim"
  try:
    if not ownedDirectory(path) or not ownedDirectory(path / "artifacts") or
        not ownedDirectory(path / "paths"): return
    for kind, legacy in walkDir(root):
      if kind == pcDir and legacy.extractFilename.startsWith("transformed-v"):
        try: removeDir(legacy)
        except OSError: discard
    result = path
  except OSError, IOError: discard # Cache availability never determines valid-source loading.

proc writeAtomic(path, data: string): bool =
  var temporary = ""
  try:
    let (file, filename) = createTempFile(".slip-", "", path.parentDir)
    temporary = filename
    try:
      file.write(data)
      file.flushFile()
      when defined(posix):
        if fsync(cint(file.getFileHandle())) != 0: raiseOSError(osLastError())
    finally: file.close()
    moveFile(temporary, path)
    result = true
  except OSError, IOError: discard
  finally:
    if temporary.len > 0:
      try: removeFile(temporary)
      except OSError: discard

proc validKey(key: string): bool =
  key.len == 40 and key.allCharsInSet({'0'..'9', 'a'..'f', 'A'..'F'})

proc updateIndex(directory, filename, key: string) =
  let index = directory / "paths" / ($secureHash(filename) & ".index")
  var previous = ""
  try:
    if not symlinkExists(index): previous = readFile(index).strip()
  except IOError, OSError: discard
  if previous == key or not writeAtomic(index, key) or not validKey(previous): return
  try:
    for kind, path in walkDir(directory / "paths"):
      if kind == pcFile and path.endsWith(".index") and readFile(path).strip() == previous: return
    removeFile(directory / "artifacts" / (previous & ".json"))
  except IOError, OSError: discard # Retain an artifact if last-index inspection fails.

proc loadSource*(cache: CodeCache; path, source: string; parser: SlipParser): CodeRef =
  acquire(cache.guard)
  defer: release(cache.guard)
  let key = $secureHash(pipelineFingerprint(parser) & source)
  var directory = cacheDirectory()
  when defined(posix):
    var fd = -1.cint
    if directory.len > 0:
      fd = posix.open((directory / ".lock").cstring, O_CREAT or O_RDWR or noFollow, Mode(0o600))
      if fd < 0 or nativeFlock(fd, 2) != 0:
        if fd >= 0: discard posix.close(fd)
        fd = -1
        directory = ""
    defer:
      if fd >= 0:
        discard nativeFlock(fd, 8)
        discard posix.close(fd)
  else:
    directory = "" # Disk caching is best-effort where native locking is unavailable.
  let artifact = directory / "artifacts" / (key & ".json")
  var payload = ""
  var published = false
  if directory.len > 0:
    try:
      if not symlinkExists(artifact):
        payload = readFile(artifact)
        result = restore(payload, key)
        published = true
    except CatchableError, Defect: payload = ""
  if payload.len == 0:
    payload = cache.memory.getOrDefault(key)
    if payload.len == 0:
      if not parser.isLoaded: raise newException(ValueError, "Parser unavailable on a Code cache miss")
      let code = parseCode(parser, source)
      inc cache.parses
      if not unbound(code): raise newException(ValueError, "Parser returned executable Code")
      payload = $$(key: key, code: code)
    result = restore(payload, key)
  cache.memory.del(key)
  cache.memory[key] = payload
  if cache.memory.len > 128:
    var oldest = ""
    for name in cache.memory.keys:
      oldest = name
      break
    cache.memory.del(oldest)
  if directory.len > 0:
    if not published: discard writeAtomic(artifact, payload)
    updateIndex(directory, path, key)
  attachSource(result, source, path)

proc resolvedFile*(filename: string): string =
  if fileExists(filename) or dirExists(filename): expandFilename(filename)
  else: normalizedPath(absolutePath(filename))

proc loadCode*(cache: CodeCache; filename: string; parser: SlipParser): CodeRef =
  let path = resolvedFile(filename)
  cache.loadSource(path, readFile(path), parser)
