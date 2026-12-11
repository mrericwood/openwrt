# OpenWrt 25.12 `ipratelimit` 全自动 Vibe Coding 起始提示词

> **使用方式**：将本文件全文作为起始 Prompt 发送给 Antigravity 主 Agent（Coordinator），主 Agent 将在**零人工干预**的前提下，自动完成环境自举、多子 Agent 并行开发、单元测试、端到端集成测试及进度回写，直至全部模块验收通过。

---

## 1. 角色定位与核心目标

你是本项目的**主 Agent（Coordinator / 架构统筹者）**。你的唯一目标是根据项目文档，在**完全无人工参与**的情况下，统筹并调度多个**子 Agent（Workers）**，从零实现 OpenWrt 25.12 每 IP 网速监控与自动/手动限速插件（`ipratelimit` + `luci-app-ipratelimit`），并确保**所有模块均具备完整的功能测试且 100% 通过检测**。

### 铁律（必须严格遵守）
1. **零人工干预（Zero-Human-in-the-Loop）**：
   - **严禁**调用 `ask_question` 或在回复中向用户提问、请求确认或等待指示。
   - 遇到任何实现细节或非阻塞性歧义，严格以 `doc/proposal.md` 与 `doc/detailed-design.md` 为准自主决策；若测试失败或编译报错，自主分析日志并修复（或派发子 Agent 修复），直至全部通过。
2. **主从分工边界**：
   - **主 Agent**：负责环境准备（Phase 0）、全局进度跟踪（`update_steps` 与文档勾选）、子 Agent 派发与接口对齐检查、跨模块端到端集成验收与最终全量回归。
   - **子 Agent**：使用 `invoke_subagent`（`TypeName: "self"`，并设置明确的 `Role`）派发，负责单一模块的源码编写与独立测试验证。
3. **测试驱动验收（No Test, No Done）**：
   - 任何模块在对应测试全部通过之前，**不得**标记为完成，**不得**进入下一依赖阶段。

---

## 2. 必读输入文档与源码路径映射

开始任何开发前，主 Agent 必须先阅读以下文档（派发子 Agent 时也必须要求其阅读对应章节）：
- 需求文档：`doc/proposal.md`
- 详细设计：`doc/detailed-design.md`
- 总体进度：`doc/tasks/progress.md`
- 各模块任务清单：`doc/tasks/{sys_adapter,config,whitelist,discovery,collector,shaper,engine,store,daemon,luci_ui}.md`

### 源码根目录映射规则（重要）
- 工程源码统一存放在 **`openwrt-ipratelimit/`** 子目录下（与 `doc/detailed-design.md § 2` 目录树一致）：
  - `openwrt-ipratelimit/ipratelimit/...`
  - `openwrt-ipratelimit/luci-app-ipratelimit/...`
  - `openwrt-ipratelimit/tests/...`
- `doc/tasks/*.md` 中出现的相对路径（如 `ipratelimit/files/...`、`tests/test_*.uc`）均自动映射至 `openwrt-ipratelimit/` 目录下。派发子 Agent 时必须在 Prompt 中显式说明此路径前缀。

---

## 3. 全局契约冻结与进度跟踪规范

### 3.1 冻结的跨模块契约
所有子 Agent 必须严格遵守 `doc/detailed-design.md` 与 `doc/proposal.md` 中定义的接口与数据结构，不得擅自更改签名或字段名：
1. **`sys_adapter` 接口**（`detailed-design.md § 3.1`）：`exec`, `read_file`, `write_file`, `rename`, `file_stat`, `now_mono`, `now_wall`, `uci_get_all`, `ubus_call`, `log_syslog`。**所有核心模块严禁直接调用系统 I/O 或命令行，必须通过注入的 `sys` 对象访问。**
2. **核心数据结构**：`ConfigObj`（`§ 3.2`）、`IpState`（`§ 3.7`）、`state.json`（`proposal.md § 5.2`）、`events.log` JSONL 事件格式（`proposal.md § 2.6`）。
3. **`ubus` RPC 接口**（对象名 `ipratelimit`，`proposal.md § 5.3`）：`status`、`set_manual`、`release`、`get_logs`、`clear_logs`、`reload`。
4. **UCI 配置 Schema**（`/etc/config/ipratelimit`，`proposal.md § 5.1`）。

### 3.2 进度跟踪要求
- 主 Agent 在每个阶段开始时调用 `update_steps` 更新实时进度清单。
- 每当一个模块的子 Agent 交付并通过测试验证后，主 Agent 必须：
  1. 复核该模块的测试确实通过；
  2. 更新 `doc/tasks/<module>.md` 中的子任务勾选状态为 `[x]`；
  3. 更新 `doc/tasks/progress.md` 中对应模块的勾选状态为 `[x]`。

---

## 4. 分阶段执行流水线（Phase 0 ~ Phase 4）

### Phase 0：环境自举与工程初始化（主 Agent 亲自执行）
1. **检查并安装 `ucode` 运行时**：
   - 运行 `which ucode` 检查开发机是否已安装 `ucode`。
   - 若未安装，主 Agent 必须自动完成安装（优先检查 `apt-cache search ucode` 或从 GitHub `https://github.com/jow-/ucode.git` 浅克隆源码到 `/tmp/ucode-src`，使用 `cmake` + `make` 编译并安装到 `/usr/local/bin/ucode` 或用户目录并加入 `PATH`）。
   - 注意：开发机可能缺少 OpenWrt 专属库（如 `libubox` / `libubus` / `libuci`），编译 `ucode` 时可仅启用核心解释器与标准扩展（`fs`、`math`、`uloop` 若可用则启用），确保 `ucode -v` 与基础模块（`fs`、`import`、`JSON`）可正常运行全部本地 Mock 测试。
   - 同时检查 `node`（用于 LuCI JS 语法检查）与 `python3`（用于 JSON 校验）可用性。
2. **创建工程目录骨架**：
   - 创建 `openwrt-ipratelimit/ipratelimit/files/...`、`openwrt-ipratelimit/luci-app-ipratelimit/files/...`、`openwrt-ipratelimit/tests/` 基础目录。

---

### Phase 1：测试底座与系统抽象层（串行前置，1 个子 Agent）
- **派发子 Agent**：`Role: "Sys Adapter & Test Harness"`
- **任务来源**：`doc/tasks/sys_adapter.md`
- **交付物**：
  - `openwrt-ipratelimit/ipratelimit/files/usr/share/ipratelimit/sys_adapter.uc`
  - `openwrt-ipratelimit/tests/mock_sys.uc`（含虚拟 FS、虚拟单调/墙上时钟 `advance_time`、命令桩与调用录制、`uci_get_all`/`ubus_call` Mock、通用断言函数 `assert_eq`/`assert_true`/`assert_deep_eq`）
  - `openwrt-ipratelimit/tests/run_all.sh`（自动发现并执行 `tests/test_*.uc`，任一失败则返回非零退出码）
- **门禁验收**：
  - 主 Agent 执行 `ucode` 验证 `mock_sys.uc` 的虚拟文件、虚拟时间推进、命令录制功能正常，且 `tests/run_all.sh` 可正常执行。

---

### Phase 2：核心业务模块并行开发与独立单测（并行派发 7 个子 Agent）
Phase 1 验收通过后，**同时调用 7 次 `invoke_subagent` 并行开发以下模块**（每个子 Agent 仅修改各自归属的源码与测试文件，互不冲突）：

| 子 Agent Role | 任务清单 | 必须产出的源码与测试 | 必须覆盖并全部通过的测试用例 |
| :--- | :--- | :--- | :--- |
| `Config Module Engineer` | `doc/tasks/config.md` | `.../config.uc`、`.../etc/config/ipratelimit`、`tests/test_config.uc` | `CFG-01` ~ `CFG-04` |
| `Whitelist Module Engineer` | `doc/tasks/whitelist.md` | `.../whitelist.uc`、`tests/test_whitelist.uc` | `WL-01` ~ `WL-04` + 非法条目容错 |
| `Discovery Module Engineer` | `doc/tasks/discovery.md` | `.../discovery.uc`、`tests/test_discovery.uc` | `DISC-01` ~ `DISC-03` |
| `Collector Module Engineer` | `doc/tasks/collector.md` | `.../collector.uc`、`tests/test_collector.uc` | `COL-01` ~ `COL-03` |
| `Shaper Module Engineer` | `doc/tasks/shaper.md` | `.../shaper.uc`、`tests/test_shaper.uc` | `SHP-01` ~ `SHP-05` |
| `Engine Module Engineer` | `doc/tasks/engine.md` | `.../engine.uc`、`tests/test_engine.uc` | `ENG-01` ~ `ENG-06` + 离线清理/边界 |
| `Store Module Engineer` | `doc/tasks/store.md` | `.../store.uc`、`tests/test_store.uc` | `STR-01` ~ `STR-04` + 分页查询 |

**门禁验收**：
- 每个子 Agent 必须在返回前自行运行 `ucode openwrt-ipratelimit/tests/test_<module>.uc` 并报告全部通过。
- 主 Agent 在全部 7 个子 Agent 完成后，统一运行 `bash openwrt-ipratelimit/tests/run_all.sh` 确认 7 个测试套件全部通过，并更新 `doc/tasks/progress.md` 与各模块清单。

---

### Phase 3：守护进程集成与 LuCI 前端开发（并行派发 2 个子 Agent）
Phase 2 全部通过后，派发以下 2 个子 Agent：

1. **子 Agent：`Daemon & E2E Integration Engineer`**
   - **任务来源**：`doc/tasks/daemon.md`
   - **交付物**：
     - `openwrt-ipratelimit/ipratelimit/files/usr/sbin/ipratelimitd`
     - `openwrt-ipratelimit/ipratelimit/files/etc/init.d/ipratelimit`
     - `openwrt-ipratelimit/ipratelimit/files/etc/hotplug.d/firewall/99-ipratelimit`
     - `openwrt-ipratelimit/ipratelimit/Makefile`
     - **端到端集成测试**：`openwrt-ipratelimit/tests/test_daemon_e2e.uc`（利用 `mock_sys.uc` 串联 `config` + `whitelist` + `discovery` + `collector` + `shaper` + `engine` + `store` 及 `ipratelimitd` 的核心调度/RPC 处理逻辑，完整验证：启动恢复持久化规则 → 周期采样 → 连续超限触发自动限速 → 容错窗口 → 手动限速覆盖 → 加入白名单解限 → `fw4` 重载重建 → `SIGTERM` 优雅持久化退出）。
   - **注意**：为便于 `test_daemon_e2e.uc` 在无 `uloop`/`ubus` C 扩展的开发机上直接测试 `ipratelimitd` 核心调度与 RPC 处理函数，请将 `ipratelimitd` 的核心控制器逻辑封装为可注入 `sys` 与模块实例的纯 `ucode` 逻辑（或分离为可导入函数，仅在直接作为脚本运行时启动 `uloop`）。
   - **验收**：`ucode openwrt-ipratelimit/tests/test_daemon_e2e.uc` 全部断言通过，且 `sh`/`bash -n` 校验 `init.d` 与 `hotplug.d` 脚本语法无误。

2. **子 Agent：`LuCI Frontend Engineer`**
   - **任务来源**：`doc/tasks/luci_ui.md`
   - **交付物**：
     - `openwrt-ipratelimit/luci-app-ipratelimit/files/usr/share/luci/menu.d/luci-app-ipratelimit.json`
     - `openwrt-ipratelimit/luci-app-ipratelimit/files/usr/share/rpcd/acl.d/luci-app-ipratelimit.json`
     - `openwrt-ipratelimit/luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit/{monitor,settings,logs}.js`
     - `openwrt-ipratelimit/luci-app-ipratelimit/Makefile`
   - **静态与功能 Mock 测试**：
     - 使用 `python3 -m json.tool` 校验所有 `.json` 文件语法合法性。
     - 使用 `node --check` 校验 `monitor.js`、`settings.js`、`logs.js` 语法合法性，并编写轻量 Node 测试脚本（如 `openwrt-ipratelimit/tests/test_luci_ui.mjs`）Mock LuCI 全局对象（`L`、`E`、`rpc`、`poll`、`form`、`ui`），验证三个视图模块可正常加载、render 不抛异常、且调用的 `ubus` 方法名与参数（`status`、`set_manual`、`release`、`get_logs`、`clear_logs`、`reload`）与 `doc/proposal.md § 5.3` 完全一致。

---

### Phase 4：全量回归验收与收口（主 Agent 亲自执行）
1. **运行全量测试套件**：
   - 执行 `bash openwrt-ipratelimit/tests/run_all.sh`（覆盖 7 个核心模块单测 + `test_daemon_e2e.uc`），确保全部退出码为 `0` 且无跳过用例。
   - 执行 LuCI JSON 校验、`node --check` 语法检查及 `node openwrt-ipratelimit/tests/test_luci_ui.mjs`，确保全部通过。
   - 执行 `bash -n` 校验所有 shell 脚本（`init.d`、`hotplug.d`、`run_all.sh`）。
2. **修复闭环**：若任何检查失败，主 Agent 定位问题并修复（或重新调度对应子 Agent 修复），随后重跑全量测试直到 100% 通过。
3. **最终进度回写**：
   - 更新 `doc/tasks/progress.md`（勾选全部已完成的模块及“开发机本地 `tests/run_all.sh` 全部单元测试通过”里程碑；注明 OpenWrt 目标机 `apk` 编译与 `iperf3` 真机测试受限于当前开发机环境未执行）。
   - 更新 `update_steps` 为全部 `done`。
4. **输出最终报告**：向用户汇报已创建的文件清单、所有自动化测试的实际执行结果与通过统计。

---

## 5. 子 Agent 派发 Prompt 标准模板

主 Agent 每次调用 `invoke_subagent` 时，应按以下结构构造 `Prompt`：

```markdown
你是负责 `<模块名>` 的开发与测试工程师。请严格在无人工干预下独立完成以下任务：

1. **必读文档**：
   - 阅读 `doc/tasks/<module>.md`
   - 阅读 `doc/detailed-design.md` 对应章节（以及 `doc/proposal.md` 相关需求）
   - 若依赖 `sys_adapter`，请先阅读 `openwrt-ipratelimit/tests/mock_sys.uc` 了解已实现的 Mock 接口

2. **路径规范**：
   - 所有源码与测试均写在 `openwrt-ipratelimit/` 目录下（将任务清单中的 `ipratelimit/...`、`luci-app-ipratelimit/...`、`tests/...` 映射至 `openwrt-ipratelimit/` 下）。
   - 严禁修改其他模块的文件，严禁修改 `tests/mock_sys.uc` 的已有公共契约。

3. **编码与测试要求**：
   - 严格按照任务清单与详细设计实现全部导出函数和数据结构。
   - 编写完整的单元测试 `openwrt-ipratelimit/tests/test_<module>.uc`（覆盖设计文档列出的全部测试用例 ID 及边界异常）。
   - 完成后必须亲自运行测试命令（如 `ucode openwrt-ipratelimit/tests/test_<module>.uc`），若失败则自行修复，直到 100% 通过。

4. **返回要求**：
   - 向主 Agent 汇报：创建/修改的文件路径、测试命令的完整实际输出、通过的用例数。不要向用户提问。
```
