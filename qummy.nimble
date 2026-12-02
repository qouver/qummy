version     = "0.10.1"
author      = "Ryan Oldenburg, Fredianto"
description = "Multithreaded HTTP 1.1 + WebSocket server (maintained fork of Mummy)"
license     = "MIT"

srcDir = "src"

requires "nim >= 2.2.6"
requires "zippy >= 0.10.20"
requires "webby >= 0.2.1"
requires "crunchy >= 0.1.11"

taskRequires "test", "whisky >= 0.1.3"
taskRequires "test", "jsony >= 1.1.6"
