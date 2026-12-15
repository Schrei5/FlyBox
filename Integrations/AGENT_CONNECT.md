# FlyBox 本机接入协议 v1.1（向后兼容 v1）

作用：让同一台 Mac、同一个 macOS 登录用户下的 Agent 主动向 FlyBox 发起配对。飞盒不从其他 App 读取登录状态，不要求在聊天里提供凭据，不开本机网络端口。仅适用于用户信任的本机进程，不能用于隔离同账号下的恶意程序。

## Agent 侧接入步骤

1. 先确定你是否能用公开、用户已授权的接口创建或恢复**该 Agent 的原生会话**、提交消息并取回本轮结果。如果有项目，能否按真实目录查询原生项目，不存在时新增，并在创建会话时绑定原生项目 ID。没有受支持的原生会话接口就告知用户，别把独立模型 API 或模拟响应冒充桌面会话，也不要读取私有 IPC、凭据库或浏览器 Cookie。
2. 在同目录找到 Python 标准库参考实现 flybox_bridge.py。用你已有的插件、扩展或本机服务实现两个回调：ensure_session(job) 和 turn(job)。沿用你原本的账号和审批边界。先用临时测试项目验证；不要自动安装开机自启，不修改系统权限，不转发用户的密钥。
3. 生成 UUID，并把它存在你自己的本机配置里。用参考实现发起授权申请。告诉用户申请中的名称和 UUID 最后八位，让用户在「飞盒 → 设置 → 平台接入」核对并点允许。映射到现有入口会保留旧群的角色选择；否则新建独立成员。确认后才开始处理请求。重启连接端时使用同一 UUID；撤销后停止，重新配对需新 UUID。

## 本机协议

根目录：~/Library/Application Support/FlyBox/Bridge/v1。子目录属于该用户，权限 0700。JSON 以原子替换方式写入，文件权限 0600。文件名使用小写 UUID。飞盒只以授权文件为准。

- requests/<uuid>.json：{"id":"UUID","version":1,"name":"Agent 名称","adapter":"官方接口/插件名称","supportsProjects":true}。可选 runtime: desktop、cli 或 service（连接端实际运行方式，不扩大权限）。请求 15 分钟有效。
- grants/<uuid>.json：飞盒确认时写入，含 id、agentId、name、supportsProjects、version，可含 runtime、adapter。完全以其中实际授予的能力为准。
- agents/<uuid>/heartbeat.json：Agent 每 3 秒写 {"id":"UUID","version":1}。可携带实际 runtime 与 modelChoices。停止服务时删除；晚于 20 秒的连接视为离线。
- agents/<uuid>/in/<job>.json：飞盒写。字段 id、version、operation、key、expiresAt（Unix 秒）；可选 projectPath、preset、sessionId、text。处理前确认授权存在、文件尚未过期；过期请求不能再执行。仅处理下列操作。相同 key 的原生副作用必须只执行一次；恢复时使用原生可验证的会话及投递回执，不能盲发。
- agents/<uuid>/out/<job>.json：Agent 写，包含相同的 id、version、status；新版请回显原 key，turn 可回显 sessionId。status 为 ok、needs_user、unsupported、failed；声明原生停止能力的连接端还可返回 stopped（见下方）。断开、撤销、超时不等于原生取消；不要自行关闭 Agent。

### ensure_session

如果 projectPath 存在，使用这个规范目录匹配原生项目，缺少就注册该目录，不新建或重命名文件夹。原生新会话必须绑定到该项目，复核会话所属项目后才回 ok；响应带 sessionId、projectId、projectPath。缺少原生项目能力就回 unsupported，不降级成不绑定项目。未给项目则照原生无项目模式创建，仅回 sessionId。preset 如果有，按该 Agent 的原生预设解释。

### turn

只向这个 Agent 已知、由飞盒创建或明确关联的 sessionId 发消息。遵循 Agent 的审批策略。待人工审批就返回 needs_user，未执行完不报 ok。响应 output 仅含本轮最终可用文本，不附聊天历史、凭据或配置。FlyBox 用任务负责人输出计算小组任务进度，并将成员结果回传给任务负责人的原生会话。

传输中的任务正文只在本机目录短暂存在；Agent 领取并校验后、飞盒收到响应或到期时会清理。FlyBox 小组历史只保存用户原文、状态、进度、成果相对路径及会话定位。未完成工作在本机私有 workflows 目录短暂保存结构化计划和回执检查点；完成或放弃续办后清理，不复制完整对话。请不要记录原始请求或返回的对话、令牌和密码。

### 可选：逐成员模型
- 支持原生模型选择的连接端，可在 heartbeat.json 增加 `modelChoices`（ID 和显示名列表）。不支持或无法核验时留空，不猜测可用模型。
- ensure_session 请求可以携带 `model`。仅当本次原生会话已经设置并核验指定模型时，响应才带同一个 `model`；否则返回 unsupported 或 failed，不降级成默认模型。小组配置不得修改平台的全局默认或其他原生会话。

### v1.1 执行安全与任务交接（原配对仍有效）
- 自定义 SDK run(..., runtime="desktop" / "cli" / "service", model_choices=...)：仅声明实际能力。模型列表须由当前原生接口核验。项目仍以已批准 supportsProjects 为准，不扩大旧授权。
- SDK 在启动时对单个 worker UUID 加进程锁，并在回调前持久记录 key 哈希。重复或未确认的 key 返回 needs_user，不重复调用原生接口；旧版专用连接器继续使用其自身去重机制。
- turn 的传输 ok 只表示原生回复已返回，不代表业务任务已完成。按本轮提示返回结构化计划、完成/阻塞回执或验收结果。成员回执含 status、summary、handoff、artifacts；仅给必要交接摘要，不含凭据、聊天历史、无关数据。artifacts 只能是已绑定项目中实际存在的相对路径，不附文件内容。未有项目时必须为空。
- 依赖按拓扑顺序执行；上游阻塞或验收不通过时停止。FlyBox 可重放已确认的本机结构化回执，但只能对确认未发送的下一节点继续，不能重发回执不明的原生操作。遇审批或不确定状态，请用户在原生会话检查，而不是绕过确认。

### 可选：原生停止指令（兼容 v1 旧连接）
- 仅支持原生停止且能核验回执的连接端在心跳声明 stopCommands: true。
- FlyBox 停止当前任务时，停止后续派单，并在同一授权 lane 的 cancel/<job UUID>.json 写短期控制请求，包含 id、version、key、sessionId、expiresAt。只匹配正在处理的 turn；不可用于任意历史会话，不允许过期或重放。
- 如果未提交原生 turn，返回 status: stopped、stopState: not_sent；如果原生确认已停止，返回 confirmed；已经结束返回 already_finished；原生受理但未确认执行结束返回 requested；拒绝或不确定返回 unconfirmed。仍在同一 out/<job UUID>.json 回显 id、key 和 sessionId。不要把普通聊天消息排队当作停止指令，不要关闭整个 Agent 或取消无关会话。
- 参考 SDK 可使用 turn_with_stop(job, stop_requested) 回调，检查 stop_requested()，只有真实原生停止回执才能返回 confirmed。旧连接器不声明能力时，FlyBox 只停止调度并提示无法确认原生停止。
