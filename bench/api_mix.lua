-- Six API-mix scenarios for bench/run_api.sh. The scenario comes from the
-- SCENARIO env var, which run_api.sh exports: wrk 4.x never sets a global `arg`.
--
--   hello     GET /            26-byte body, the syscall floor
--   json      GET /json        ~1 KiB fixed JSON body, a typical API read
--   echo      POST /echo       fixed 4 KiB JSON body, request-body framing
--   mix       70/20/10 rotation of hello/json/echo per connection, counter-based
--             (not math.random) so runs are reproducible
--   pipeline  16 GET / requests pipelined per connection in one write
--   churn     GET / with Connection: close, one connection per request
--
-- The echo body is generated once here, deterministically, so every run posts
-- the same 4096 bytes.

local pipeline_depth = 16 -- depth 16: one batch of sixteen GET / requests per connection

local scenario = os.getenv("SCENARIO") or "hello"

local echo_body = (function()
  local prefix = '{"data":"'
  local suffix = '"}'
  local pat = "abcdefghijklmnopqrstuvwxyz0123456789"
  local pad_len = 4096 - #prefix - #suffix
  local pad = string.rep(pat, math.ceil(pad_len / #pat)):sub(1, pad_len)
  return prefix .. pad .. suffix
end)()

local echo_headers = { ["Content-Type"] = "application/json" }
local churn_headers = { ["Connection"] = "close" }

-- Per-thread request counter for `mix`: each wrk thread has its own Lua
-- state, so this rotates 7x hello, 2x json, 1x echo per connection thread.
local counter = 0

local valid = { hello = true, json = true, echo = true, mix = true,
                pipeline = true, churn = true }
if not valid[scenario] then
  error("api_mix.lua: unknown scenario '" .. scenario ..
        "' (expected hello, json, echo, mix, pipeline or churn)")
end

-- Request strings are built once per wrk thread in init(), not per request:
-- wrk.format rebuilds the whole buffer, including the 4 KiB echo body.
local formatted = {}

function init(args)
  formatted.root = wrk.format("GET", "/")
  formatted.json = wrk.format("GET", "/json")
  formatted.echo = wrk.format("POST", "/echo", echo_headers, echo_body)
  formatted.churn = wrk.format("GET", "/", churn_headers)
  formatted.pipeline = string.rep(formatted.root, pipeline_depth)
end

function request()
  if scenario == "hello" then
    return formatted.root
  elseif scenario == "json" then
    return formatted.json
  elseif scenario == "echo" then
    return formatted.echo
  elseif scenario == "pipeline" then
    return formatted.pipeline
  elseif scenario == "churn" then
    return formatted.churn
  end
  -- mix
  counter = counter + 1
  local slot = counter % 10
  if slot < 7 then
    return formatted.root
  elseif slot < 9 then
    return formatted.json
  end
  return formatted.echo
end

-- wrk counts non-2xx and 3xx responses per thread; `response()` would marshal
-- every body into Lua on the hot path, so the summary is the source of truth.
function done(summary, latency, requests)
  if summary.errors.status > 0 then
    io.stderr:write("api_mix.lua: " .. summary.errors.status ..
                    " non-2xx or 3xx responses in scenario " .. scenario .. "\n")
  end
end
