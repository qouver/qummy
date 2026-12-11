## Multipart spill files are opened close-on-exec, so a handler that spawns a
## child process never hands it a writable descriptor to an upload temp file.

include qummy/multipart

when defined(posix):
  from std/posix import fcntl, F_GETFD, FD_CLOEXEC

  let tempDir = getTempDir() / ("qummy_cloexec_" & randomHex16())
  createDir(tempDir)
  try:
    let (path, f) = createTempSpillFile(tempDir)
    let flags = fcntl(getOsFileHandle(f), F_GETFD)
    f.close()
    discard tryRemoveFile(path)
    doAssert flags >= 0, "fcntl(F_GETFD) failed"
    doAssert (flags and FD_CLOEXEC) != 0, "spill file descriptor lacks FD_CLOEXEC"
  finally:
    removeDir(tempDir)
