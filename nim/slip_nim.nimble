import std/os

version = "0.1.0"
author = "Chris Bates"
description = "Native Nim SLIP interpreter and parser integration"
license = "MIT"
srcDir = "src"
binDir = "bin"
bin = @["slip"]
requires "nim >= 2.0.0"
requires "yaml == 2.2.1"
requires "toml_serialization == 0.2.20"
requires "chronos == 4.4.1"
requires "cookiejar == 0.3.1"

after build:
  let packageDir = thisDir()
  let output = packageDir / binDir
  mkDir(output / "grammar")
  for name in ["slip_grammar", "slip_path", "slip_sig"]:
    cpFile(packageDir / ".." / "grammar" / (name & ".yaml"),
           output / "grammar" / (name & ".yaml"))
  let koineDir = getEnv("KOINE_NIM_PATH", packageDir / ".." / ".." / "koine" / "nim")
  let library = when defined(windows): "koine.dll"
                elif defined(macosx): "libkoine.dylib"
                else: "libkoine.so"
  cpFile(koineDir / "koine" / library, output / library)
