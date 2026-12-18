version     = "0.14.2"
author      = "Ryan Oldenburg, Fredianto"
description = "Multithreaded HTTP 1.1 + WebSocket server (maintained fork of Mummy)"
license     = "MIT"

srcDir = "src"

requires "nim >= 2.4.2"
requires "qippy#2e9110652dea36ac2f4b7e111e152e3150ef3848"
requires "webby >= 0.2.1"
requires "crunchy >= 0.1.11"

taskRequires "test", "whisky >= 0.1.3"
taskRequires "test", "jsony >= 1.1.6"
