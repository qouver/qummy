version     = "0.14.0"
author      = "Ryan Oldenburg, Fredianto"
description = "Multithreaded HTTP 1.1 + WebSocket server (maintained fork of Mummy)"
license     = "MIT"

srcDir = "src"

requires "nim >= 2.4.2"
requires "qippy#c2ae0f132e8a5965b47d09efa97f9772a6541041"
requires "webby >= 0.2.1"
requires "crunchy >= 0.1.11"

taskRequires "test", "whisky >= 0.1.3"
taskRequires "test", "jsony >= 1.1.6"
