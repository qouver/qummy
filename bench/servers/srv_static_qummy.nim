## Static-file benchmark server: GET / answers STATIC_DIR/index.html through
## staticDirHandler. STATIC_GZIP=1 also enables the .gz sidecar probe, which
## runs only for requests that send Accept-Encoding: gzip (see bench/static.lua).

import qummy, qummy/static_files, std/[os, strutils], ./qummy_bench_config

var cfg = defaultStaticDirConfig()
cfg.precompressedGzip = getEnv("STATIC_GZIP") == "1"
let handler = staticDirHandler(getEnv("STATIC_DIR", "/bench/static"), "/", cfg)

let server = newServer(handler, config = benchQummyConfig())
server.serve(Port(parseInt(getEnv("PORT", "8080"))))
