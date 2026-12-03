#!/usr/bin/lua
-- ============================================================
-- dev-monitor.lua —— 监听路由器 Wi-Fi 关联变化，把设备上下线推给 HA webhook
--
-- 模式：订阅 hostapd.* 事件（uloop），事件来了立刻对账，另有定期兜底对账
--
-- 配置：/etc/dev-monitor/config.json（可用 $1 覆盖）
-- 日志：/tmp/dev-monitor.log
-- 依赖：lua5.1、libubus-lua(ubus)、libubox-lua(uloop)、luci-lua-runtime(luci.jsonc)、nixio
-- ============================================================

local ubus  = require "ubus"
local jsonc = require "luci.jsonc"
local nixio = require "nixio"
local fs    = require "nixio.fs"
local uloop = require "uloop"

local CONF      = arg[1] or "/etc/dev-monitor/config.json"
local LOG_FILE  = "/tmp/dev-monitor.log"
local STATE_DIR = "/tmp/dev-monitor"
local LOG_MAX   = 256 * 1024
local MAC_PAT   = "^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$"
local DEBOUNCE  = 600 -- 事件防抖（毫秒），连续变化合并成一次对账

fs.mkdirr(STATE_DIR)

local function log(fmt, ...)
    local msg = string.format(fmt, ...)
    local f = io.open(LOG_FILE, "a")
    if f then
        f:write(os.date("%F %T") .. " " .. msg .. "\n")
        f:close()
    end
    local st = fs.stat(LOG_FILE)
    if st and st.size and st.size > LOG_MAX then
        local data = fs.readfile(LOG_FILE) or ""
        fs.writefile(LOG_FILE, data:sub(-100000))
    end
end

-- ---------- 配置 ----------
local cfg
local devices, ifaces = {}, {}

local function load_config(path)
    local raw = fs.readfile(path)
    if not raw then error("读不到配置 " .. path) end
    local c = jsonc.parse(raw)
    if type(c) ~= "table" then error("配置不是合法 JSON") end
    if not c.ha_url or not c.webhook_id then error("配置缺 ha_url / webhook_id") end
    if not tostring(c.ha_url):match("^http://") then error("只支持 http://（路由上没有 TLS 库）") end
    cfg = c
    cfg.check_interval = tonumber(c.check_interval) or 120

    devices = {}
    for _, d in ipairs(c.devices or {}) do
        -- "enabled": false → 临时停用，不必删配置
        if d.enabled == false then
            log("skip disabled device: %s", tostring(d.name or d.mac))
        else
            local mac = tostring(d.mac or ""):lower()
            if mac:match(MAC_PAT) then
                devices[#devices + 1] = { name = tostring(d.name or "device"), mac = mac }
            else
                log("skip invalid mac: %s", tostring(d.mac))
            end
        end
    end
    if #devices == 0 then error("配置里没有一个合法的 mac") end

    ifaces = {}
    if type(c.ifaces) == "table" and #c.ifaces > 0 then
        for _, i in ipairs(c.ifaces) do ifaces[#ifaces + 1] = tostring(i) end
    else
        local p = io.popen("ubus list 'hostapd.*' 2>/dev/null")
        if p then
            for line in p:lines() do ifaces[#ifaces + 1] = line end
            p:close()
        end
    end
    if #ifaces == 0 then error("没有找到 hostapd.* 接口，请在配置里写 ifaces") end
end

-- ---------- HTTP ----------
local function parse_url(u)
    local host, port, path = u:match("^http://([^:/]+):(%d+)(/.*)$")
    if not host then
        host, path = u:match("^http://([^:/]+)(/.*)$")
        port = "80"
    end
    if not host then return nil end
    return host, tonumber(port), path
end

local function http_post(url, body)
    local host, port, path = parse_url(url)
    if not host then return nil, "url 解析失败" end
    local s = nixio.socket("inet", "stream")
    s:setopt("socket", "sndtimeo", 5)
    s:setopt("socket", "rcvtimeo", 5)
    local ok, err = s:connect(host, port)
    if not ok then s:close() return nil, tostring(err) end
    local req = table.concat({
        "POST " .. path .. " HTTP/1.1",
        "Host: " .. host .. ":" .. port,
        "Content-Type: application/json",
        "Content-Length: " .. #body,
        "Connection: close",
        "",
        body,
    }, "\r\n")
    local sent, serr = s:send(req)
    if not sent then s:close() return nil, tostring(serr) end
    local resp = s:recv(256) or ""
    s:close()
    return resp:match("^HTTP/%d%.%d%s+(%d+)") or "ERR"
end

local function push(name, mac, state)
    local body = jsonc.stringify({ device = name, mac = mac, state = state })
    local code, err = http_post(cfg.ha_url .. "/api/webhook/" .. cfg.webhook_id, body)
    log("push %s %s http=%s%s", name, state, tostring(code), err and (" err=" .. err) or "")
end

-- ---------- ubus ----------
local conn
local function get_conn()
    if conn then return conn end
    local ok, c = pcall(ubus.connect)
    if ok and c then conn = c end
    return conn
end

local function mac_online(mac)
    local c = get_conn()
    if not c then return nil end
    for _, iface in ipairs(ifaces) do
        local ok, res = pcall(c.call, c, iface, "get_clients", {})
        if not ok or res == nil then
            log("ubus call failed: %s", tostring(iface))
            conn = nil -- 连接坏了，下一轮重连，状态判为未知不推送
            return nil
        end
        if type(res) == "table" and type(res.clients) == "table" then
            -- clients 可能是数组（[1]={mac=...}）也可能是以 MAC 为 key 的对象
            for k, v in pairs(res.clients) do
                local m
                if type(v) == "table" and type(v.mac) == "string" then
                    m = v.mac
                elseif type(k) == "string" then
                    m = k
                end
                if m and m:lower() == mac then
                    return true
                end
            end
        end
    end
    return false
end

-- ---------- 状态与对账 ----------
local function state_file(mac)
    return STATE_DIR .. "/" .. mac:gsub(":", "") .. ".state"
end

local function read_state(mac)
    local v = fs.readfile(state_file(mac))
    return v and v:match("%S+")
end

local function write_state(mac, v)
    fs.writefile(state_file(mac), v .. "\n")
end

local function sync_all()
    for _, d in ipairs(devices) do
        local online = mac_online(d.mac)
        if online ~= nil then
            local new = online and "online" or "offline"
            local old = read_state(d.mac)
            if new ~= old then
                write_state(d.mac, new)
                log("state %s: %s -> %s", d.name, old or "none", new)
                push(d.name, d.mac, new)
            end
        else
            log("state unknown: %s (ubus 查询失败，本轮不推)", d.name)
        end
    end
end

local function safe_sync(why)
    local ok, err = pcall(sync_all)
    if not ok then log("sync error (%s): %s", tostring(why), tostring(err)) end
end

-- ---------- 主流程 ----------
load_config(CONF)
log("start lua, ifaces=[%s], %d device(s), interval=%ss",
    table.concat(ifaces, " "), #devices, tostring(cfg.check_interval))
safe_sync("startup")

uloop.init()

-- 兜底：定期全量对账。这个版本的 uloop 没有 interval，用一次性 timer 自己续期
local poll_timer
poll_timer = uloop.timer(function()
    safe_sync("timer")
    poll_timer:set(cfg.check_interval * 1000)
end, cfg.check_interval * 1000)

-- 事件订阅 + 防抖：一串事件只对账一次
local pending = false
local function on_event()
    if pending then return end
    pending = true
    uloop.timer(function()
        pending = false
        safe_sync("event")
    end, DEBOUNCE)
end

local c = get_conn()
if not c then
    log("FATAL ubus 连不上")
    os.exit(1)
end
c:subscribe("hostapd.*", { notify = function(msg, name) on_event() end })

log("entering uloop")
uloop.run()
log("uloop exited, restart in 10s")
nixio.sleep(10)
os.exit(1) -- 交给 procd 重启
