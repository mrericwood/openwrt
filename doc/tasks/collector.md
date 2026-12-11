# 模块任务清单：collector（nftables 流量采集与速率计算）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/collector.uc`
- `tests/test_collector.uc`

**前置依赖**：`sys_adapter`（单测仅需 `tests/mock_sys.uc`）  
**设计参考**：[detailed-design.md § 3.5](file:///home/ubuntu/openwrt/doc/detailed-design.md#L159-L176)、[§ 4.1](file:///home/ubuntu/openwrt/doc/detailed-design.md#L332-L361)

---

## 子任务清单

- [x] **1. 实现 `nftables` 统计表初始化与销毁**
  - 实现 `init_table()`：生成并执行 `nft -f -` 脚本创建 `inet ipratelimit` 表、`acct_up` / `acct_down` 动态 `set`（带 `counter` 与 `5m` 超时）及 `forward` 链（参考 § 4.1 模板）。
  - 实现 `destroy_table()`：执行 `nft delete table inet ipratelimit`（忽略不存在错误）。
- [x] **2. 实现 `nft -j list table inet ipratelimit` JSON 解析器**
  - 从 `nftables` JSON 输出中提取 `acct_up` 和 `acct_down` 集合中每个 IP 元素对应的 `bytes` 累计值。
  - 兼容集合为空或 JSON 解析失败的异常情况。
- [x] **3. 实现双向速率计算与基线/重置处理**
  - 在 `sample()` 中记录上一次采样时间 `prev_mono` 与各 IP 字节数 `prev_bytes`。
  - 计算 `kbps = (curr_bytes - prev_bytes) * 8 / dt / 1024`。
  - 处理首次采样（返回 `0`）以及 `curr_bytes < prev_bytes`（如 `fw4` 重载导致计数器清零时，速率记为 `0` 并重置基线）。
- [x] **4. 编写独立单元测试 `tests/test_collector.uc`**
  - 覆盖用例 `COL-01`（首次采样基线）、`COL-02`（2 秒差值精准换算为 Kbps）、`COL-03`（计数器归零容错）。

## 验收标准
- 在开发机执行 `ucode tests/test_collector.uc` 全部断言通过。
