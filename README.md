# dev-monitor

把 OpenWrt 路由器上指定设备的 Wi-Fi 上下线事件推送给 Home Assistant。

## 文件

| 文件 | 放到路由器 | 说明 |
|---|---|---|
| `shell/dev-monitor.sh` | `/usr/bin/dev-monitor.sh` | Shell 版主脚本，事件驱动，`chmod +x` |
| `shell/init.d/dev-monitor` | `/etc/init.d/dev-monitor` | Shell 版的 procd 服务 |
| `lua/dev-monitor.lua` | `/usr/bin/dev-monitor.lua` | Lua 版主脚本，订阅 hostapd 事件（没有 uloop 时自动轮询） |
| `lua/init.d/dev-monitor-lua` | `/etc/init.d/dev-monitor-lua` | Lua 版的 procd 服务 |
| `config.example.json` | `/etc/dev-monitor/config.json` | 两个版本共用 |

## 两个版本怎么选

- **Shell 版**：零依赖，走 `ubus subscribe` 事件，响应最快；逻辑绕，进程管理靠 shell
- **Lua 版**：同样订阅 `ubus` 事件（靠 `uloop`），代码短、JSON 干净；需要 `lua`、`libubus-lua`、`libubox-lua`、`luci-lua-runtime`、`nixio`（LuCI 机器一般都有）

两个版本的配置、webhook 格式、HA 侧自动化完全一样，可以随时换。

## 配置

```json
{
  "ha_url": "http://<ha_ip>:8123",
  "webhook_id": "你的_webhook_id",
  "check_interval": 120,
  "devices": [
    { "name": "phone", "mac": "aa:bb:cc:dd:ee:ff" },
    { "name": "watch", "mac": "11:22:33:44:55:66" }
  ]
}
```

- `check_interval`：兜底对账间隔（秒），默认 120。事件为主，这个只是防止漏事件
- `ifaces`：（Lua 版可选）要查的 hostapd 对象，如 `["hostapd.wl0-ap0"]`；不写就自动 `ubus list 'hostapd.*'`
- `devices[].name`：会原样出现在 webhook 的 `device` 字段里，用来在 HA 里区分是谁
- `devices[].mac`：小写，Wi-Fi MAC（不是蓝牙 MAC）
- `devices[].enabled`：（可选）写 `false` 就临时停用这台，不用删掉整条配置；日志会记一行 `skip disabled device`

## 部署

```sh
scp shell/dev-monitor.sh root@<router_ip>:/usr/bin/
scp config.example.json root@<router_ip>:/etc/dev-monitor/config.json
scp shell/init.d/dev-monitor root@<router_ip>:/etc/init.d/dev-monitor

ssh root@<router_ip>
chmod +x /usr/bin/dev-monitor.sh /etc/init.d/dev-monitor
/etc/init.d/dev-monitor enable
/etc/init.d/dev-monitor start
tail -f /tmp/dev-monitor.log
```

改完配置不用重启，`kill -HUP $(pidof dev-monitor.sh)` 即可重载。

Lua 版只要换两个文件：

```sh
scp lua/dev-monitor.lua root@<router_ip>:/usr/bin/
scp lua/init.d/dev-monitor-lua root@<router_ip>:/etc/init.d/dev-monitor-lua

ssh root@<router_ip>
chmod +x /usr/bin/dev-monitor.lua /etc/init.d/dev-monitor-lua
/etc/init.d/dev-monitor-lua enable
/etc/init.d/dev-monitor-lua start
```

## 推送格式

```json
{ "device": "phone", "mac": "aa:bb:cc:dd:ee:ff", "state": "online" }
```

`state` 只有 `online` / `offline`，且只在变化时推送。

## HA 侧自动化

```yaml
triggers:
  - trigger: webhook
    webhook_id: "你的_webhook_id"
    allowed_methods: [POST]
    local_only: true
actions:
  - choose:
      - conditions: "{{ trigger.json.device == 'phone' and trigger.json.state == 'online' }}"
        sequence:
          - action: switch.turn_on
            target:
              entity_id: switch.example_plug
      - conditions: "{{ trigger.json.device == 'phone' and trigger.json.state == 'offline' }}"
        sequence:
          - action: switch.turn_off
            target:
              entity_id: switch.example_plug
mode: queued
max: 10
```

多台设备共用一个 webhook，靠 `trigger.json.device` 分支。

## 排错

- 看日志：`tail -f /tmp/dev-monitor.log`
- 确认有事件源：`ubus list | grep hostapd`，有输出才是事件驱动
- 没有 hostapd ubus 对象时脚本自动退回 `iwinfo`，此时只有定时轮询，事件会延迟最多 `check_interval` 秒
- 路由器没有 curl 也没关系，脚本会自动用 `uclient-fetch` 或 `wget`
