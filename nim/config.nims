import std/os

let defaultKoine = thisDir() / ".." / ".." / "koine" / "nim"
let koinePath = getEnv("KOINE_NIM_PATH", defaultKoine)

if not dirExists(koinePath):
  raise newException(IOError, "Koine Nim package not found: " & koinePath)

switch("path", thisDir() / "src")
switch("path", koinePath)
switch("define", "ssl")
