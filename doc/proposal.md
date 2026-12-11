# OpenWrt 25.12 每 IP 网速监控与自动/手动限速插件需求文档

**文档版本**：v1.0  
**适用平台**：OpenWrt 25.12（`fw4` / `nftables`、`ucode`、客户端 JS 渲染 LuCI、`apk` 软件包体系）  
**建议插件名称**：`ipratelimit`（核心服务包）+ `luci-app-ipratelimit`（LuCI Web 界面包）  

---

## 1. 项目概述与目标

### 1.1 背景与痛点
在家庭、小型办公或宿舍等共享网络环境中，单个终端设备（如 P2P 下载、视频大流量缓存、异常程序跑满带宽）长时间占用全部外网带宽，会导致其他终端网络卡顿、高延迟。传统的静态 QoS 难以兼顾“平时不限速、突发跑满不干预、仅对长时间霸占带宽的设备进行惩罚性限速”的弹性管理需求。

### 1.2 核心目标
开发一套原生适配 **OpenWrt 25.12** 的路由器插件，实现以下闭环能力：
1. **实时监控**：按局域网（LAN）IPv4 地址实时统计访问外网（WAN）的上传与下载速率。
2. **自动惩罚限速**：为上传、下载分别设置速度上限；当某个 IP 连续超限达到设定时长（默认 5 分钟，支持配置极短采样容错），自动触发限速并持续设定时长（默认 24 小时），到期后自动恢复。
3. **管理员手动干预**：支持管理员针对指定 IP 手动下发自定义速率与时长的限速（含永久限速），或随时提前解除任意自动/手动限速。
4. **白名单与状态持久化**：支持 IP/CIDR/MAC 白名单豁免；路由器重启后自动恢复尚未到期的限速规则与剩余时长。
5. **可视化与可审计**：提供完整的 LuCI Web 管理界面与历史限速事件日志，并明确处理与 Flow Offloading（软/硬件转发加速）的兼容性问题。

### 1.3 适用范围与边界
- **目标版本**：OpenWrt 25.12（基于 Linux 内核 6.x、`firewall4`/`nftables`、`procd`、`ubus`/`rpcd`、`uci`）。
- **监控对象**：LAN 侧 IPv4 终端访问 WAN 侧的转发（Forward）流量；不包含路由器本机自身流量及 LAN 内网设备间互访流量。
- **流量方向**：**上传（LAN → WAN）** 与 **下载（WAN → LAN）** 独立统计、独立判断阈值、独立执行限速。

---

## 2. 功能需求详述

### 2.1 实时流量监控
1. **双向速率统计**
   - 以固定采样周期（默认 `2s`，可配置 `1s ~ 10s`）采集每个活跃 LAN IPv4 地址访问 WAN 的累计字节数，计算瞬时上传速率与下载速率（单位支持 `KB/s`、`MB/s`、`Kbps`、`Mbps` 换算展示）。
2. **终端信息关联**
   - 结合 `/tmp/dhcp.leases`（DHCP 租约）及内核 ARP/Neighbor 表，自动关联展示每个 IP 对应的 **MAC 地址** 与 **主机名（Hostname）**，方便管理员识别设备。
3. **活跃与离线终端管理**
   - 正常状态下，无流量超过一定时间（如 60 秒）的离线 IP 可从实时速率表清理以节省内存；但处于“观察计时中”或“限速生效中”的 IP 必须保留状态记录。

### 2.2 自动限速触发与解除
1. **状态机模型**
   每个受监控的 LAN IPv4 地址独立维护如下状态机（支持上传、下载任一方向或双向同时触发）：

```mermaid
stateDiagram-v2
    [*] --> Normal: 终端上线/产生流量
    Normal --> Observing: 速率 > 设定上限
    Observing --> Normal: 持续低于上限且超出容错窗口
    Observing --> AutoLimited: 连续超限时长 >= 检测阈值 (默认 5 分钟)
    AutoLimited --> Normal: 限速时长到期 (默认 24 小时) 或管理员手动解除
    Normal --> ManualLimited: 管理员手动限速
    Observing --> ManualLimited: 管理员手动限速
    AutoLimited --> ManualLimited: 管理员手动覆盖限速
    ManualLimited --> Normal: 手动限速到期或管理员手动解除
```

2. **连续超限判定与容错机制**
   - **触发条件**：当某 IP 的上传速率持续超过“上传上限”，或下载速率持续超过“下载上限”，累计连续时间达到 `detect_duration`（默认 `300` 秒，即 5 分钟），即触发自动限速。
   - **采样容错（Grace Tolerance）**：网络传输可能出现 1~2 秒的瞬间抖动（如 TCP 慢启动/网页切换间隙）。系统支持配置容错时间或容错采样次数（例如：允许连续超限过程中出现不超过 `grace_seconds` 默认 `10` 秒的短暂回落而不重置 5 分钟计时器；若回落时间超过容错值，则计时器清零重新计算）。
   - **双向独立与联动说明**：上传超限仅触发上传方向限速（或按配置同时限制双向，默认推荐**仅对超限方向限速，或支持配置项“单向触发是否同时限制双向”**，需在全局策略中明确开关）。
3. **自动限速执行与到期解除**
   - **目标速率**：触发自动限速后，将该 IP 的对应方向速率限制为全局配置的 `auto_limit_up` / `auto_limit_down`（例如 `1024 Kbps`）。
   - **惩罚时长**：默认 `24` 小时（`86400` 秒，可配置）。
   - **自动解除**：计时到期后，自动移除该 IP 的 `tc`/`nftables` 限速规则，恢复为 `Normal` 状态，并记录一条“自动解除”日志。

### 2.3 管理员手动限速与解除
1. **手动限速（支持单 IP 自定义）**
   - 管理员可在 LuCI 界面（或通过 CLI/`ubus`）对任意指定 IP（无论当前是否在线或超限）下发手动限速。
   - **自定义参数**：
     - 自定义上传限速值（Kbps/Mbps，留空或 0 表示该方向不限速）。
     - 自定义下载限速值（Kbps/Mbps，留空或 0 表示该方向不限速）。
     - 自定义限速时长：支持指定具体小时/分钟数，或选择 **永久限速（直到管理员手动解除）**。
     - 可选备注（Reason，如“BT 下载人工干预”）。
2. **手动解除**
   - 管理员可对处于 **自动限速中** 或 **手动限速中** 的 IP 一键执行“立即解除限速”。
   - 解除后立即移除底层限速规则，清空该 IP 当前的观察计时器，状态恢复为 `Normal`。
3. **规则优先级**
   - **白名单 > 手动限速 > 自动限速**。
   - 若某 IP 正处于自动限速中，管理员对其下发手动限速，则立即以手动限速的速率和时长覆盖原自动限速规则。

### 2.4 IP / MAC 白名单（豁免机制）
1. **白名单配置**
   - 支持配置多条白名单规则，支持以下格式：
     - 单个 IPv4 地址（如 `192.168.1.10`）
     - CIDR 网段（如 `192.168.1.240/28`）
     - MAC 地址（如 `AA:BB:CC:DD:EE:FF`，不受 DHCP IP 变动影响）
2. **默认豁免与生效行为**
   - 路由器自身各 LAN 接口 IP（如 `br-lan` 地址）自动纳入豁免。
   - 命中白名单的设备**不参与超限计时、不触发自动限速**；若某设备在限速期间被管理员加入白名单，应立即解除其当前生效的限速。

### 2.5 状态持久化与重启恢复
1. **持久化范围**
   - 仅持久化**当前正在生效的限速规则**（包含自动限速与手动限速），不包含瞬时观察期（<5 分钟）的临时计时。
   - 持久化字段包括：IP、MAC、限速类型（auto/manual）、上行限速值、下行限速值、开始时间戳、预计到期时间戳（或永久标记）、备注。
2. **存储位置与写入时机**
   - 存储于非易失性目录（如 `/etc/ipratelimit/state.json`），仅在规则新增、修改、到期删除或服务优雅停止时写入（采用临时文件写入 + `rename` 原子替换），避免高频写 Flash 损耗寿命。
3. **重启恢复与 NTP 时钟跳变防护**
   - 嵌入式路由器重启初期可能尚未完成 NTP 对时（系统时间回退到固件编译时间）。
   - **防跳变策略**：同时记录“单调剩余秒数（`remaining_sec`）”与“墙上时钟到期时间（`expire_epoch`）”。服务启动恢复时，若系统时间明显早于规则创建时间（判定 NTP 未同步），则暂按 `remaining_sec` 倒计时并结合定时保存，待 NTP 同步后再校准；对于已过期的自动限速规则，开机时直接清理并补记一条“重启清理过期规则”日志。

### 2.6 历史记录与事件日志
1. **记录的事件类型**
   - `AUTO_LIMIT`：连续超限触发自动限速（记录触发时的峰值/平均速率、设定的限速值与时长）。
   - `AUTO_RELEASE`：自动限速到期解除。
   - `MANUAL_LIMIT`：管理员手动限速（记录自定义速率与时长）。
   - `MANUAL_RELEASE`：管理员手动解除限速（注明解除前是自动还是手动限速）。
   - `WHITELIST_RELEASE`：因加入白名单自动解除现有限速。
2. **日志存储与轮转**
   - 采用结构化 JSONL 或 SQLite/CSV 格式存储于 `/etc/ipratelimit/events.log`（或可配置路径，如外置存储/内存 `/tmp`），默认保留最近 `500` 条记录或限制最大文件大小（如 `256 KB`），超出后自动滚动清理旧记录，防止占满路由器 Flash。

---

## 3. LuCI Web 管理界面设计

插件在 LuCI 菜单中挂载于 **`网络 (Network)` -> `IP 限速监控 (IP Rate Limit)`**（或 `服务 (Services)` 菜单下），采用 OpenWrt 25.12 标准的客户端 JavaScript 视图（`luci-base` `form` / `poll` / `rpc`）实现，无需刷新页面即可实时更新数据。

### 3.1 标签页 1：实时监控与限速管理（Monitor & Control）
- **顶部状态概览栏**：
  - 插件运行状态（运行中 / 已停用）、当前监控终端数、当前限速中 IP 数。
  - 若检测到系统开启了 **Flow Offloading**，在此处显示醒目的黄色警告横幅（详见 4.4 节）。
- **实时终端列表（每 2 秒自动轮询刷新）**：
  - **列定义**：IP 地址 | 主机名 / MAC | 实时上传速率 | 实时下载速率 | 当前状态（正常 / 观察计时中 `mm:ss` / 自动限速中 / 手动限速中 / 白名单） | 限速规则（上/下行目标速率） | 剩余时间（倒计时或“永久”） | 操作。
  - **行内操作按钮**：
    - 正常/观察中状态：显示 **`手动限速`** 按钮，点击弹出模态框输入自定义上传/下载速率及限速时长（支持勾选“永久”）。
    - 限速中状态：显示 **`修改`** 与 **`解除限速`** 按钮。
- **添加离线/指定 IP 手动限速**：提供“新增手动限速”按钮，允许输入尚未出现在列表中的 IP 地址并下发限速。

### 3.2 标签页 2：全局策略与白名单配置（Settings & Whitelist）
- **基础开关**：启用/禁用插件、采样周期（默认 2s）。
- **自动限速触发策略**：
  - 上传速度上限（Mbps / Kbps，0 表示不监控该方向）。
  - 下载速度上限（Mbps / Kbps，0 表示不监控该方向）。
  - 持续超限触发时长（默认 `5` 分钟）。
  - 短暂回落容错时长（默认 `10` 秒）。
- **自动限速惩罚策略**：
  - 限速后上传目标速率（默认如 `1024 Kbps`）。
  - 限速后下载目标速率（默认如 `2048 Kbps`）。
  - 自动限速持续时长（默认 `24` 小时）。
  - 单向超限处理方式：仅限制超限方向 / 同时限制上传与下载。
- **白名单管理**：
  - 支持批量添加/删除 IP、CIDR 网段或 MAC 地址，并附带备注说明。

### 3.3 标签页 3：限速历史日志（History Logs）
- 支持按事件类型（全部 / 自动限速 / 手动操作 / 解除）及 IP 关键字过滤。
- 表格展示：发生时间 | IP 地址 | 主机名 / MAC | 事件类型 | 速率与时长详情 | 备注。
- 提供“清空日志”按钮（需二次确认）。

---

## 4. OpenWrt 25.12 推荐技术架构

### 4.1 整体架构图

```mermaid
flowchart TB
    subgraph UI["LuCI Web 前端 (OpenWrt 25.12 客户端 JS)"]
        V1["实时监控页 (poll + ubus)"]
        V2["策略配置页 (UCI Form)"]
        V3["历史日志页"]
    end

    subgraph RPC["OpenWrt 系统服务层"]
        RPCD["rpcd / uhttpd (ACL 鉴权)"]
        UBUS["ubus 总线 (ipratelimit 对象)"]
        UCI["UCI 配置 (/etc/config/ipratelimit)"]
        PROCD["procd 守护进程管理"]
    end

    subgraph Daemon["ipratelimitd 核心守护进程 (ucode / C)"]
        TIMER["采样与状态机引擎 (2s 周期)"]
        PERSIST["状态持久化 & 日志模块"]
    end

    subgraph Kernel["Linux 内核网络层 (fw4 / nftables + tc)"]
        NFT["nftables 表 (inet ipratelimit)\n按 LAN IP 统计上下行字节数"]
        TC_DL["tc HTB/fq_codel @ br-lan egress\n(控制客户端下载速率)"]
        TC_UL["tc HTB/fq_codel @ wan egress / ifb\n(控制客户端上传速率)"]
    end

    V1 <-->|JSON-RPC| RPCD
    V3 <-->|JSON-RPC| RPCD
    V2 <-->|UCI 提交| RPCD
    RPCD <--> UBUS
    UBUS <--> Daemon
    PROCD -->|拉起/保活| Daemon
    UCI -->|读取配置| Daemon
    Daemon <-->|读取/写入| PERSIST
    TIMER -->|定期读取计数器| NFT
    TIMER -->|动态增删限速类/过滤器| TC_DL
    TIMER -->|动态增删限速类/过滤器| TC_UL
```

### 4.2 核心技术选型说明
- **后端语言推荐：`ucode`（OpenWrt 25.12 原生脚本引擎）或 C 语言**：
  - OpenWrt 25.12 深度集成 `ucode`（`fw4`、LuCI 后端均已采用），原生支持 `ubus`、`uci`、`rtnl`/`nl80211`、`fs`、JSON 解析，资源占用极低且无需额外运行时依赖（如 Python/Node）。若对极高并发性能有要求，核心采样守护进程也可用 C 编写并通过 `libubox`/`libubus` 接入。
- **软件包格式**：提供标准 `Makefile` 同时兼容 OpenWrt 25.12 的 `apk` 包管理体系。

### 4.3 流量统计与双向限速实现细节
1. **基于 `nftables` 的零抓包统计**：
   - 在 `fw4` 框架下创建独立的 `inet ipratelimit` 表，挂载于 `forward` 链（优先使用 `fw4` 的 `/usr/share/nftables.d/` 包含机制，避免被 `fw4 reload` 冲掉）。
   - 利用 `nftables` 动态 `set` 或按活跃 IP 动态维护带 `counter` 的规则（区分 `iifname "br-lan"` 为上传、`oifname "br-lan"` 为下载），守护进程每隔 `2s` 通过 `nft -j list ...` 批量获取字节计数差值，CPU 开销极低。
2. **基于 `tc` (HTB + fq_codel) 的精准限速**：
   - **下载限速（WAN → LAN）**：在 LAN 桥接口（如 `br-lan`）的 **egress（出口）** 挂载 `tc` HTB 根队列，目标 IP 即为局域网客户端真实 IP，直接使用 `u32` 或 `flower` 过滤器按 `dst ip` 匹配并导流至对应限速 `class`，稳定且无需 `ifb`。
   - **上传限速（LAN → WAN）**：由于数据包离开 `wan` 接口出口时已完成 SNAT（源 IP 已变为路由器 WAN IP），若直接在 `wan` 出口按 IP 过滤将无法识别 LAN 源 IP。**推荐方案**：
     - **方案 A（推荐）**：在 `nftables` `forward` 链（SNAT 之前）为需要上传限速的源 IP 打上防火墙标记 `meta mark set <id>`，随后在 `wan` 接口的 **egress** 使用 `tc filter ... handle <id> fw classid ...` 进行精确限速，无需启用额外的 `ifb` 虚拟网卡，性能更好且兼容多 WAN/PPPoE（`pppoe-wan`）。
     - **方案 B**：在 `br-lan` 上挂载 `ifb` 虚拟网卡处理 ingress 流量，按 `src ip` 直接限速。

### 4.4 Flow Offloading（软/硬件转发加速）兼容性分析与对策
> [!WARNING]
> **关键兼容性风险**：OpenWrt 25.12 的 `fw4` 支持开启 **Software Flow Offloading** 或 **Hardware Flow Offloading**（基于 `nftables flowtable`）。一旦某条 TCP/UDP 连接进入 `flowtable` 快速转发路径，后续数据包将**直接绕过 `nftables` `forward` 链以及部分 `tc` 队列**，导致：
> 1. 流量统计偏低或归零（无法准确判断是否超限）；
> 2. 即使下发了 `tc` 或 `nftables` 限速规则，已建立的长连接（如正在下载的 BT/HTTP 大文件）依然走硬件/软件快速路径，导致限速失效。

**本方案推荐的三层应对策略**：
1. **运行时检测与告警**：守护进程启动及每次 `fw4` 重载时检查 `/etc/config/firewall` 中 `flow_offloading` / `flow_offloading_hw` 状态；若已开启，在 LuCI 界面顶部展示明确提示，告知用户加速功能对精准限速的影响。
2. **受控 IP 旁路 Offload（软件层面可实现）**：在 `fw4` 的 `flowtable` 挂载规则之前，对“正在被限速的 IP”或“需要精准监控的 LAN 网段”跳过 `flow add`（即不将其连接加入 `flowtable`），同时在限速生效瞬间调用 `conntrack -D -s <IP>` / `conntrack -D -d <IP>` 清理该 IP 已被 offload 的存量连接，强制新流量回退到标准内核路径接受 `tc` 限速。
3. **文档与配置建议**：在插件帮助说明中明确：若追求全量最高精度监控，建议关闭 Hardware Flow Offloading；或由插件提供“自动为限速 IP 清理 conntrack 存量加速连接”的选项。

---

## 5. 配置与接口数据模型

### 5.1 UCI 配置文件示例（`/etc/config/ipratelimit`）
```text
config global 'global'
    option enabled '1'
    option lan_ifname 'br-lan'
    option wan_ifname 'wan'
    option sample_interval '2'          # 采样周期（秒）
    option detect_duration '300'        # 连续超限触发时长（秒，默认5分钟）
    option grace_seconds '10'           # 短暂回落容错时长（秒）
    option up_threshold '10240'         # 上传触发上限（Kbps，0=不监控）
    option down_threshold '51200'       # 下载触发上限（Kbps，0=不监控）
    option auto_limit_up '1024'         # 自动限速后上传速率（Kbps）
    option auto_limit_down '2048'       # 自动限速后下载速率（Kbps）
    option penalty_duration '86400'     # 自动限速持续时长（秒，默认24小时）
    option limit_both_dirs '0'          # 0=仅限制超限方向，1=单向超限同时限制双向
    option clear_conntrack '1'          # 触发限速时清理存量 conntrack（应对 offload）

config whitelist
    option target '192.168.1.10'        # 支持 IP / CIDR / MAC
    option comment 'NAS 服务器'

config manual_rule
    option ip '192.168.1.105'
    option up_limit '512'               # Kbps
    option down_limit '1024'            # Kbps
    option expire_at '0'                # 0=永久，否则为到期时间戳
    option comment '手动限速示例'
```

### 5.2 持久化状态文件（`/etc/ipratelimit/state.json`）
```json
{
  "version": 1,
  "saved_at": 1765425000,
  "active_limits": [
    {
      "ip": "192.168.1.120",
      "mac": "AA:BB:CC:11:22:33",
      "mode": "auto",
      "up_limit_kbps": 1024,
      "down_limit_kbps": 2048,
      "trigger_dir": "down",
      "created_at": 1765424400,
      "expire_at": 1765510800,
      "remaining_sec": 85800,
      "comment": "下载连续超限 5 分钟自动触发"
    }
  ]
}
```

### 5.3 `ubus` RPC 接口定义（对象名：`ipratelimit`）
| 方法名 | 入参 | 返回值说明 |
| :--- | :--- | :--- |
| `status` | 无 | 返回服务状态、Flow Offloading 状态、当前所有活跃 IP 实时速率及限速状态列表 |
| `set_manual` | `ip`, `up_kbps`, `down_kbps`, `duration_sec` (0=永久), `comment` | 下发或更新单 IP 手动限速，返回操作结果 |
| `release` | `ip` | 立即解除指定 IP 的自动或手动限速 |
| `get_logs` | `limit`, `offset`, `type`, `ip` | 分页/筛选查询历史限速事件日志 |
| `clear_logs` | 无 | 清空历史事件日志 |
| `reload` | 无 | 重新加载 UCI 配置与白名单 |

---

## 6. 非功能性需求与验收标准

### 6.1 性能与资源约束
- **CPU 占用**：在百兆/千兆转发场景下，每 2 秒采样与状态机计算的守护进程平均 CPU 占用率应 `< 3%`（基于主流 ARM64/x86_64 路由器；低端 MIPS 设备 `< 8%`）。
- **Flash 写入保护**：禁止每 2 秒写 Flash；仅在规则变更或服务退出时更新 `state.json`，日志轮转严格限制总大小。
- **防火墙重载韧性**：当用户在 OpenWrt 中修改防火墙配置并执行 `/etc/init.d/firewall restart`（即 `fw4` 重载）时，插件需通过 hotplug 或 `fw4` include 机制自动重建 `nftables` 统计链与 `mark` 规则，确保限速不失效。

### 6.2 边界场景处理
1. **DHCP IP 变更**：自动限速以 IP 为主键执行，但记录关联 MAC；若发现同一 MAC 变更为新 IP，可在日志中记录提示（或后续版本支持按 MAC 跟踪）。
2. **多拨/PPPoE 接口识别**：`wan` 接口需动态从 `network.interface.wan` 的 `ubus` 状态中解析真实三层设备名（如 `pppoe-wan`、`eth1`），避免硬编码接口名导致上传限速挂载失败。
3. **系统时间跳变**：限速到期倒计时在运行期内部严格使用单调时钟（`CLOCK_MONOTONIC`），不受用户修改系统时间或 NTP 同步的影响。

### 6.3 验收标准清单
- [ ] **双向独立监控**：LuCI 实时列表能准确显示 LAN IPv4 的上传/下载实时速率（误差在 ±10% 以内）。
- [ ] **自动触发限速**：单台设备连续 5 分钟（测试时可临时配为 30 秒）超过设定上限后，自动进入限速状态，实际测速被稳定限制在目标速率附近。
- [ ] **容错机制有效**：超限期间发生不超过容错时间（如 10 秒）的短暂速率回落，不会误清零 5 分钟计时器；超过容错时间则重新计时。
- [ ] **24 小时自动解除**：到达设定惩罚时长后，无需人工干预自动解除限速，网速恢复正常，并生成 `AUTO_RELEASE` 日志。
- [ ] **手动限速与解除**：管理员可对任意 IP 自定义速率与时长（含永久）立即生效，且可随时手动一键解除任意自动/手动限速。
- [ ] **白名单生效**：白名单内的 IP/CIDR/MAC 跑满带宽超过 5 分钟也不会被限速。
- [ ] **重启持久化**：在限速生效期间重启路由器，开机后该 IP 仍处于限速状态，且剩余倒计时正确延续。
- [ ] **日志与 Offload 提示**：历史日志准确记录所有触发与解除事件；开启 Flow Offloading 时 LuCI 有明确提示且清理存量连接后限速可生效。
