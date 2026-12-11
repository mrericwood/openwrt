# 模块任务清单：luci_ui（LuCI Web 前端界面与权限配置）

**对应源码**：
- `luci-app-ipratelimit/files/usr/share/luci/menu.d/luci-app-ipratelimit.json`
- `luci-app-ipratelimit/files/usr/share/rpcd/acl.d/luci-app-ipratelimit.json`
- `luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit/monitor.js`
- `luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit/settings.js`
- `luci-app-ipratelimit/files/www/luci-static/resources/view/ipratelimit/logs.js`
- `luci-app-ipratelimit/Makefile`

**前置依赖**：`daemon`（`ubus` 接口就绪）  
**设计参考**：[proposal.md § 3](file:///home/ubuntu/openwrt/doc/proposal.md#L114-L148)

---

## 子任务清单

- [x] **1. 配置 LuCI 菜单与 `rpcd` ACL 权限**
  - 编写 `menu.d/luci-app-ipratelimit.json`，在 `network`（或 `services`）下注册 `monitor`、`settings`、`logs` 三个子标签页。
  - 编写 `rpcd/acl.d/luci-app-ipratelimit.json`，授予 `ubus` 对象 `ipratelimit`（`status`、`get_logs` 读权限；`set_manual`、`release`、`clear_logs`、`reload` 写权限）及 UCI `ipratelimit` 读写权限。
- [x] **2. 实现 `monitor.js`（实时监控与限速管理页）**
  - 使用 `L.poll` 每 2 秒调用 `ubus ipratelimit status` 刷新表格，无需刷新整个页面。
  - 顶部渲染状态概览卡片，并在 `sw_offload || hw_offload` 为真时显示 Flow Offloading 兼容性警告横幅。
  - 渲染终端表格（IP、主机名/MAC、实时上传/下载速率、状态徽章、限速规则、剩余倒计时/永久、操作按钮）。
  - 实现“手动限速 / 修改”模态框（自定义上/下行速率、时长或永久、备注）与“解除限速”按钮，以及“新增指定 IP 手动限速”入口。
- [x] **3. 实现 `settings.js`（全局策略与白名单配置页）**
  - 基于 OpenWrt 25.12 `L.form.Map` 绑定 `/etc/config/ipratelimit`。
  - 实现基础开关、自动触发策略（上/下行上限、连续超限时长、容错时长）、惩罚策略（目标上/下行速率、惩罚时长、单向触发联动开关、清理 conntrack 开关）。
  - 实现白名单 `TableSection`（目标 IP/CIDR/MAC + 备注），保存应用时自动触发 `ipratelimit reload`。
- [x] **4. 实现 `logs.js`（限速历史日志页）**
  - 调用 `ubus ipratelimit get_logs`，支持按事件类型下拉筛选与 IP 关键字过滤、分页浏览。
  - 实现“清空日志”按钮（带二次确认弹窗）调用 `clear_logs`。
- [x] **5. 编写 `luci-app-ipratelimit/Makefile`**
  - 声明依赖 `luci-base` 与 `ipratelimit`，符合 OpenWrt 25.12 `luci.mk` 规范。

## 验收标准
- OpenWrt 25.12 Web 后台可正常打开三个标签页，无 JS 控制台报错，实时速率刷新、手动限速弹窗、配置保存与日志筛选均工作正常。
