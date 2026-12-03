-- Five API-mix scenarios for bench/run_api.sh. The scenario is arg[1] when
-- the wrk build provides script arguments, else the SCENARIO env var.
-- wg/wrk 4.x never sets a global `arg` (it hands script args to an
-- `init(args)` callback instead), so run_api.sh exports SCENARIO and the
-- env var is the path that works everywhere:
--
--   hello  GET /            26-byte body, the syscall floor
--   json   GET /json        ~1 KiB fixed JSON body, a typical API read
--   echo   POST /echo       fixed 4 KiB JSON body, request-body framing
--   mix    70/20/10 rotation of hello/json/echo per connection, counter-based
--          (not math.random) so runs are reproducible
--   churn  GET / with Connection: close, one connection per request
--
-- The echo body is generated once here, deterministically, so every run posts
-- the same 4096 bytes.

local scenario = (arg and arg[1]) or os.getenv("SCENARIO") or "hello"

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

local valid = { hello = true, json = true, echo = true, mix = true, churn = true }
if not valid[scenario] then
  error("api_mix.lua: unknown scenario '" .. scenario ..
        "' (expected hello, json, echo, mix or churn)")
end

function request()
  if scenario == "hello" then
    return wrk.format("GET", "/")
  elseif scenario == "json" then
    return wrk.format("GET", "/json")
  elseif scenario == "echo" then
    return wrk.format("POST", "/echo", echo_headers, echo_body)
  elseif scenario == "churn" then
    return wrk.format("GET", "/", churn_headers)
  end
  -- mix
  counter = counter + 1
  local slot = counter % 10
  if slot < 7 then
    return wrk.format("GET", "/")
  elseif slot < 9 then
    return wrk.format("GET", "/json")
  end
  return wrk.format("POST", "/echo", echo_headers, echo_body)
end

local non2xx = 0

function response(status, headers, body)
  if status < 200 or status >= 300 then
    non2xx = non2xx + 1
  end
end

function done(summary, latency, requests)
  if non2xx > 0 then
    io.stderr:write("api_mix.lua: " .. non2xx ..
                    " non-2xx responses in scenario " .. scenario .. "\n")
  end
end
