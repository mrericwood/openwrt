# 模块任务清单：engine（核心状态机与优先级仲裁引擎）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/engine.uc`
- `tests/test_engine.uc`

**前置依赖**：`whitelist`（纯内存逻辑，无任何系统副作用）  
**设计参考**：[detailed-design.md § 3.7](file:///home/ubuntu/openwrt/doc/detailed-design.md#L205-L246)

---

## 子任务清单

- [x] **1. 定义状态机数据结构与初始化**
  - 实现 `create(config, whitelist)`，维护 `ip_states` 映射表及活跃限速集合。
- [x] **2. 实现 `tick(samples, now_mono, discovery)` 采样推进与容错逻辑**
  - 跳过命中 `whitelist.is_exempt(ip, mac)` 的终端。
  - 针对 `Normal` / `Observing` 状态分别累加上传、下载超限秒数 `dt`；当速率回落低于阈值时累加 `grace_up_used` / `grace_down_used`，仅当超出 `grace_seconds` 时清零连续超限计时器。
  - 达到 `detect_duration`（默认 300s）时切换为 `AutoLimited`，支持 `limit_both_dirs` 配置，生成 `APPLY` 动作与 `AUTO_LIMIT` 事件。
  - 检查所有 `AutoLimited` 与非永久 `ManualLimited` 规则：当 `now_mono >= limit_expire_mono` 时恢复 `Normal`，生成 `REMOVE` 动作与 `AUTO_RELEASE` 事件。
  - 清理长时间离线（如 >60s 无流量）且处于 `Normal` 状态的空闲记录。
- [x] **3. 实现 `set_manual(...)` 与 `release(ip, now_mono)`**
  - `set_manual` 支持任意 IP（即使尚未产生流量）直接切换为 `ManualLimited`，覆盖已有 `AutoLimited` 规则，产出 `APPLY` 动作与 `MANUAL_LIMIT` 事件。
  - `release` 立即解除 `AutoLimited` 或 `ManualLimited`，清零观察计时器，产出 `REMOVE` 动作与 `MANUAL_RELEASE` 事件。
- [x] **4. 实现 `restore_rules(saved_rules, now_mono)` 与 `update_config(...)`**
  - 启动时将持久化规则注入状态机。
  - `update_config` 热更新阈值或白名单；若当前受限 IP 新命中白名单，立即产出 `REMOVE` 动作与 `WHITELIST_RELEASE` 事件。
- [x] **5. 实现 `get_snapshot()` 与 `get_active_rules()`**
  - 为 `ubus status` 与 `store.save_state` 提供只读状态快照（含剩余倒计时秒数计算）。
- [x] **6. 编写独立单元测试 `tests/test_engine.uc`**
  - 覆盖用例 `ENG-01`（连续 300s 触发）、`ENG-02`（容错窗口内不重置）、`ENG-03`（超容错重置）、`ENG-04`（24h 到期解除）、`ENG-05`（手动覆盖自动）、`ENG-06`（白名单立即解限）。

## 验收标准
- 在开发机执行 `ucode tests/test_engine.uc` 全部断言通过。
