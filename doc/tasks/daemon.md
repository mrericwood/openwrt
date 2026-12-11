# 模块任务清单：daemon（守护进程、ubus 接口与系统打包）

**对应源码**：
- `ipratelimit/files/usr/sbin/ipratelimitd`
- `ipratelimit/files/etc/init.d/ipratelimit`
- `ipratelimit/files/etc/hotplug.d/firewall/99-ipratelimit`
- `ipratelimit/Makefile`

**前置依赖**：`sys_adapter`、`config`、`whitelist`、`discovery`、`collector`、`shaper`、`engine`、`store`  
**设计参考**：[detailed-design.md § 2](file:///home/ubuntu/openwrt/doc/detailed-design.md#L48-L82)、[§ 5](file:///home/ubuntu/openwrt/doc/detailed-design.md#L408-L458)

---

## 子任务清单

- [x] **1. 实现 `ipratelimitd` 启动初始化与持久化恢复流程**
  - 使用 `uloop` 初始化事件循环。
  - 加载 `config`、`whitelist`、`discovery`，初始化 `collector` 与 `shaper`。
  - 若 `enabled == false`，清理残留规则并退出或保持待机。
  - 调用 `store.load_state()` 恢复有效限速规则到 `engine` 并立即通过 `shaper.apply_limit()` 下发至内核。
- [x] **2. 实现周期采样定时器主循环**
  - 按 `sample_interval`（默认 2s）注册 `uloop.timer`，串联 `collector.sample()` → `discovery.refresh()` → `engine.tick()` → `shaper` 执行动作 → `store` 持久化与写日志。
- [x] **3. 注册 `ubus` 对象 `ipratelimit`**
  - 实现 `status`、`set_manual`、`release`、`get_logs`、`clear_logs`、`reload` 6 个 RPC 方法（参数校验与返回格式对齐 [proposal.md § 5.3](file:///home/ubuntu/openwrt/doc/proposal.md#L244-L253)）。
- [x] **4. 实现信号处理与 `fw4` 重载恢复**
  - 捕获 `SIGTERM` / `SIGINT`：优雅保存 `state.json` 并清理 `tc`/`nft` 规则后退出。
  - 捕获 `SIGHUP`（或 `ubus reload`）：重新加载 UCI 配置与白名单，并在需要时重建 `nft` 表与重放所有生效中限速规则。
- [x] **5. 编写 `procd` init 脚本与 `fw4` hotplug 脚本**
  - 创建 `/etc/init.d/ipratelimit`（支持 `start`、`stop`、`reload_service`、`service_triggers` 监听 `ipratelimit` 与 `network` 接口变更）。
  - 创建 `/etc/hotplug.d/firewall/99-ipratelimit`，在 `fw4` 重载后调用 `ubus call ipratelimit reload` 重建统计表与打标规则。
- [x] **6. 编写 OpenWrt 25.12 软件包 `ipratelimit/Makefile`**
  - 声明依赖：`ucode`、`ucode-mod-ubus`、`ucode-mod-uci`、`ucode-mod-fs`、`ucode-mod-uloop`、`ucode-mod-log`、`tc-tiny`（或 `tc-full`）、`kmod-sched-core`、`kmod-sched-cake`（或 `kmod-sched-htb`）、`conntrack`。

## 验收标准
- OpenWrt 25.12 编译通过并生成 `ipratelimit_*.apk`；服务可通过 `/etc/init.d/ipratelimit start` 正常拉起且 `ubus list ipratelimit` 可见。
