version     = "0.15.1"
author      = "Ryan Oldenburg, Fredianto"
description = "Multithreaded HTTP 1.1 + WebSocket server (maintained fork of Mummy)"
license     = "MIT"

srcDir = "src"

requires "nim >= 2.4.2"
requires "qippy#7c4a0e7362169c20804508f20fc60485179d93b7"
requires "webby >= 0.2.1"
requires "crunchy >= 0.1.11"

taskRequires "test", "whisky >= 0.1.3"
taskRequires "test", "jsony >= 1.1.6"
