# 模块任务清单：discovery（DHCP 与 Neighbor 终端发现）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/discovery.uc`
- `tests/test_discovery.uc`

**前置依赖**：`sys_adapter`（单测仅需 `tests/mock_sys.uc`）  
**设计参考**：[detailed-design.md § 3.4](file:///home/ubuntu/openwrt/doc/detailed-design.md#L142-L155)

---

## 子任务清单

- [x] **1. 实现 `/tmp/dhcp.leases` 解析逻辑**
  - 通过 `sys.read_file("/tmp/dhcp.leases")` 读取内容，按行解析 `<expire> <mac> <ip> <hostname> <client_id>`。
  - 忽略空行、注释行或字段不足的残缺行；`hostname` 为 `*` 时标准化为 `null`。
- [x] **2. 实现内核 Neighbor/ARP 表兜底解析**
  - 调用 `sys.exec(["ip", "-4", "-j", "neigh", "show", "dev", lan_ifname])`，解析 JSON 中的 `dst`（IP）和 `lladdr`（MAC）。
  - 过滤掉 `FAILED` / `INCOMPLETE` 等无效状态（保留 `REACHABLE`、`STALE`、`DELAY`、`PERMANENT`）。
- [x] **3. 实现 `refresh()` 与 `lookup(ip)`**
  - 合并 DHCP 租约（优先提供 `hostname` + `mac`）与 Neighbor 表（补充静态 IP 的 `mac`）。
  - `lookup(ip)` 返回 `{ mac: string | null, hostname: string | null }`。
- [x] **4. 编写独立单元测试 `tests/test_discovery.uc`**
  - 覆盖用例 `DISC-01`（正常解析 DHCP 租约）、`DISC-02`（静态 IP 仅在 Neighbor 表中）、`DISC-03`（文件缺失或格式异常不崩溃）。

## 验收标准
- 在开发机执行 `ucode tests/test_discovery.uc` 全部断言通过。
