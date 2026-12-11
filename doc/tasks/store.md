# 模块任务清单：store（状态持久化与事件日志轮转）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/store.uc`
- `tests/test_store.uc`

**前置依赖**：`sys_adapter`（单测仅需 `tests/mock_sys.uc`）  
**设计参考**：[detailed-design.md § 3.8](file:///home/ubuntu/openwrt/doc/detailed-design.md#L250-L273)

---

## 子任务清单

- [x] **1. 实现 `save_state(active_rules, now_mono, now_wall)` 原子写入**
  - 序列化 `version`、`saved_wall` 与每条生效规则（含 `expire_wall`、`remaining_sec`）。
  - 先写入 `<state_path>.tmp`，成功后再调用 `sys.rename` 原子替换 `<state_path>`，避免断电损坏状态文件。
- [x] **2. 实现 `load_state(now_wall)` 与 NTP 时钟跳变防护**
  - 读取并解析 `state.json`（文件不存在或 JSON 损坏时安全返回空列表）。
  - 对 `expire_wall > 0` 的规则执行 NTP 跳变判断：若 `now_wall >= saved_wall` 则计算 `expire_wall - now_wall`，否则回退使用 `remaining_sec`。
  - 过滤已过期规则（`actual_rem <= 0`），返回 `{ valid_rules, expired_events }`。
- [x] **3. 实现 `append_event(event_obj)` 与日志大小轮转**
  - 将事件格式化为单行 JSON（JSONL）追加到 `events.log`。
  - 通过 `sys.file_stat` 检查文件大小，若超过 `max_log_bytes`（默认 256KB），截断保留最新 70% 的日志行并原子替换文件。
- [x] **4. 实现 `query_logs(limit, offset, filter_type, filter_ip)` 与 `clear_logs()`**
  - 支持倒序（最新在前）分页读取，支持按事件类型与 IP 子串筛选。
- [x] **5. 编写独立单元测试 `tests/test_store.uc`**
  - 覆盖用例 `STR-01`（正常重启剩余时间）、`STR-02`（NTP 未同步时钟回退防护）、`STR-03`（关机过期清理）、`STR-04`（日志超限轮转）及分页查询测试。

## 验收标准
- 在开发机执行 `ucode tests/test_store.uc` 全部断言通过。
