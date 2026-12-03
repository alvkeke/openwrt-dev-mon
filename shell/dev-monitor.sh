#!/bin/sh
# ============================================================
# dev-monitor —— 监听路由器上指定设备的 Wi-Fi 上下线，推送到 Home Assistant
#
# 配置文件：/etc/dev-monitor/config.json（可用 $1 覆盖）
# 日志：    /tmp/dev-monitor.log
# 状态：    /tmp/dev-monitor/*.state
#
# 依赖：ubus（OpenWrt 自带）；解析 JSON 用 jsonfilter（自带）或 jq
#       HTTP 用 curl / uclient-fetch / wget（任一即可）
#
# 启动：  /etc/init.d/dev-monitor start
# 重载：  kill -HUP $(pidof dev-monitor.sh)
# ============================================================

CONF="${1:-/etc/dev-monitor/config.json}"
LOG_FILE=/tmp/dev-monitor.log
STATE_DIR=/tmp/dev-monitor
LOG_MAX=262144          # 256K，超过就截断
LOCK_DIR=/tmp/dev-monitor.lock

mkdir -p "$STATE_DIR"

log() {
    echo "$(date '+%F %T') $*" >>"$LOG_FILE"
    size=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0)
    if [ "$size" -gt "$LOG_MAX" ] 2>/dev/null; then
        tail -c 100000 "$LOG_FILE" >"$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi
}

die() { log "FATAL $*"; echo "$*" >&2; exit 1; }

# ---------- JSON 读取（jsonfilter 优先，其次 jq）----------
jget() {   # $1 = jsonfilter 表达式
    if command -v jsonfilter >/dev/null 2>&1; then
        jsonfilter -i "$CONF" -e "$1" 2>/dev/null
    elif command -v jq >/dev/null 2>&1; then
        case "$1" in
            '@.devices[*].name') jq -r '.devices[]?.name // empty' "$CONF" ;;
            '@.devices[*].mac')  jq -r '.devices[]?.mac  // empty' "$CONF" ;;
            '@.'*)               jq -r ".${1#@.}" "$CONF" 2>/dev/null ;;
        esac
    else
        die "需要 jsonfilter 或 jq 来解析 $CONF"
    fi
}

HA_URL=""
WEBHOOK_ID=""
CHECK_INTERVAL=120
DEVICE_LIST=""          # 每行: name<TAB>mac

load_config() {
    [ -r "$CONF" ] || die "读不到配置文件 $CONF"

    HA_URL=$(jget '@.ha_url' | head -n1)
    WEBHOOK_ID=$(jget '@.webhook_id' | head -n1)
    interval=$(jget '@.check_interval' | head -n1)
    case "$interval" in ''|*[!0-9]*) interval="" ;; esac
    CHECK_INTERVAL=${interval:-120}

    [ -n "$HA_URL" ] || die "配置缺 ha_url"
    [ -n "$WEBHOOK_ID" ] || die "配置缺 webhook_id"
    [ "$(jget '@.devices[*].mac' | wc -l)" -gt 0 ] || die "配置里 devices 为空"

    jget '@.devices[*].name' >"$STATE_DIR/.names"
    jget '@.devices[*].mac' >"$STATE_DIR/.macs"
    DEVICE_LIST=$(paste "$STATE_DIR/.names" "$STATE_DIR/.macs" | awk -F'\t' 'tolower($2) ~ /^[0-9a-f:]{17}$/ {print}')

    [ -n "$DEVICE_LIST" ] || die "没有一个合法的 mac 地址"
    log "config loaded: $(echo "$DEVICE_LIST" | wc -l) device(s), interval=${CHECK_INTERVAL}s"
}

# ---------- Wi-Fi 接口与关联状态 ----------
ap_ifaces() { ubus list 2>/dev/null | grep '^hostapd\.'; }

mac_online() {   # $1 = mac
    mac=$(echo "$1" | tr 'A-Z' 'a-z')
    ifaces=$(ap_ifaces)
    if [ -n "$ifaces" ]; then
        for o in $ifaces; do
            ubus call "$o" get_clients 2>/dev/null | grep -qi "$mac" && return 0
        done
        return 1
    fi
    # 没有 hostapd ubus 对象时退回 iwinfo（只能轮询，无事件）
    for i in $(iwinfo 2>/dev/null | awk '/ESSID/{print $1}'); do
        iwinfo "$i" assoclist 2>/dev/null | grep -qi "$mac" && return 0
    done
    return 1
}

# ---------- HTTP POST ----------
post_json() {   # $1 = payload
    payload="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -s -m 5 -o /dev/null -w '%{http_code}' \
             -H 'Content-Type: application/json' -d "$payload" \
             "$HA_URL/api/webhook/$WEBHOOK_ID"
    elif command -v uclient-fetch >/dev/null 2>&1; then
        uclient-fetch -q -O /dev/null --post-data="$payload" \
             --header='Content-Type: application/json' \
             "$HA_URL/api/webhook/$WEBHOOK_ID" >/dev/null 2>&1 && echo 200 || echo ERR
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O /dev/null --post-data="$payload" \
             --header='Content-Type: application/json' \
             "$HA_URL/api/webhook/$WEBHOOK_ID" >/dev/null 2>&1 && echo 200 || echo ERR
    else
        echo NO_HTTP_CLIENT
    fi
}

push() {        # $1 = name, $2 = mac, $3 = online|offline
    payload="{\"device\":\"$1\",\"mac\":\"$2\",\"state\":\"$3\"}"
    code=$(post_json "$payload")
    log "push $1 $3 http=$code"
}

# ---------- 单设备对账 ----------
sync_one() {    # $1 = name, $2 = mac
    sf="$STATE_DIR/$(echo "$2" | tr -d ':').state"
    new=offline
    mac_online "$2" && new=online
    old=$(cat "$sf" 2>/dev/null)
    if [ "$new" != "$old" ]; then
        echo "$new" >"$sf"
        log "state $1: ${old:-none} -> $new"
        push "$1" "$2" "$new"
    fi
}

sync_all() {
    mkdir "$LOCK_DIR" 2>/dev/null || return 0
    echo "$DEVICE_LIST" | while IFS='	' read -r name mac; do
        [ -n "$mac" ] && sync_one "$name" "$mac"
    done
    rmdir "$LOCK_DIR" 2>/dev/null
}

# ---------- 启动 ----------
trap 'log "reload config"; load_config; sync_all' HUP

load_config
log "start, ifaces=[$(ap_ifaces | tr '\n' ' ')]"
sync_all

# 兜底：定时全量对账
( while :; do sleep "$CHECK_INTERVAL"; sync_all; done ) &

# 事件驱动主循环
if ubus -h 2>&1 | grep -q subscribe; then
    log "mode=ubus subscribe"
    ubus subscribe 'hostapd.*' 2>/dev/null | while read -r line; do
        sleep 1; sync_all
    done
else
    log "mode=ubus listen"
    ubus listen hostapd 2>/dev/null | while read -r line; do
        sleep 1; sync_all
    done
fi

log "subscribe exited, restart in 10s"
sleep 10
exec "$0"
