version       = "0.1.0"
author        = "Metrix updater"
description   = "Metrix Reader Gen 2 firmware updater (Web Bluetooth, nim js)"
license       = "MIT"
srcDir        = "src"
# No runtime deps beyond the Nim standard library.
requires "nim >= 2.2.12"

import std/[os, strutils]
task test, "run tier-1 native unit tests":
  for f in listFiles("tests"):
    let name = f.extractFilename
    if name.startsWith("test_") and name.endsWith(".nim"):
      exec "nim r --hints:off --warnings:off " & f
