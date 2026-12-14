version     = "0.14.0"
author      = "Ryan Oldenburg, Fredianto"
description = "Multithreaded HTTP 1.1 + WebSocket server (maintained fork of Mummy)"
license     = "MIT"

srcDir = "src"

requires "nim >= 2.4.2"
requires "zippy#e41dfa36a19d739a2be7493211decadbe451031d"
requires "webby >= 0.2.1"
requires "crunchy >= 0.1.11"

taskRequires "test", "whisky >= 0.1.3"
taskRequires "test", "jsony >= 1.1.6"
