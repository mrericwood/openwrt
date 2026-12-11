# 模块任务清单：sys_adapter（系统抽象层与测试底座）

**对应源码**：
- `ipratelimit/files/usr/share/ipratelimit/sys_adapter.uc`
- `tests/mock_sys.uc`
- `tests/run_all.sh`

**前置依赖**：无（所有其他模块的注入底座）  
**设计参考**：[detailed-design.md § 3.1](file:///home/ubuntu/openwrt/doc/detailed-design.md#L64-L82)

---

## 子任务清单

- [x] **1. 初始化项目目录骨架**
  - 创建 `ipratelimit/files/usr/share/ipratelimit/` 与 `tests/` 目录。
- [x] **2. 实现生产环境 `sys_adapter.uc`**
  - 引入 `ucode` 标准库（`fs`、`uci`、`ubus`、`log`）。
  - 实现并导出标准接口：`exec(cmd_array)`、`read_file(path)`、`write_file(path, content)`、`rename(src, dst)`、`file_stat(path)`、`now_mono()`（`clock(true)`）、`now_wall()`（`time()`）、`uci_get_all(pkg)`、`ubus_call(obj, method, params)`、`log_syslog(level, msg)`。
- [x] **3. 实现开发机测试用 `tests/mock_sys.uc`**
  - 实现内存虚拟文件系统（支持 `set_file`、`get_file`、`read_file`、`write_file`、`rename`、`file_stat`）。
  - 实现虚拟时钟（支持 `set_mono`、`advance_time(sec)`、`set_wall`、`now_mono`、`now_wall`）。
  - 实现命令执行桩与录制器（支持按命令前缀注册预设返回值，并记录所有 `exec` 调用历史供断言）。
  - 实现 `uci_get_all`、`ubus_call` 的 Mock 桩注册与 `log_syslog` 录制。
- [x] **4. 实现轻量断言库与测试运行脚本 `tests/run_all.sh`**
  - 在 `tests/` 中提供通用 `assert_eq`、`assert_true`、`assert_deep_eq` 辅助函数。
  - 编写 `tests/run_all.sh`，自动发现并运行 `tests/test_*.uc`，输出通过/失败统计及非零退出码。

## 验收标准
- 运行 `ucode -e "import * as m from './tests/mock_sys.uc'; ..."` 可正常创建 Mock 实例并推进虚拟时间、读写虚拟文件。
