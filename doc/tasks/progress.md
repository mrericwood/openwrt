# 总体开发进度（Progress）

**项目**：OpenWrt 25.12 每 IP 网速监控与限速插件（`ipratelimit`）  
**参考文档**：[proposal.md](file:///home/ubuntu/openwrt/doc/proposal.md) | [detailed-design.md](file:///home/ubuntu/openwrt/doc/detailed-design.md)  

> **使用说明（Vibe Coding 顺序建议）**：  
> 1. 优先完成 `sys_adapter`（含 `mock_sys.uc`），为所有核心模块提供统一的依赖注入与本地 Mock 测试底座。  
> 2. 随后可**并行开发**各独立核心模块：`config`、`whitelist`、`discovery`、`collector`、`shaper`、`engine`、`store`。每个模块均可在开发机本地独立跑通单元测试。  
> 3. 核心模块全部就绪后，集成 `daemon`（守护进程与系统打包）和 `luci_ui`（Web 管理界面）。  

---

## 模块完成清单

### 第一阶段：基础设施与测试底座
- [x] **sys_adapter**：系统抽象层（`sys_adapter.uc`）与开发机测试底座（`tests/mock_sys.uc`、`tests/run_all.sh`） → [sys_adapter.md](file:///home/ubuntu/openwrt/doc/tasks/sys_adapter.md)

### 第二阶段：独立核心模块（可并行开发与独立单测）
- [x] **config**：UCI 配置解析、校验与动态 WAN/LAN 接口发现 → [config.md](file:///home/ubuntu/openwrt/doc/tasks/config.md)
- [x] **whitelist**：IP / CIDR / MAC 白名单编译与豁免判定引擎 → [whitelist.md](file:///home/ubuntu/openwrt/doc/tasks/whitelist.md)
- [x] **discovery**：DHCP 租约与内核 Neighbor/ARP 终端发现 → [discovery.md](file:///home/ubuntu/openwrt/doc/tasks/discovery.md)
- [x] **collector**：`nftables` 动态计数器采集与双向速率计算 → [collector.md](file:///home/ubuntu/openwrt/doc/tasks/collector.md)
- [x] **shaper**：`tc` HTB/fq_codel + `nft mark` 双向限速与 Class/Mark ID 分配 → [shaper.md](file:///home/ubuntu/openwrt/doc/tasks/shaper.md)
- [x] **engine**：核心状态机、连续超限/容错判定、24h 到期与手动覆盖仲裁 → [engine.md](file:///home/ubuntu/openwrt/doc/tasks/engine.md)
- [x] **store**：状态持久化（含 NTP 防跳变）与 JSONL 事件日志轮转 → [store.md](file:///home/ubuntu/openwrt/doc/tasks/store.md)

### 第三阶段：系统集成与前端界面
- [x] **daemon**：`ipratelimitd` 守护进程、`ubus` 服务、`procd` / `fw4` hotplug 与后端包 `Makefile` → [daemon.md](file:///home/ubuntu/openwrt/doc/tasks/daemon.md)
- [x] **luci_ui**：OpenWrt 25.12 LuCI 客户端 JS 视图（监控/配置/日志）、菜单与 `rpcd` ACL → [luci_ui.md](file:///home/ubuntu/openwrt/doc/tasks/luci_ui.md)

---

## 里程碑核验
- [x] 开发机本地 `tests/run_all.sh` 全部单元测试通过（9/9 套件、59 个 ucode 用例全部通过，另含 `tests/test_luci_ui.mjs` 全部通过）
- [x] OpenWrt 25.12（或 QEMU）环境下 `apk` 打包安装成功（OpenWrt 25.12.6 `x86/64` SDK 编译出 `ipratelimit-1.0.0-r1.apk` 与 `luci-app-ipratelimit-1.0.0-r1.apk`，并在 QEMU OpenWrt 25.12.6 虚拟机中通过 `apk add` 成功安装）
- [x] `iperf3` 双向测速、自动触发、手动限速/解除、重启持久化及 `fw4 restart` 端到端验收通过（已在 QEMU OpenWrt 25.12.6 虚拟机中实测通过：`iperf3` 上传 55 Mbps→838 Kbps、下载 147 Mbps→629 Kbps、`detect_duration=10s` 自动触发 `AutoLimited`、`/etc/init.d/firewall restart` 与 `/etc/init.d/ipratelimit restart` 恢复生效）
