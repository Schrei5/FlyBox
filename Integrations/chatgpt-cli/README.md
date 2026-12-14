# ChatGPT for FlyBox

这个连接端用 ChatGPT 桌面版自带的 Codex CLI（`codex app-server`）接单。它不是网页版，
也不是另外一套账号：会话就是 ChatGPT 已保存的原生线程（`~/.codex/sessions`），在 ChatGPT 里
能看到的同一份历史。

1. 确认 `/Applications/ChatGPT.app` 已安装并已登录。连接端用你自己的登录态，飞盒不读取、
   不转发任何令牌。
2. 在 macOS Terminal 运行 `/usr/bin/python3 -B worker.py serve`。终端会打印
   `飞盒设置 → 平台接入 → ChatGPT · 短码`。
3. 在飞盒「设置 → 平台接入」核对名称和短码，确认后以独立 Codex（ChatGPT Work）平台加入小组，不改变桌面切换入口。
4. 保持这个终端窗口开着。Control-C 断开；也可以在飞盒撤销授权。没有开机自启，也不改系统权限。

边界：

- 只接收**不绑定项目**的群任务（`supportsProjects: false`）。Codex 线程有工作目录，但飞盒要求
  可核验的原生项目 ID，这里不做冒充。
- 会话工作目录是连接端自己的隔离目录；任务正文只在该目录的本地桥文件里短暂存在，
  不写日志、不回放。
- 原生审批（命令执行、文件修改）一律拒绝并回报 `needs_user`；需要审批的动作请自己在
  ChatGPT 里处理。连接端不代替用户放权。
- 同一个 `key` 的原生副作用只执行一次；中断后不自动重发。

自检（不调用模型、不碰真实飞盒目录）：

```bash
/usr/bin/python3 -B test_worker.py
```

## 模型选择

连接器从本机 Codex app-server 的 `model/list` 获取可见的模型。选定模型后，会话创建／恢复均须由原生回执确认同一型号，未验证不派单，不回落至默认模型。
