# 模块任务清单：config（UCI 配置解析与动态接口发现）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/config.uc`
- `tests/test_config.uc`

**前置依赖**：`sys_adapter`（单测仅需 `tests/mock_sys.uc`）  
**设计参考**：[detailed-design.md § 3.2](file:///home/ubuntu/openwrt/doc/detailed-design.md#L86-L120)

---

## 子任务清单

- [x] **1. 编写默认 UCI 配置文件**
  - 创建 `ipratelimit/files/etc/config/ipratelimit`，包含 `global`、`whitelist` 示例与字段注释（参考 [detailed-design.md § 5.1](file:///home/ubuntu/openwrt/doc/detailed-design.md#L334-L361)）。
- [x] **2. 实现 `config.uc` 基础结构与默认值填充**
  - 实现 `create(sys)` 与 `load()`，调用 `sys.uci_get_all("ipratelimit")`。
  - 缺失可选字段时填充默认值（`sample_interval=2`, `detect_duration=300`, `grace_seconds=10`, `penalty_duration=86400` 等）。
- [x] **3. 实现参数合法性校验与边界钳位**
  - 校验整数范围（如 `sample_interval` 限制在 `[1..10]`、`detect_duration >= 10`、`grace_seconds >= 0`），返回 `{ ok, config, errors }`。
- [x] **4. 实现动态 WAN 与 LAN 接口解析**
  - 实现 `resolve_wan_ifname(logical_wan)`：通过 `sys.ubus_call("network.interface." + logical_wan, "status", {})` 读取 `l3_device`（兼容 `pppoe-wan`），失败时回退到配置值。
  - 实现 `resolve_lan_ips(lan_ifname)`：通过 `sys.exec(["ip", "-4", "-j", "addr", "show", "dev", lan_ifname])` 解析路由器自身 IPv4 地址列表。
- [x] **5. 解析白名单与静态手动规则列表**
  - 从 UCI 匿名/具名 section 中提取 `whitelist` 数组与 `manual_rule` 数组。
- [x] **6. 编写独立单元测试 `tests/test_config.uc`**
  - 覆盖用例 `CFG-01`（完整配置 + 动态 WAN）、`CFG-02`（默认值填充）、`CFG-03`（非法参数校验）、`CFG-04`（WAN 未拨号回退）。

## 验收标准
- 在开发机执行 `ucode tests/test_config.uc` 全部断言通过。
