# OpenWrt 25.12 `ipratelimit` & `luci-app-ipratelimit`

OpenWrt 25.12 每 IP 网速监控与自动/手动限速插件（基于 `ucode`、`nftables`、`tc` HTB/fq_codel 与 LuCI 客户端 JS）。

## 目录结构

- `ipratelimit/`：核心后端守护进程（`ipratelimitd`）、`ucode` 模块、`procd` init 脚本、`fw4` hotplug 与包 `Makefile`
- `luci-app-ipratelimit/`：LuCI Web 前端视图（`monitor.js`、`settings.js`、`logs.js`）、菜单与 `rpcd` ACL
- `tests/`：开发机本地 Mock 单元测试与端到端集成测试套件

---

## 1. 开发机本地测试

在 Linux 开发机上安装 `ucode`、`node`（用于 LuCI JS 检查）和 `python3`（用于 JSON 校验）后运行：

```bash
# 运行全部 ucode 单元测试与端到端集成测试（9 个套件 / 59 个用例）
bash tests/run_all.sh

# 运行 LuCI 前端静态校验与 Mock 功能测试
python3 -m json.tool luci-app-ipratelimit/files/usr/share/luci/menu.d/luci-app-ipratelimit.json > /dev/null
python3 -m json.tool luci-app-ipratelimit/files/usr/share/rpcd/acl.d/luci-app-ipratelimit.json > /dev/null
node --check luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit/monitor.js
node --check luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit/settings.js
node --check luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit/logs.js
node tests/test_luci_ui.mjs
```

---

## 2. OpenWrt 25.12 SDK 编译打包（`.apk`）

将 `ipratelimit` 与 `luci-app-ipratelimit` 目录放入 OpenWrt 25.12 SDK 的 `package/` 下：

```bash
cp -r ipratelimit luci-app-ipratelimit /path/to/openwrt-sdk/package/
cd /path/to/openwrt-sdk

./scripts/feeds update -a
./scripts/feeds install -a

make defconfig
make package/ipratelimit/compile V=s
make package/luci-app-ipratelimit/compile V=s
```

编译产物位于 `bin/packages/<arch>/base/`（`ipratelimit-*.apk`）与 `bin/packages/<arch>/luci/`（`luci-app-ipratelimit-*.apk`）。

---

## 3. 路由器安装与真机验收

1. **安装软件包**：
   ```sh
   apk add --allow-untrusted /tmp/ipratelimit-*.apk /tmp/luci-app-ipratelimit-*.apk
   /etc/init.d/rpcd restart
   /etc/init.d/ipratelimit enable
   /etc/init.d/ipratelimit start
   ```

2. **基础状态核验**：
   ```sh
   ubus list ipratelimit
   ubus call ipratelimit status
   nft list table inet ipratelimit
   tc class show dev br-lan
   ```

3. **端到端验收项**：
   - **双向测速**：LAN 客户端使用 `iperf3` 对外网服务端打流，核对 LuCI `网络 -> IP 限速监控` 实时速率与触发自动限速后的限速效果。
   - **防火墙重载韧性**：限速生效期间执行 `/etc/init.d/firewall restart`，确认 `nft list table inet ipratelimit` 与 `tc` 规则自动恢复。
   - **重启持久化**：限速倒计时期间执行 `reboot`，重启后核对 `ubus call ipratelimit status` 与 `/etc/ipratelimit/state.json` 恢复正常。
