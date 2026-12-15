<p align="center"><img src="Assets/FlyBox.svg" width="88" alt="FlyBox logo"></p>

# FlyBox

轻量的 macOS AI Agent 切换台与协作入口。保留各 Agent 原生工作环境，用一个悬浮面板就能切换工具、发布小组任务、跟踪分工和验收。

[English overview](README.en.md) · [接入协议](Integrations/AGENT_CONNECT.md) · [MIT License](LICENSE)

> 当前是 0.x 本地开发预览版。尚未完成全部平台的真实多 Agent 联调与跨设备调度。不是任何第三方 Agent 的官方客户端，不包含其订阅、账号或可执行文件。

## 主要功能

- **原生桌面切换**：点击图标打开已安装的 Agent App，而非另开网页。支持长按拖动排序、每行 5 个快捷入口和折叠悬浮栏。
- **小组协作**：在同一面板建立成员、默认对接人和可选项目。普通消息由对接人协调；消息开头用 `@成员` 可单发。
- **小组任务列表**：三栏布局同时展示 Agent、小组对话及任务列表，按状态筛选、查看原文和时间线、安全续办或停止跟踪。
- **分工与交接**：支持成员职责和经核验的模型选择、任务依赖排序、前置成果相对路径和必要摘要、负责人验收。
- **安全续办**：保留未完成任务的本机检查点；只继续已确认未发送的下一节点。原生回执不明不自动重发。
- **独立授权**：桌面快捷入口不会自动获得接单权限。Agent 先申请，用户核对短码后允许；可撤销。
- **窗口管理**：可选 macOS 辅助功能权限，最小化其他已管理 Agent 的普通窗口并只恢复 FlyBox 最小化的窗口。失焦时 FlyBox 自身会收起。

## 开始使用

需要 macOS、近期 Xcode/Command Line Tools 和 Swift。此版本在开发者本机 macOS 上验证；其他系统版本尚未系统验证。

```sh
git clone https://github.com/Schrei5/FlyBox.git
cd FlyBox
./build.sh
open FlyBox.app
```

构建脚本默认生成本地临时签名的 `FlyBox.app`（不含 Apple Developer ID / 公证）。首次运行由你决定是否授权「系统设置 → 隐私与安全性 → 辅助功能」；更新临时签名后可能需要重新授权。没有权限仍可切换 App。

## 平台接入

点击「设置 → 平台接入」。先核对名称和申请短码，再批准。请保持连接端运行。不能核验的平台能力不会被冒充或自动降级。

| 平台 | 桌面切换 | 接单能力 |
| --- | --- | --- |
| DeepSeek Harness | 原生 App | 原生桌面连接器；支持经验证的项目绑定 |
| ChatGPT | 原生 App | Codex（ChatGPT Work）CLI；当前仅无项目小组，不是普通 ChatGPT 对话 |
| Gemini | 原生 App | Gemini CLI ACP 独立授权；当前仅无项目小组，会话不在 Gemini 桌面版 |
| 其他 Agent | 可自定义 App | 按统一协议实现受支持的原生会话操作 |

- [DeepSeek Harness 桌面连接器](Integrations/dsh-desktop/README.md)
- [Codex CLI](Integrations/chatgpt-cli/README.md)
- [Gemini CLI](Integrations/gemini-cli/README.md)
- [自定义连接端与 Python SDK](Integrations/AGENT_CONNECT.md)

## 工作流

创建小组，选择已授权的成员和默认对接人，根据需要绑定已有项目目录。为成员配置职责和模型。在小组输入任务即可。小组只展示用户原文、各节点的状态和进度、核验过的成果路径与原生会话定位。执行对话与交付仍留在 Agent 原生会话。

默认对接人为任务分工、汇报和最终验收；一个成员执行失败或等待审批时，依赖它的后续步骤不会启动。任务均有操作入口。继续任务复用已确认回执；已核验的历史 DSH 会话可在用户确认后发送续办指令（不重发原任务），无法核验时打开原生 Agent 核对。重新发起会在确认后新建任务。停止会结束 FlyBox 调度，并对支持停止指令的已升级连接端发送与当前 turn 精确匹配的原生停止请求；状态区分原生确认停止、已接收待确认、未确认。旧端需重启升级，不会误报原生已停止。

## 开发与测试

```sh
./build.sh
app=./FlyBox.app/Contents/MacOS/AgentSwitcher
for test in logic-smoke ui-smoke phase2-smoke phase2-ui-smoke bridge-smoke; do
  "$app" "--$test"
done
(cd Integrations/gemini-cli && python3 -B -m unittest -q test_worker.py)
(cd Integrations/chatgpt-cli && python3 -B -m unittest -q test_worker.py)
node --test Integrations/dsh-desktop/connector.test.mjs
```

上述自动化测试使用隔离设置或模拟连接端，不发真实模型任务。实际桌面连接和权限行为需要在相应 App 上单独验证。便携端测试需要 Node 和 Python 3。

## 隐私和安全

FlyBox 当前通过本机同一用户的私有文件目录通信，不在网络上开放端口。用户可选择授权的 Agent；项目绑定、模型及会话回执必须核验，执行审批仍由原生 Agent 处理。不要把配对机制当成同一账号内不可信进程间的安全隔离。详见 [SECURITY.md](SECURITY.md)。

## 路线图

- 完整验证多个真实平台的工作流与恢复行为
- 进一步丰富统一连接端能力和适配器
- 跨设备派单、进度同步和移动端；后续评估

欢迎贡献代码、测试和使用反馈。请勿上传私有会话、人员信息或真实凭据。见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 许可证

源代码采用 [MIT License](LICENSE)。第三方产品、商标及服务遵循其自身条款。
