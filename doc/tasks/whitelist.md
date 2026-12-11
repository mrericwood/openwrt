# 模块任务清单：whitelist（IP / CIDR / MAC 白名单引擎）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/whitelist.uc`
- `tests/test_whitelist.uc`

**前置依赖**：无（纯计算模块）  
**设计参考**：[detailed-design.md § 3.3](file:///home/ubuntu/openwrt/doc/detailed-design.md#L124-L138)

---

## 子任务清单

- [x] **1. 实现 IPv4 与 CIDR 转换工具函数**
  - 实现 `ipv4_to_int(ip_str)`（校验 4 段合法性并返回 32 位无符号整数，非法返回 `null`）。
  - 实现 `parse_cidr(cidr_str)`（解析 `ip/prefix`，计算网络地址与掩码，如 `192.168.1.240/28`）。
- [x] **2. 实现 MAC 地址规范化工具函数**
  - 实现 `normalize_mac(mac_str)`：去除 `:` / `-` / `.` 并统一转为小写 12 位十六进制字符串，校验长度与字符合法性。
- [x] **3. 实现 `compile(entries, self_ips)`**
  - 分类编译路由器自身 IP、单 IP、CIDR 网段和 MAC 地址到内部查找结构。
  - 遇到格式非法的条目时跳过并收集到返回的告警列表中，不中断整体编译。
- [x] **4. 实现 `is_exempt(ip, mac)`**
  - 依次检查自身 IP、精确 IP、CIDR 掩码匹配及规范化后的 MAC 匹配，任一命中返回 `true`。
- [x] **5. 编写独立单元测试 `tests/test_whitelist.uc`**
  - 覆盖用例 `WL-01`（精确 IP）、`WL-02`（CIDR 边界 `.241` 与 `.239`）、`WL-03`（MAC 大小写及分隔符兼容）、`WL-04`（自身 IP 自动豁免）及非法条目容错。

## 验收标准
- 在开发机执行 `ucode tests/test_whitelist.uc` 全部断言通过。
