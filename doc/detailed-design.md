# OpenWrt 25.12 每 IP 网速监控与限速插件详细设计文档

**文档版本**：v1.0  
**依据文档**：[proposal.md](file:///home/ubuntu/openwrt/doc/proposal.md)  
**目标平台**：OpenWrt 25.12（Linux 6.x、`fw4`/`nftables`、`tc`、`procd`、`ubus`/`rpcd`、`uci`、`apk`）  
**实现语言**：后端 `ucode`（OpenWrt 25.12 原生脚本引擎）；前端 LuCI 客户端 JavaScript  

---

## 1. 设计原则与模块解耦架构

为确保各模块**高内聚、低耦合、可独立进行单元测试**，本系统采用**分层 + 依赖注入（Dependency Injection）**架构：

1. **核心逻辑与系统调用彻底隔离**：所有状态机判定、白名单匹配、速率计算、持久化序列化、日志轮转等纯业务逻辑，均**不直接调用**文件系统、`ubus` 或外部命令行（`nft`/`tc`/`conntrack`），而是通过构造函数注入的 `sys` 适配器对象进行交互。
2. **开发机本地 100% Mock 单测**：在 Linux 开发机上运行测试时，只需向各模块注入内存级 Mock `sys` 适配器（模拟时间推进、模拟 `nft -j` 输出、记录下发的 `tc` 命令序列、模拟文件读写），即可在不依赖真实 OpenWrt 内核与网卡的情况下完成全部模块的独立单元测试。
3. **单一职责模块划分**：系统拆分为 8 个独立的 `ucode` 业务模块 + 1 个守护进程入口 + 1 个 LuCI 前端包，模块间仅通过明确的接口契约和数据结构通信。

### 1.1 模块依赖关系图

```mermaid
flowchart TB
    subgraph Frontend["LuCI 前端包 (luci-app-ipratelimit)"]
        LUCI["LuCI JS Views\n(monitor / settings / logs)"]
    end

    subgraph Entry["守护进程入口与系统集成"]
        DAEMON["ipratelimitd\n(主循环 + ubus 服务注册)"]
        SYS["sys_adapter\n(命令/文件/时钟/ubus 抽象层)"]
    end

    subgraph Core["独立可测试核心模块 (ucode modules)"]
        CFG["config.uc\n(UCI 配置解析与校验)"]
        WL["whitelist.uc\n(IP/CIDR/MAC 白名单引擎)"]
        DISC["discovery.uc\n(DHCP/ARP 终端发现)"]
        COLL["collector.uc\n(nftables 采样与速率计算)"]
        SHAPE["shaper.uc\n(tc + nft mark 限速执行\n& ID 分配器)"]
        ENG["engine.uc\n(状态机/容错/到期/优先级仲裁)"]
        STORE["store.uc\n(状态持久化/NTP防跳变/日志轮转)"]
    end

    LUCI <-->|rpcd / ubus| DAEMON
    DAEMON --> CFG
    DAEMON --> WL
    DAEMON --> DISC
    DAEMON --> COLL
    DAEMON --> SHAPE
    DAEMON --> ENG
    DAEMON --> STORE

    CFG -.->|注入| SYS
    DISC -.->|注入| SYS
    COLL -.->|注入| SYS
    SHAPE -.->|注入| SYS
    STORE -.->|注入| SYS
```

---

## 2. 源码目录与软件包结构

```text
openwrt-ipratelimit/
├── ipratelimit/                          # 核心后端软件包 (OpenWrt Makefile)
│   ├── Makefile
│   └── files/
│       ├── etc/
│       │   ├── config/ipratelimit        # 默认 UCI 配置文件
│       │   ├── init.d/ipratelimit        # procd 启动脚本
│       │   └── hotplug.d/firewall/99-ipratelimit  # fw4 重载联动恢复脚本
│       ├── usr/
│       │   ├── sbin/ipratelimitd         # 守护进程主入口 (ucode)
│       │   └── share/ipratelimit/
│       │       ├── sys_adapter.uc        # 系统抽象层 (生产实现)
│       │       ├── config.uc             # 配置管理模块
│       │       ├── whitelist.uc          # 白名单匹配模块
│       │       ├── discovery.uc          # 终端发现模块
│       │       ├── collector.uc          # nftables 流量采集模块
│       │       ├── shaper.uc             # tc + nft mark 限速模块
│       │       ├── engine.uc             # 核心状态机引擎
│       │       └── store.uc              # 状态持久化与事件日志模块
├── luci-app-ipratelimit/                 # LuCI Web 前端软件包
│   ├── Makefile
│   └── files/
│       ├── usr/share/luci/menu.d/luci-app-ipratelimit.json
│       ├── usr/share/rpcd/acl.d/luci-app-ipratelimit.json
│       └── www/luci-static/resources/view/ipratelimit/
│           ├── monitor.js                # 实时监控与手动控制页
│           ├── settings.js               # 全局策略与白名单配置页
│           └── logs.js                   # 历史事件日志页
└── tests/                                # 开发机独立单元测试套件
    ├── mock_sys.uc                       # 通用 Mock sys_adapter
    ├── test_config.uc
    ├── test_whitelist.uc
    ├── test_discovery.uc
    ├── test_collector.uc
    ├── test_shaper.uc
    ├── test_engine.uc
    ├── test_store.uc
    └── run_all.sh                        # 一键运行全部单测
```

---

## 3. 核心模块详细设计

### 3.1 `sys_adapter.uc`（系统抽象与依赖注入接口）
- **职责边界**：封装所有与操作系统交互的副作用操作，是唯一允许调用真实系统 API 的模块。所有其他模块仅通过传入的 `sys` 实例调用以下接口。
- **接口契约**：
  ```javascript
  // sys 对象标准接口定义
  {
    exec: (cmd_array) => { code: int, stdout: string, stderr: string },
    read_file: (path) => string | null,
    write_file: (path, content) => bool,
    rename: (src, dst) => bool,
    file_stat: (path) => { size: int, mtime: int } | null,
    now_mono: () => int,   // 单调递增秒数 (CLOCK_MONOTONIC)
    now_wall: () => int,   // Unix 墙上时间戳 (秒)
    uci_get_all: (pkg) => object | null,
    ubus_call: (obj, method, params) => object | null,
    log_syslog: (level, msg) => void
  }
  ```

---

### 3.2 `config.uc`（UCI 配置解析与动态接口发现）
- **职责边界**：读取并校验 `/etc/config/ipratelimit`，填充默认值，并从 `ubus` 解析 `wan` 的真实三层设备名（兼容 `pppoe-wan`、多 WAN 等）以及 `br-lan` 的网关 IP。
- **导出函数签名**：
  - `create(sys)`：构造配置模块实例。
  - `load()`：返回 `{ ok: bool, config: ConfigObj, errors: string[] }`。
  - `resolve_wan_ifname(logical_wan)`：通过 `ubus call network.interface.<wan> status` 获取 `l3_device`（回退到配置值）。
  - `resolve_lan_ips(lan_ifname)`：获取路由器自身 LAN IPv4 地址列表（用于自动豁免）。
- **核心数据结构 `ConfigObj`**：
  ```javascript
  {
    enabled: true,
    lan_ifname: "br-lan",
    wan_logical: "wan",
    wan_ifname: "pppoe-wan",       // 动态解析后的真实接口
    lan_self_ips: ["192.168.1.1"], // 自动豁免
    sample_interval: 2,            // 秒 [1..10]
    detect_duration: 300,          // 连续超限触发秒数 [10..86400]
    grace_seconds: 10,             // 回落容错秒数 [0..60]
    up_threshold_kbps: 10240,      // 0 表示不监控上传
    down_threshold_kbps: 51200,    // 0 表示不监控下载
    auto_limit_up_kbps: 1024,
    auto_limit_down_kbps: 2048,
    penalty_duration: 86400,       // 秒
    limit_both_dirs: false,
    clear_conntrack: true,
    whitelist: [ { target: "192.168.1.10", comment: "NAS" } ],
    manual_rules: [ { ip: "192.168.1.105", up_kbps: 512, down_kbps: 1024, expire_at: 0, comment: "" } ]
  }
  ```
- **独立单元测试用例**：

| 用例 ID | 测试场景 | Mock 条件 | 预期输出 |
| :--- | :--- | :--- | :--- |
| CFG-01 | 正常加载完整 UCI 配置 | `uci_get_all` 返回完整配置，`ubus` 返回 `l3_device: "pppoe-wan"` | `ok: true`, `wan_ifname == "pppoe-wan"` |
| CFG-02 | 缺失可选字段使用默认值 | `uci_get_all` 仅含 `enabled='1'` | `sample_interval == 2`, `detect_duration == 300`, `penalty_duration == 86400` |
| CFG-03 | 非法参数边界修正/报错 | `sample_interval='-5'`, `grace_seconds='999'` | 返回校验错误或钳位到合法范围，不崩溃 |
| CFG-04 | WAN 接口未拨号回退 | `ubus_call` 返回 `null` | `wan_ifname` 回退为配置的默认 `wan_ifname` |

---

### 3.3 `whitelist.uc`（IP / CIDR / MAC 白名单引擎）
- **职责边界**：纯计算模块。预编译白名单条目（单 IP 转 32 位整数、CIDR 转 `(network_int, mask_int)`、MAC 统一小写去分隔符），提供 $O(N)$ 快速豁免判定。
- **导出函数签名**：
  - `create()`：创建白名单实例。
  - `compile(entries, self_ips)`：编译白名单列表与路由器自身 IP，返回无效条目告警列表。
  - `is_exempt(ip, mac)`：返回 `bool`（命中自身 IP、单 IP、CIDR 或 MAC 任一即返回 `true`）。
- **独立单元测试用例**：

| 用例 ID | 测试场景 | 输入参数 | 预期输出 |
| :--- | :--- | :--- | :--- |
| WL-01 | 精确 IP 匹配 | `entries=["192.168.1.10"]`, `is_exempt("192.168.1.10", null)` | `true` |
| WL-02 | CIDR 网段匹配 | `entries=["192.168.1.240/28"]`, 测试 `.241` 与 `.239` | `.241` → `true`, `.239` → `false` |
| WL-03 | MAC 大小写/格式兼容 | `entries=["aa:bb:cc:dd:ee:ff"]`, `is_exempt("192.168.1.50", "AA-BB-CC-DD-EE-FF")` | `true` |
| WL-04 | 路由器自身 IP 自动豁免 | `self_ips=["192.168.1.1"]`, `is_exempt("192.168.1.1", null)` | `true` |

---

### 3.4 `discovery.uc`（DHCP 与 Neighbor 终端发现）
- **职责边界**：解析 `/tmp/dhcp.leases` 与 `ip -j neigh show dev <lan_ifname>` 输出，维护 `IP -> { mac, hostname }` 映射缓存。
- **导出函数签名**：
  - `create(sys, lan_ifname)`
  - `refresh()`：刷新映射表。
  - `lookup(ip)`：返回 `{ mac: string | null, hostname: string | null }`。
- **独立单元测试用例**：

| 用例 ID | 测试场景 | Mock 条件 | 预期输出 |
| :--- | :--- | :--- | :--- |
| DISC-01 | 正常解析 DHCP 租约 | `read_file("/tmp/dhcp.leases")` 返回 3 条租约记录 | `lookup` 准确返回对应 `mac` 与 `hostname` |
| DISC-02 | 静态 IP 无 DHCP 租约 | DHCP 无记录，但 `ip -j neigh` 有 `REACHABLE` 条目 | `lookup` 返回 `mac`，`hostname` 为 `null` |
| DISC-03 | 租约文件缺失/格式异常 | `read_file` 返回 `null` 或残缺行 | 安全跳过异常行，不抛出异常 |

---

### 3.5 `collector.uc`（`nftables` 流量采集与速率计算）
- **职责边界**：管理 `inet ipratelimit` 表的统计规则，周期性解析 `nft -j list table inet ipratelimit` 的字节计数，结合单调时间差计算每个活跃 IP 的瞬时上下行速率（`Kbps`）。
- **扩展性设计**：支持单 `/24` 及多网段数千 IP——利用 `nftables` 动态 `set` 或按内核 `conntrack`/流表触发自动添加 IP 计数器（推荐在 `nftables` 中使用 **`dynamic` `meter` / `set` + `counter`**：数据包首次经过 `forward` 时由内核自动为源/目的 IP 创建 `counter` 元素，无需守护进程预先枚举 `/24` 或 `/16` 所有 IP，天然支持任意网段与数千并发 IP）。
- **导出函数签名**：
  - `create(sys, lan_ifname, wan_ifname)`
  - `init_table()` / `destroy_table()`：初始化或清理统计表。
  - `sample()`：采集一次计数器并计算速率，返回：
    ```javascript
    // 返回 Map<ip, { up_kbps: number, down_kbps: number, up_bytes: int, down_bytes: int }>
    ```
- **独立单元测试用例**：

| 用例 ID | 测试场景 | Mock 条件 | 预期输出 |
| :--- | :--- | :--- | :--- |
| COL-01 | 首次采样基线建立 | 第 1 次 `nft -j` 返回某 IP 上传 10000 字节 | 首次速率返回 `0`（避免无时间差除以零） |
| COL-02 | 正常 2 秒差值速率计算 | `t=10` 时 0B，`t=12` 时上传 256000B（250KB） | `up_kbps == 1000` (`256000*8/2/1024`) |
| COL-03 | `fw4` 重载导致计数器归零 | 第 2 次采集字节数小于第 1 次（计数器重置） | 忽略负差值，速率记为 `0` 并重置基线 |

---

### 3.6 `shaper.uc`（`tc` + `nft mark` 双向限速执行与 ID 分配器）
- **职责边界**：
  1. 维护 **IP ↔ Class/Mark ID 分配器**（ID 范围 `10 ~ 65530`，支持最多 65520 个并发受限 IP，满足多网段数千终端扩展需求，释放后 ID 可复用）。
  2. 管理 `br-lan`（下行）和 `wan`（上行）的 `tc` HTB 根队列，以及 `nftables` 上传打标规则。
  3. 检测系统 Flow Offloading 状态，并在下发限速时按配置清理目标 IP 的 `conntrack` 存量连接。
- **导出函数签名**：
  - `create(sys, lan_ifname, wan_ifname, clear_conntrack)`
  - `init()` / `teardown()`：初始化或卸载 `tc` 根队列与打标链。
  - `apply_limit(ip, up_kbps, down_kbps)`：为指定 IP 创建/更新限速规则（`0` 表示该方向不限速）。
  - `remove_limit(ip)`：移除指定 IP 的限速规则并回收 Class/Mark ID。
  - `check_flow_offloading()`：返回 `{ sw_offload: bool, hw_offload: bool }`。
- **独立单元测试用例**：

| 用例 ID | 测试场景 | Mock 条件 | 预期输出 |
| :--- | :--- | :--- | :--- |
| SHP-01 | 初始化 `tc` 根队列 | `exec` 记录命令 | 依次执行 `br-lan` 与 `wan` 的 `qdisc del`（容错）和 `qdisc add ... htb` |
| SHP-02 | 仅限制下行速率 | `apply_limit("192.168.1.50", 0, 2048)` | 仅在 `br-lan` 创建 `class` 与 `u32` filter；不添加上传 `mark` |
| SHP-03 | 更新已有 IP 限速值 | 对同一 IP 再次调用 `apply_limit` | 复用原分配的 `classid`/`mark`，执行 `tc class replace` |
| SHP-04 | 解除限速并清理 ID | `remove_limit("192.168.1.50")` | 删除对应 `tc filter`、`tc class` 及 `nft` mark 元素，ID 归还池 |
| SHP-05 | 触发限速清理 conntrack | `clear_conntrack=true` 时调用 `apply_limit` | 调用 `conntrack -D -s <ip>` 与 `conntrack -D -d <ip>` |

---

### 3.7 `engine.uc`（核心状态机与优先级仲裁引擎）
- **职责边界**：**纯内存逻辑模块**（无任何外部 I/O），负责：
  - 维护每个 IP 的状态（`Normal` / `Observing` / `AutoLimited` / `ManualLimited`）。
  - 执行连续超限计时与容错窗口（`grace_seconds`）判定。
  - 处理限速到期倒计时（基于单调时间 `now_mono`）。
  - 仲裁白名单、手动限速、自动限速三者的优先级（`白名单 > 手动 > 自动`）。
  - 输出本周期需要执行的动作指令列表（`actions: [{ type: "APPLY"|"REMOVE", ip, up_kbps, down_kbps, reason }]`）及待记录的日志事件列表（`events`）。
- **核心数据结构 `IpState`**：
  ```javascript
  {
    ip: "192.168.1.120",
    status: "Observing",         // Normal | Observing | AutoLimited | ManualLimited
    observe_up_sec: 0,           // 上传连续超限累计秒数
    observe_down_sec: 120,       // 下载连续超限累计秒数
    grace_up_used: 0,            // 上传当前回落已消耗容错秒数
    grace_down_used: 0,          // 下载当前回落已消耗容错秒数
    limit_mode: null,            // null | "auto" | "manual"
    up_limit_kbps: 0,
    down_limit_kbps: 0,
    limit_start_mono: 0,
    limit_expire_mono: 0,        // 0 表示永久 (仅 manual 可为 0)
    comment: ""
  }
  ```
- **导出函数签名**：
  - `create(config, whitelist)`
  - `restore_rules(saved_rules, now_mono)`：启动时注入持久化恢复的规则。
  - `tick(samples, now_mono, discovery)`：推进一个采样周期，返回 `{ actions, events, snapshot }`。
  - `set_manual(ip, up_kbps, down_kbps, duration_sec, comment, now_mono)`：返回 `{ actions, events }`。
  - `release(ip, now_mono)`：返回 `{ actions, events }`。
  - `update_config(new_config, new_whitelist, now_mono)`：配置热更新（如某 IP 新加入白名单则立即生成解除动作）。
- **独立单元测试用例**：

| 用例 ID | 测试场景 | 输入 / 操作序列 | 预期输出 |
| :--- | :--- | :--- | :--- |
| ENG-01 | 连续超限 300s 触发自动限速 | 连续喂入超限样本推进 `now_mono` 至 300s | 状态变为 `AutoLimited`，产出 `APPLY` 动作与 `AUTO_LIMIT` 事件 |
| ENG-02 | 短暂回落容错不重置 | 超限 200s → 正常 8s（<10s 容错）→ 继续超限 100s | 累计满 300s 正常触发自动限速 |
| ENG-03 | 超过容错窗口清零计时 | 超限 200s → 正常 12s（>10s 容错）→ 继续超限 100s | 200s 被清零，此时累计仅 100s，不触发限速 |
| ENG-04 | 24 小时到期自动解除 | 触发后推进 `now_mono` 86400s 调用 `tick` | 状态恢复 `Normal`，产出 `REMOVE` 动作与 `AUTO_RELEASE` 事件 |
| ENG-05 | 手动限速覆盖自动限速 | `AutoLimited` 状态下调用 `set_manual(..., 永久)` | 变为 `ManualLimited`，产出新速率 `APPLY` 与 `MANUAL_LIMIT` 事件 |
| ENG-06 | 加入白名单立即解限 | `AutoLimited` 时调用 `update_config` 将该 IP 加入白名单 | 立即产出 `REMOVE` 动作与 `WHITELIST_RELEASE` 事件 |

---

### 3.8 `store.uc`（状态持久化与事件日志轮转）
- **职责边界**：负责 `state.json` 的原子读写、开机恢复时的 NTP 时钟跳变修正，以及 `events.log`（JSONL 格式）的追加、分页查询与大小轮转。
- **NTP 时钟跳变防护算法**：
  - 写入 `state.json` 时同时保存 `saved_wall`、`expire_wall`（0 表示永久）和 `remaining_sec`。
  - 启动加载时，若规则 `expire_wall > 0`：
    - 若 `now_wall >= saved_wall`（系统时间正常或已 NTP 同步）：`actual_rem = expire_wall - now_wall`；
    - 若 `now_wall < saved_wall`（NTP 尚未同步，时钟回退）：回退使用 `actual_rem = remaining_sec`。
    - 若 `actual_rem <= 0`，判定规则在关机期间已过期，丢弃该规则并追加一条 `AUTO_RELEASE`（备注“重启清理过期规则”）日志。
- **导出函数签名**：
  - `create(sys, state_path, log_path, max_log_bytes)`
  - `save_state(active_rules, now_mono, now_wall)`
  - `load_state(now_wall)`：返回 `{ valid_rules: [...], expired_events: [...] }`。
  - `append_event(event_obj)`：追加日志并在超过 `max_log_bytes`（默认 256KB）时保留最新 70% 记录完成轮转。
  - `query_logs(limit, offset, filter_type, filter_ip)`
  - `clear_logs()`
- **独立单元测试用例**：

| 用例 ID | 测试场景 | Mock 条件 | 预期输出 |
| :--- | :--- | :--- | :--- |
| STR-01 | 正常重启剩余时间计算 | `saved_wall=1000`, `expire_wall=2000`, `now_wall=1300` | 恢复规则 `remaining_sec == 700` |
| STR-02 | NTP 未同步时钟回退防护 | `saved_wall=1765425000`, `remaining_sec=5000`, 开机 `now_wall=100` | 识别时钟异常，按 `remaining_sec=5000` 恢复 |
| STR-03 | 关机期间已过期清理 | `saved_wall=1000`, `expire_wall=2000`, `now_wall=2500` | 不恢复该规则，产出 1 条过期清理事件 |
| STR-04 | 日志超限自动轮转 | 写入日志使文件超过 `max_log_bytes` | 触发截断保留最新记录，文件大小回落至阈值内 |

---

## 4. 底层 `nftables` 与 `tc` 命令模板

### 4.1 `nftables` 规则模板（流量统计 + 上传打标）
为保证 `/etc/init.d/firewall restart` 不丢失规则，插件通过 `/etc/hotplug.d/firewall/99-ipratelimit` 在每次 `fw4` 重载后通知 `ipratelimitd` 重建以下独立表：

```nft
table inet ipratelimit {
    # 动态流量统计集合：自动为经过 forward 的 LAN IPv4 维护字节计数器
    set acct_up {
        type ipv4_addr
        flags dynamic, timeout
        timeout 5m
    }
    set acct_down {
        type ipv4_addr
        flags dynamic, timeout
        timeout 5m
    }

    # 上传限速打标映射表：LAN IP -> fwmark (0x10000 + class_id)
    map limit_up_mark {
        type ipv4_addr : mark
    }

    chain forward {
        type filter hook forward priority filter - 5; policy accept;

        # 1. 上传统计与打标 (LAN -> WAN，位于 SNAT 之前，LAN 源 IP 清晰可见)
        iifname "br-lan" oifname "pppoe-wan" update @acct_up { ip saddr counter }
        iifname "br-lan" oifname "pppoe-wan" meta mark set ip saddr map @limit_up_mark

        # 2. 下载统计 (WAN -> LAN)
        iifname "pppoe-wan" oifname "br-lan" update @acct_down { ip daddr counter }
    }
}
```
> **说明**：`acct_up` 与 `acct_down` 使用 `flags dynamic, timeout`（5 分钟无流量自动老化），无需守护进程枚举网段，即可支持任意 `/24` 或多网段数千台终端；`limit_up_mark` 通过 `nft add element inet ipratelimit limit_up_mark { 192.168.1.50 : 0x1000a }` 实现 $O(1)$ 动态增删。

### 4.2 `tc` 双向限速命令行模板

1. **初始化根队列（`shaper.init()`）**：
   ```bash
   # 下行队列 (br-lan 出口，默认未限速流量走 1:1 满速通道)
   tc qdisc del dev br-lan root 2>/dev/null || true
   tc qdisc add dev br-lan root handle 1: htb default 1 r2q 100
   tc class add dev br-lan parent 1: classid 1:1 htb rate 10000mbit ceil 10000mbit

   # 上行队列 (wan 出口，默认未限速流量走 1:1 满速通道)
   tc qdisc del dev pppoe-wan root 2>/dev/null || true
   tc qdisc add dev pppoe-wan root handle 1: htb default 1 r2q 100
   tc class add dev pppoe-wan parent 1: classid 1:1 htb rate 10000mbit ceil 10000mbit
   ```

2. **为指定 IP（假设分配 `class_id = 10` / `0x000a`，`mark = 0x1000a`）添加限速**：
   ```bash
   # 下行限速 2048 Kbps (br-lan egress 按 dst ip 匹配)
   tc class replace dev br-lan parent 1: classid 1:10 htb rate 2048kbit ceil 2048kbit
   tc qdisc replace dev br-lan parent 1:10 handle 10: fq_codel
   tc filter replace dev br-lan protocol ip parent 1:0 prio 10 handle 10 u32 \
       match ip dst 192.168.1.50/32 flowid 1:10

   # 上行限速 1024 Kbps (nftables 打标 + wan egress 按 fwmark 匹配)
   nft add element inet ipratelimit limit_up_mark '{ 192.168.1.50 : 0x1000a }'
   tc class replace dev pppoe-wan parent 1: classid 1:10 htb rate 1024kbit ceil 1024kbit
   tc qdisc replace dev pppoe-wan parent 1:10 handle 10: fq_codel
   tc filter replace dev pppoe-wan protocol ip parent 1:0 prio 10 handle 0x1000a fw flowid 1:10
   ```

3. **解除指定 IP 限速与清理 Flow Offloading 存量连接**：
   ```bash
   # 移除下行限速
   tc filter del dev br-lan parent 1:0 prio 10 handle 10 u32 2>/dev/null || true
   tc class del dev br-lan classid 1:10 2>/dev/null || true

   # 移除上行限速
   nft delete element inet ipratelimit limit_up_mark '{ 192.168.1.50 }' 2>/dev/null || true
   tc filter del dev pppoe-wan parent 1:0 prio 10 handle 0x1000a fw 2>/dev/null || true
   tc class del dev pppoe-wan classid 1:10 2>/dev/null || true

   # 触发限速时清理存量 conntrack（强制已建立的 offload 连接回退到慢速路径受控）
   conntrack -D -s 192.168.1.50 2>/dev/null || true
   conntrack -D -d 192.168.1.50 2>/dev/null || true
   ```

---

## 5. 核心业务流程时序图

### 5.1 周期采样、连续超限触发与到期恢复时序图

```mermaid
sequenceDiagram
    participant T as 定时器 (每 2s)
    participant D as ipratelimitd
    participant C as collector.uc
    participant E as engine.uc
    participant SH as shaper.uc
    participant ST as store.uc

    T->>D: 触发 tick
    D->>C: sample()
    C-->>D: 返回各 IP 上下行速率 Map
    D->>E: tick(samples, now_mono, discovery)
    Note over E: 1. 过滤白名单<br/>2. 累加连续超限/容错计时<br/>3. 检查 24h 到期规则
    E-->>D: 返回 { actions, events }

    alt 存在 APPLY 或 REMOVE 动作
        D->>SH: apply_limit() / remove_limit()
        D->>ST: save_state(active_rules, now_mono, now_wall)
    end

    loop 每条产生的事件
        D->>ST: append_event(event)
    end
```

### 5.2 管理员手动限速覆盖与手动解除时序图

```mermaid
sequenceDiagram
    participant UI as LuCI 前端
    participant UBUS as rpcd / ubus
    participant D as ipratelimitd
    participant E as engine.uc
    participant SH as shaper.uc
    participant ST as store.uc

    UI->>UBUS: call ipratelimit set_manual(ip, up, down, dur)
    UBUS->>D: 转发请求
    D->>E: set_manual(...)
    Note over E: 无论当前是 Normal/Observing/AutoLimited<br/>直接切换为 ManualLimited 覆盖原规则
    E-->>D: 返回 { actions: [APPLY], events: [MANUAL_LIMIT] }
    D->>SH: apply_limit(ip, up, down)
    D->>ST: save_state(...) & append_event(...)
    D-->>UI: 返回 { ok: true }

    UI->>UBUS: call ipratelimit release(ip)
    UBUS->>D: 转发请求
    D->>E: release(ip, now_mono)
    E-->>D: 返回 { actions: [REMOVE], events: [MANUAL_RELEASE] }
    D->>SH: remove_limit(ip)
    D->>ST: save_state(...) & append_event(...)
    D-->>UI: 返回 { ok: true }
```

### 5.3 路由器重启恢复与 `fw4` 重载恢复时序图

```mermaid
sequenceDiagram
    participant BOOT as procd 启动 / fw4 hotplug
    participant D as ipratelimitd
    participant ST as store.uc
    participant E as engine.uc
    participant SH as shaper.uc

    BOOT->>D: 启动服务 (或发送 reload 信号)
    D->>SH: init() 创建 nft 表与 tc 根队列
    D->>ST: load_state(now_wall)
    ST-->>D: 返回有效规则列表 valid_rules 与已过期清理事件
    D->>E: restore_rules(valid_rules, now_mono)
    loop 每条未过期的持久化规则
        D->>SH: apply_limit(rule.ip, rule.up, rule.down)
    end
    Note over D: 若由 fw4 hotplug 触发重载，则直接从 engine 当前快照重放所有生效中规则至 nft/tc
```

---

## 6. 独立测试与集成验证方案

### 6.1 开发机本地独立单元测试（Mock 模式）
在 Linux 开发机上安装 `ucode`（或使用 OpenWrt SDK 中的 `ucode` 二进制），通过 `tests/mock_sys.uc` 注入虚拟时钟、虚拟文件系统与命令录制器，执行 `tests/run_all.sh`：
- **完全隔离**：7 个核心模块（`config`、`whitelist`、`discovery`、`collector`、`shaper`、`engine`、`store`）各自拥有独立的 `test_<module>.uc` 文件，互不依赖即可单独运行。
- **时间快进验证**：在 `test_engine.uc` 中通过 `mock_sys.advance_time(300)` 与 `advance_time(86400)` 在毫秒内完成“5 分钟触发”和“24 小时解除”的全路径测试。

### 6.2 OpenWrt 25.12 目标环境集成测试
将编译打包好的 `.apk` 安装到 OpenWrt 25.12 路由器或 QEMU x86_64 虚拟机后执行以下端到端验证：
1. **双向测速验证**：使用 `iperf3` 在 LAN 客户端对 WAN 服务端分别进行上行与下行打流，核对 LuCI 实时速率与 `iperf3` 实测值误差在 `±10%` 以内；触发限速后核对实际吞吐稳定在设定目标值。
2. **防火墙重载韧性验证**：在限速生效期间执行 `/etc/init.d/firewall restart`，检查 `nft list table inet ipratelimit` 与 `tc class show dev br-lan` 是否自动恢复且限速持续有效。
3. **重启持久化验证**：在限速倒计时期间执行 `reboot`，路由器重启并完成 NTP 对时后，核对 LuCI 中该 IP 仍处于限速状态且剩余时间正确衔接。
