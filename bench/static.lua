-- Static-file scenarios for bench/paired_ab.sh. The scenario comes from the
-- SCENARIO env var, which paired_ab.sh exports.
--
--   plain  GET / with no Accept-Encoding: identity file, no sidecar probe
--   gzip   GET / with Accept-Encoding: gzip: index.html.gz when the server
--          has STATIC_GZIP=1, so the sidecar probe runs on every request

local scenario = os.getenv("SCENARIO") or "plain"

local valid = { plain = true, gzip = true }
if not valid[scenario] then
  error("static.lua: unknown scenario '" .. scenario ..
        "' (expected plain or gzip)")
end

if scenario == "gzip" then
  wrk.headers["Accept-Encoding"] = "gzip"
end
