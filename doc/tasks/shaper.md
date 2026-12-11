# 模块任务清单：shaper（tc + nft mark 双向限速与 ID 分配）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/shaper.uc`
- `tests/test_shaper.uc`

**前置依赖**：`sys_adapter`（单测仅需 `tests/mock_sys.uc`）  
**设计参考**：[detailed-design.md § 3.6](file:///home/ubuntu/openwrt/doc/detailed-design.md#L180-L201)、[§ 4.2](file:///home/ubuntu/openwrt/doc/detailed-design.md#L363-L404)

---

## 子任务清单

- [x] **1. 实现 Class / Mark ID 分配器**
  - 管理 `10 ~ 65530` 范围内的整数 ID 池，维护 `ip -> id` 与已释放空闲队列。
  - 同一 IP 重复下发限速时复用已有 ID；解除限速时回收 ID 供后续新 IP 使用。
- [x] **2. 实现 `tc` 根队列初始化与卸载**
  - 实现 `init()`：在 `lan_ifname` 与 `wan_ifname` 分别挂载 `htb default 1` 根队列及 `1:1` 满速默认类。
  - 实现 `teardown()`：清理两个接口上的 `tc` 根队列（容错处理）。
- [x] **3. 实现 `apply_limit(ip, up_kbps, down_kbps)`**
  - 若 `down_kbps > 0`：在 `lan_ifname` 执行 `tc class replace`、`fq_codel` 与 `u32 match ip dst` 过滤器；若 `down_kbps == 0` 且此前存在下行限制，则清理下行规则。
  - 若 `up_kbps > 0`：向 `nftables` `limit_up_mark` 添加 `ip : 0x10000 + id`，并在 `wan_ifname` 执行 `tc class replace`、`fq_codel` 与 `fw` mark 过滤器；若 `up_kbps == 0` 则清理上行规则。
  - 若 `clear_conntrack == true`，执行 `conntrack -D -s <ip>` 与 `conntrack -D -d <ip>` 清理存量加速连接。
- [x] **4. 实现 `remove_limit(ip)`**
  - 清理指定 IP 在 `lan_ifname` 与 `wan_ifname` 的 `tc filter`、`tc class` 及 `limit_up_mark` 元素，并归还 ID。
- [x] **5. 实现 `check_flow_offloading()`**
  - 通过 `sys.uci_get_all("firewall")` 检查 `flow_offloading` 与 `flow_offloading_hw` 开关状态并返回 `{ sw_offload, hw_offload }`。
- [x] **6. 编写独立单元测试 `tests/test_shaper.uc`**
  - 覆盖用例 `SHP-01`（初始化根队列）、`SHP-02`（单向限速）、`SHP-03`（更新速率复用 ID）、`SHP-04`（解除并回收 ID）、`SHP-05`（清理 conntrack）。

## 验收标准
- 在开发机执行 `ucode tests/test_shaper.uc` 全部断言通过。
