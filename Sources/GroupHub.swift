import AppKit
import SwiftUI

@MainActor final class GroupHubStore: ObservableObject {
    @Published private(set) var groups:[FlyGroup] = []
    @Published private(set) var roster:[GroupAgent] = []
    @Published private(set) var ready:Set<String> = []
    @Published private(set) var stopReady:Set<String> = []
    @Published private(set) var availableModels: [String:[PlatformModelChoice]] = [:]
    @Published var selected: UUID?
    @Published var error: String?
    @Published private(set) var pending:[BridgeRequest] = []
    @Published private(set) var grants:[BridgeGrant] = []
    @Published private(set) var stopping:Set<UUID> = []
    private let bridge:FlyBoxBridge
    private var nativeApps:[GroupAgent] = []
    private var transports:[String:any GroupTransport] = [:]
    private var jobs:[UUID:Task<Void,Never>] = [:]
    private let settings:UserDefaults

    init(settings:UserDefaults = .standard, bridge:FlyBoxBridge? = nil) {
        self.settings=settings
        self.bridge=bridge ?? FlyBoxBridge()
        try? self.bridge.prepare()
        if let data=settings.data(forKey:"flybox-group-meta-v1"),let disk=try? JSONDecoder().decode([FlyGroup].self,from:data) {
            groups=disk
            for i in groups.indices {for j in groups[i].tasks.indices where groups[i].tasks[j].state.active {
                var task = groups[i].tasks[j]
                if task.timeline == nil { task.timeline = task.visibleTimeline }
                task.state = .interrupted
                task.note = "FlyBox 未确认本轮结果，请核对原生会话；没有自动重发。"
                task.record(.interrupted, task.note)
                groups[i].tasks[j] = task
            }}
            for group in groups { for task in group.tasks where task.state == .done {
                WorkflowJournal(self.bridge,taskID:task.id).discard()
            }}
            save()
        }
        selected=groups.first?.id
    }
    func updateRoster(_ apps:[Agent]) {
        nativeApps=apps.map { GroupAgent(id:$0.id,name:$0.name,connector:.launcherOnly) }
        refreshConnections()
    }
    var installed:[GroupAgent] { nativeApps }
    func refreshConnections() {
        let requests=bridge.pending()
        let approved=bridge.grants()
        let online=Set(approved.filter(bridge.connected).map(\.agentId))
        if pending != requests {pending=requests}
        if grants != approved {grants=approved}
        if ready != online {ready=online}
        let stoppable=Set(approved.filter(bridge.supportsStop).map(\.agentId))
        if stopReady != stoppable {stopReady=stoppable}
        let modelLists = Dictionary(approved.map { ($0.agentId, bridge.modelChoices(for:$0)) }, uniquingKeysWith:{ a,_ in a })
        if availableModels != modelLists { availableModels = modelLists }
        transports=Dictionary(approved.map{ ($0.agentId,LocalGroupTransport(bridge,$0) as any GroupTransport) },uniquingKeysWith:{a,_ in a})
        // A launcher icon is not a dispatchable identity. Only grants populate the roster.
        let available = approved.map { grant in
            GroupAgent(id: grant.agentId, name: platformLabel(grant), connector: .bridge)
        }
        if roster != available { roster = available }
    }
    func platformLabel(_ grant: BridgeGrant) -> String {
        switch grant.agentId {
        case Agent.dshID: return Agent.dshName
        case CodexPlatform.id: return "Codex（ChatGPT Work）"
        default: return grant.name
        }
    }
    static func displayAgent(_ name: String, id: String) -> String {
        id == Agent.dshID ? Agent.dshName : name
    }
    func requestLabel(_ request: BridgeRequest) -> String {
        let mode = request.adapter.lowercased()
        return mode.contains("deepseek harness") || mode.hasPrefix("dsh") ? Agent.dshName : request.name
    }

    func acceptsBoundProject(_ id: String) -> Bool {
        if id == GeminiConnections.cliID || id == CodexPlatform.id { return false }
        return grants.first { $0.agentId == id }?.supportsProjects == true
    }
    func approve(_ request:BridgeRequest, target:String) throws {
        guard target.isEmpty || nativeApps.contains(where:{$0.id==target}) else {throw GroupFailure.invalid("请选择 FlyBox 现有入口或新增独立成员。")}
        let mapped: String?
        if GeminiConnections.isCLI(request) { mapped = GeminiConnections.cliID }
        else if CodexPlatform.matches(request) { mapped = CodexPlatform.id }
        else { mapped = target.isEmpty ? nil : target }
        _ = try bridge.approve(request,existing:mapped)
        refreshConnections()
    }
    func reject(_ request:BridgeRequest) {
        bridge.remove(bridge.path("requests",request.id))
        refreshConnections()
    }
    func revoke(_ grant:BridgeGrant) {bridge.revoke(grant.id);refreshConnections()}
    func runtimeLabel(_ grant:BridgeGrant)->String {bridge.runtimeLabel(for:grant)}
    static var setupPrompt: String {
        let documentation = Bundle.main.resourceURL?.appendingPathComponent("Integrations/AGENT_CONNECT.md").path
            ?? "FlyBox 源码目录中的 Integrations/AGENT_CONNECT.md"
        return """
    请接入本机 FlyBox。阅读 \(documentation)，并用同目录的 flybox_bridge.py 实现你自己的本机连接端。只使用你公开、已授权的接口创建原生会话、关联真实项目和发送消息；不要读取或索要 Cookie、登录令牌或 API Key，不要改系统权限。声明实际连接运行环境（desktop/cli/service）、是否支持项目与可核验模型。用 SDK 的持久任务 key 防止重复执行；验证能力后用你的名字发起配对，告诉我请求短码；我会在 FlyBox「设置 → 平台接入」确认。确认前不要接单。支持不了原生会话或项目绑定，就说明原因，不要伪造结果。
    """
    }
    func installPreviewGroups(_ groups: [FlyGroup]) {
        precondition(CommandLine.arguments.contains("--ui-smoke"))
        self.groups = groups
    }
    var current:FlyGroup? { groups.first(where:{$0.id==selected}) }
    func authorizedMembers(of group: FlyGroup) -> [GroupAgent] {
        let platforms = Dictionary(uniqueKeysWithValues: roster.map { ($0.id, $0) })
        return group.members.compactMap { member in
            // Legacy switch-only entries require a deliberate add after platform authorization.
            guard member.connector != .launcherOnly, var configured = platforms[member.id] else { return nil }
            configured.preset = member.preset
            configured.model = member.model
            configured.role = member.role
            return configured
        }
    }

    func eligibleToRun(_ agent: GroupAgent, in group: FlyGroup) -> Bool {
        ready.contains(agent.id) && (group.projectPath == nil || acceptsBoundProject(agent.id))
            && (agent.model.map { model in (availableModels[agent.id] ?? []).contains { $0.id == model } } ?? true)
    }
    func dispatchLabel(_ agent: GroupAgent, in group: FlyGroup) -> String {
        if !ready.contains(agent.id) { return connectionLabel(agent) }
        if group.projectPath != nil && !acceptsBoundProject(agent.id) { return "不支持项目绑定" }
        if !eligibleToRun(agent, in: group) { return "配置的模型暂不可用" }
        return connectionLabel(agent)
    }

    private func groupInfo(name: String, members: Set<String>, project: String?, defaultContactID: String? = nil, models: [String:String], roles:[String:String], existing: FlyGroup? = nil) throws -> (String, [GroupAgent], String?, String) {
        let clean = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 60 else { throw GroupFailure.invalid("请输入 1 至 60 字的小组名称。") }
        guard (1...9).contains(members.count), members.isSubset(of: Set(roster.map(\.id))) else {
            throw GroupFailure.invalid("请选择 1 至 9 位已授权成员。")
        }
        guard let contact = defaultContactID ?? (members.count == 1 ? members.first : nil), members.contains(contact) else {
            throw GroupFailure.invalid("请从小组成员中选择一位默认对接人。")
        }
        let path = (existing?.projectPath == project) ? project : try GroupRules.project(project)
        let previous = existing?.members ?? []
        if let path {
            let check = existing?.projectPath == path ? members.subtracting(previous.map(\.id)) : members
            if check.contains(where: { !acceptsBoundProject($0) }) {
                throw GroupFailure.invalid("所选成员中有平台不支持项目绑定。请移除该成员，或不绑定项目。")
            }
        }
        let agents = try roster.filter { members.contains($0.id) }.map { agent in
            let saved = previous.first { $0.id == agent.id }
            let selected = models[agent.id]
            if let selected, saved?.model != selected,
               !(availableModels[agent.id] ?? []).contains(where: { $0.id == selected }) {
                throw GroupFailure.invalid(agent.name + " 的所选模型暂不可用，请刷新连接或使用平台默认。")
            }
            var configured = agent
            configured.preset = saved?.preset
            configured.model = selected
            let role = (roles[agent.id] ?? saved?.role ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            guard role.count <= 60 else {throw GroupFailure.invalid("成员职责最多 60 字。")}
            configured.role = role.isEmpty ? nil : role
            return configured
        }
        return (clean, agents, path, contact)
    }
    func create(name: String, members: Set<String>, project: String?, defaultContactID: String? = nil, models: [String:String] = [:], roles:[String:String] = [:]) throws {
        refreshConnections()
        let (clean, agents, path, contact) = try groupInfo(name: name, members: members, project: project, defaultContactID: defaultContactID, models: models, roles:roles)
        let group = FlyGroup(id: UUID(), name: clean, members: agents, projectPath: path, defaultContactID: contact)
        groups.insert(group,at:0);selected=group.id;save()
    }
    func isGroupActive(_ group: FlyGroup) -> Bool {
        jobs[group.id] != nil || group.tasks.contains { $0.state.active }
    }
    func update(id: UUID, name: String, members: Set<String>, project: String?, defaultContactID: String? = nil, models: [String:String] = [:], roles:[String:String] = [:]) throws {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { throw GroupFailure.invalid("找不到这个小组。") }
        let old = groups[index]
        guard !isGroupActive(old) else { throw GroupFailure.blocked("小组还有任务正在跟进，结束后再编辑。") }
        refreshConnections()
        let (clean, agents, path, contact) = try groupInfo(name: name, members: members, project: project, defaultContactID: defaultContactID, models: models, roles:roles, existing: old)
        groups[index] = FlyGroup(id: id, name: clean, members: agents, projectPath: path, defaultContactID: contact, tasks: old.tasks)
        save()
    }
    func submit(group snapshot: FlyGroup, input:String) throws {
        guard let group = groups.first(where:{ $0.id == snapshot.id }) else {
            throw GroupFailure.invalid("找不到这个小组。")
        }
        refreshConnections()
        guard input.utf8.count <= 24_000 else { throw GroupFailure.invalid("任务内容过长，请分段发送。") }
        let members = authorizedMembers(of: group)
        let route = try GroupAddress.resolve(input,members:members,defaultID:group.defaultContactID)
        let owner = route.owner
        guard eligibleToRun(owner, in: group) else {
            throw GroupFailure.blocked(owner.name + " · " + dispatchLabel(owner, in: group) + "，任务未发送。")
        }
        let available = route.direct ? [owner] : members.filter { eligibleToRun($0, in:group) }
        guard jobs[group.id]==nil,!groups.contains(where:{$0.projectPath != nil && $0.projectPath==group.projectPath && jobs[$0.id] != nil}) else {
            throw GroupFailure.blocked("本小组或同项目已有任务在跟进；先等该轮结束。")
        }
        let runGroup = FlyGroup(id:group.id,name:group.name,members:available,projectPath:group.projectPath,defaultContactID:owner.id)
        var seed=FlyTask(id:UUID(),title:"任务 \(group.tasks.count+1)",requested:[],leadName:owner.name,ownerID:owner.id,direct:route.direct)
        seed.userMessage = input
        if route.direct { seed.note = "等待 \(owner.name) 执行" }
        seed.record(.planning, seed.note)
        let journal=WorkflowJournal(bridge,taskID:seed.id)
        let ids=Set(available.map(\.id))
        let snapshot=WorkflowSnapshot(group:runGroup,seed:seed,prompt:route.body,
            grants:Dictionary(uniqueKeysWithValues:grants.filter{ids.contains($0.agentId)}.map{($0.agentId,$0.id)}),
            unavailable:route.direct ? [] : members.filter{!ids.contains($0.id)}.map{$0.name+"（"+dispatchLabel($0,in:group)+"）"})
        try journal.create(snapshot)
        put(seed,group:group.id)
        launch(snapshot,journal:journal,prior:nil)
    }
    func recoveryLabel(_ task:FlyTask) -> String? {
        guard !task.state.active && task.state != .done else {return nil}
        let journal=WorkflowJournal(bridge,taskID:task.id)
        guard journal.hasCheckpoint else {return nil}
        return journal.safeToResume ? "从已确认节点续办" : "原生回执未确认；不可自动续办"
    }
    func canResume(_ task:FlyTask) -> Bool {
        recoveryLabel(task) == "从已确认节点续办"
    }
    func resume(_ task:FlyTask, in group:FlyGroup) throws {
        guard let current=groups.first(where:{$0.id==group.id}),
              let stored=current.tasks.first(where:{$0.id==task.id}),!stored.state.active,stored.state != .done,
              !isGroupActive(current),
              !groups.contains(where:{$0.projectPath != nil && $0.projectPath==current.projectPath && jobs[$0.id] != nil}) else {throw GroupFailure.blocked("当前小组或同项目仍有运行中的任务。")}
        refreshConnections()
        let journal=WorkflowJournal(bridge,taskID:stored.id)
        guard journal.safeToResume,let snapshot=journal.snapshot, snapshot.group.id==current.id,
              snapshot.group.projectPath==current.projectPath else {
            throw GroupFailure.uncertain("缺少已确认检查点或项目已变更；未重发。")
        }
        let members=authorizedMembers(of:current)
        guard snapshot.group.members.allSatisfy({m in members.contains(m) && grants.first(where:{$0.agentId==m.id})?.id == snapshot.grants[m.id]}) else {
            throw GroupFailure.blocked("原成员、授权或模型职责配置已变更；未重发。")
        }
        // A disconnected member can have prior confirmed receipts. A new call still checks online status.
        var resumed=stored;resumed.state = .planning;resumed.note="读取已确认回执，不会重发已执行步骤"
        resumed.record(.planning,resumed.note)
        put(resumed,group:current.id)
        launch(snapshot,journal:journal,prior:resumed)
    }
    func abandonRecovery(_ task:FlyTask,in group:FlyGroup) {
        guard let current=groups.first(where:{$0.id==group.id}),!isGroupActive(current),
              var existing=current.tasks.first(where:{$0.id==task.id}), !existing.state.active,existing.state != .done else {return}
        let journal=WorkflowJournal(bridge,taskID:task.id)
        guard journal.hasCheckpoint else {return}
        journal.discard()
        existing.state = .interrupted
        existing.note="已放弃续办；原生任务及历史不受影响。"
        existing.record(.interrupted,existing.note)
        put(existing,group:group.id)
    }
    private struct DesktopReceipt: Decodable {
        let status:String
        let sessionId:String
        let projectId:String?
        let projectPath:String?
        let model:String?
    }
    // Legacy DSH sessions are eligible only if the existing authorized connector
    // has an exact receipt for the original native session. No arbitrary session adoption.
    func canContinueNative(_ task:FlyTask,in group:FlyGroup) -> Bool {
        guard !task.state.active,task.state != .done,task.members.isEmpty,
              !WorkflowJournal(bridge,taskID:task.id).hasCheckpoint,
              task.historicalOwnerID==Agent.dshID,
              let id=task.leadSession,id.range(of:"^[A-Za-z0-9_.-]{1,160}$",options:.regularExpression) != nil,
              id != ".",id != "..",
              let owner=authorizedMembers(of:group).first(where:{$0.id==Agent.dshID}),
              ready.contains(owner.id),
              (group.projectPath==nil || acceptsBoundProject(owner.id)),
              bridge.root==FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(FlyBoxBridge.directoryPath).standardizedFileURL
        else {return false}
        let receiptURL=FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".flybox-bridge/desktop/receipts",isDirectory:true).appendingPathComponent(id+".json")
        guard let receipt=bridge.read(DesktopReceipt.self,receiptURL,max:4000),
              receipt.status=="ok",receipt.sessionId==id,
              receipt.projectPath==group.projectPath else {return false}
        // Group model settings affect new sessions. This explicitly authorized
        // follow-up uses the original session's model; never change it implicitly.
        return true
    }
    static let continuationPrompt = """
    [FlyBox 继续原生任务] 用户明确要求继续这个原生会话中的原任务。先检查已有进度和成果，仅处理仍未完成的事项；不要重复已完成、已发送或结果未确认的外部操作，不要创建新会话或转派。不确定是否已执行、存在待批准事项、无法验证原任务上下文时，停下等待用户。只回 JSON {"progress":0,"status":"done 或 blocked","note":"80字以内的验收结果或待处理原因"}。只有已核对原任务全部完成才返回 done。
    """
    func continueNative(_ task:FlyTask,in group:FlyGroup) throws {
        guard let current=groups.first(where:{$0.id==group.id}),
              let stored=current.tasks.first(where:{$0.id==task.id}),
              !isGroupActive(current),
              !groups.contains(where:{$0.projectPath != nil && $0.projectPath==current.projectPath && jobs[$0.id] != nil})
        else {throw GroupFailure.blocked("当前小组或同项目仍有任务正在运行。")}
        refreshConnections()
        guard canContinueNative(stored,in:current),let session=stored.leadSession,
              let owner=authorizedMembers(of:current).first(where:{$0.id==Agent.dshID}),
              let grant=grants.first(where:{$0.agentId==owner.id}) else {
            throw GroupFailure.blocked("无法核验原生会话或平台未在线；请先打开原生会话处理，不会重复发送原任务。")
        }
        var resumed=stored;resumed.ownerID=owner.id;resumed.leadName=owner.name
        resumed.state = .working;resumed.note="请求原生会话继续未完成事项，不重发原任务。"
        resumed.record(.executing,resumed.note)
        let scope=FlyGroup(id:current.id,name:current.name,members:[owner],projectPath:current.projectPath,defaultContactID:owner.id)
        let snapshot=WorkflowSnapshot(group:scope,seed:resumed,prompt:Self.continuationPrompt,
            grants:[owner.id:grant.id],continuationKey:"flybox-"+UUID().uuidString.lowercased()+"-continue")
        // Snapshot must be durable before any operation on the existing session.
        precondition(resumed.leadSession==session)
        let journal=WorkflowJournal(bridge,taskID:stored.id)
        try journal.create(snapshot)
        put(resumed,group:current.id)
        launch(snapshot,journal:journal,prior:resumed)
    }
    static func continueExisting(_ snapshot:WorkflowSnapshot,provider:any GroupTransport) async throws -> LeadReport {
        guard let session=snapshot.seed.leadSession,let key=snapshot.continuationKey else {
            throw GroupFailure.invalid("未找到继续任务的原生会话。")
        }
        let report=try GroupRules.parse(LeadReport.self,try await provider.turn(session,snapshot.prompt,key:key))
        guard ["done","blocked"].contains(report.status),(0...100).contains(report.progress) else {
            throw GroupFailure.blocked("原生会话未确认续办结果。")
        }
        return report
    }
    // An explicit new attempt is never silently treated as a continuation.
    @discardableResult func retry(_ task:FlyTask,in group:FlyGroup) throws -> UUID {
        guard let stored=groups.first(where:{$0.id==group.id})?.tasks.first(where:{$0.id==task.id}),
              !stored.state.active,let text=stored.userMessage,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw GroupFailure.invalid("该任务无法重新发起。")
        }
        try submit(group:group,input:text)
        guard let id=groups.first(where:{$0.id==group.id})?.tasks.first?.id,id != stored.id else {
            throw GroupFailure.uncertain("新任务未确认创建。")
        }
        return id
    }
    private func launch(_ snapshot:WorkflowSnapshot,journal:WorkflowJournal,prior:FlyTask?) {
        let seed=snapshot.seed,group=snapshot.group
        let active = transports.filter { id,_ in group.members.contains { $0.id == id } }

        let wrapped:[String:any GroupTransport] = Dictionary(uniqueKeysWithValues:active.map { ($0.key,CheckpointTransport(journal,$0.key,$0.value) as any GroupTransport) })
        jobs[group.id]=Task { @MainActor [weak self] in
            guard let self else {return}
            defer {self.jobs[group.id]=nil;self.stopping.remove(seed.id)}
            do {
                try Task.checkCancellation()
                if snapshot.continuationKey != nil {
                    guard let id=group.defaultContactID,let provider=wrapped[id] else {throw GroupFailure.notSent("原生负责人未在线。")}
                    let report=try await Self.continueExisting(snapshot,provider:provider)
                    try Task.checkCancellation()
                    var task=prior ?? seed
                    task.state=report.status=="done" ? .done : .blocked
                    task.progress=task.state == .done ? 100:min(99,max(task.progress,report.progress))
                    task.note=String(report.note.prefix(100))
                    task.record(task.state == .done ? .completed : .blocked,task.note,progress:task.progress)
                    self.put(task,group:group.id)
                    journal.discard()
                    return
                }
                try await GroupEngine().run(group:group,task:seed,prompt:snapshot.prompt,transports:wrapped,unavailable:snapshot.unavailable ?? []) { item in
                    try Task.checkCancellation()
                    var item=item
                    if let prior {
                        // Preserve original timestamps and interruption events; replay only confirmed metadata.
                        var history=prior.visibleTimeline
                        for event in item.visibleTimeline where !history.contains(where:{
                            $0.kind==event.kind && $0.member==event.member && $0.text==event.text && $0.progress==event.progress
                        }) {history.append(event)}
                        item.timeline=history
                    }
                    self.put(item,group:group.id)
                }
                // A terminal coordinator/worker result is not a replayable transport failure.
                journal.discard()
            } catch {
                var task=self.groups.first(where:{$0.id==group.id})?.tasks.first(where:{$0.id==seed.id}) ?? seed
                if Task.isCancelled {
                    task.state = .stopped
                    if let failure=error as? GroupFailure,case .nativeStop(let note)=failure {task.note=note}
                    else {task.note="已停止 FlyBox 后续调度；当前无已确认的原生停止回执。"}
                }
                else if let failure=error as? GroupFailure, case .uncertain = failure {task.state = .interrupted;task.note=error.localizedDescription}
                else if let safe=error as? GroupFailure {task.state = .blocked;task.note=safe.localizedDescription}
                else {task.state = .failed;task.note="该轮未完成；请检查已保留的原生会话。"}
                task.record(task.state == .interrupted || task.state == .stopped ? .interrupted : task.state == .blocked ? .systemBlocked : .failed,
                            task.note, progress: task.progress)
                if let failure=error as? GroupFailure, case .blocked = failure, journal.safeToResume {
                    journal.discard() // A verified-but-invalid plan/receipt cannot be repaired by replay.
                }
                self.put(task,group:group.id)
            }
        }
    }
    struct BodyRecovery: Codable {
        let taskID: UUID
        let sessionID: String
        let message: String
    }

    @discardableResult func restoreTaskBodies(_ items: [BodyRecovery]) -> Int {
        var restored = 0
        for item in items {
            let text = item.message
            guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 24_000 else { continue }
            guard let i = groups.firstIndex(where: { group in group.tasks.contains { $0.id == item.taskID } }),
                  let j = groups[i].tasks.firstIndex(where: { $0.id == item.taskID }),
                  groups[i].tasks[j].userMessage == nil,
                  groups[i].tasks[j].leadSession == item.sessionID else { continue }
            groups[i].tasks[j].userMessage = text
            restored += 1
        }
        if restored > 0 { save() }
        return restored
    }

    func canStop(_ task:FlyTask,in group:FlyGroup) -> Bool {
        !stopping.contains(task.id) && jobs[group.id] != nil && groups.first(where:{$0.id==group.id})?.tasks.contains(where:{$0.id==task.id && $0.state.active}) == true
    }
    func canEnd(_ task:FlyTask,in group:FlyGroup) -> Bool {
        guard let current=groups.first(where:{$0.id==group.id})?.tasks.first(where:{$0.id==task.id}),
              current.state != .done,current.state != .stopped else {return false}
        return !current.state.active || canStop(current,in:group)
    }
    func stop(_ task:FlyTask,in group:FlyGroup) {
        guard canEnd(task,in:group),
              var current=groups.first(where:{$0.id==group.id})?.tasks.first(where:{$0.id==task.id}) else {return}
        if current.state.active {
            stopping.insert(current.id)
            current.note="正在请求原生 Agent 停止，等待回执…"
            current.record(.progress,current.note,progress:current.progress)
            put(current,group:group.id)
            jobs[group.id]?.cancel()
            return
        }
        current.state = .stopped
        current.note="已停止 FlyBox 任务；原生会话与历史保留，未确认原生任务取消。"
        current.record(.interrupted,current.note,progress:current.progress)
        put(current,group:group.id)
    }
    func stop(_ id:UUID) {jobs[id]?.cancel()}
    private func put(_ task:FlyTask,group id:UUID) {
        guard let i=groups.firstIndex(where:{$0.id==id}) else {return}
        if let j=groups[i].tasks.firstIndex(where:{$0.id==task.id}) {groups[i].tasks[j]=task}
        else {groups[i].tasks.insert(task,at:0)}
        save()
    }
    private func save() {if let data=try? JSONEncoder().encode(groups) {settings.set(data,forKey:"flybox-group-meta-v1");settings.synchronize()}}
    func connectionLabel(_ agent:GroupAgent) -> String {
        if ready.contains(agent.id) {return "已连接"}
        if grants.contains(where:{$0.agentId==agent.id}) {return "已授权 · 离线"}
        return "未配对"
    }
}

enum GroupSheet: Identifiable {
    case newGroup, editGroup(UUID)
    var id: String {
        switch self {
        case .newGroup: return "newGroup"
        case .editGroup(let id): return id.uuidString
        }
    }
}

struct GroupSidebar: View {
    @ObservedObject var store: GroupHubStore
    let showingDetail: Bool
    var onSelect: (UUID) -> Void
    var onNew: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("小组").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button(action: onNew) { Image(systemName: "plus").frame(width: 23, height: 22) }
                    .help("新建小组").accessibilityLabel("新建小组")
            }.buttonStyle(.plain).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 3) {
                    if store.groups.isEmpty {
                        Text("还没有小组").font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    }
                    ForEach(store.groups) { group in
                        let selected = showingDetail && store.selected == group.id
                        Button { onSelect(group.id) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "bubble.left.and.bubble.right")
                                Text(group.name).lineLimit(1)
                                Spacer(minLength: 0)
                            }.font(.system(size: 12, weight: selected ? .semibold : .regular))
                                .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
                                .background(selected ? Color(nsColor: FlyBoxBrand.blue).opacity(0.24) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .help(group.name)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(.horizontal, 1)
    }
}

@MainActor final class GroupPresentation: ObservableObject {
    @Published var sheet: GroupSheet?
    // Keep unsent drafts across panel changes in memory only.
    var drafts: [UUID: GroupDraft] = [:]
    @Published var taskNavigation: [UUID: GroupTaskNavigation] = [:]
}

enum FlyBoxPanePalette {
    static let surface = Color(red:0.96,green:0.96,blue:0.97)
    static let chat = Color.white
    static let sidebar = Color(red:0.975,green:0.975,blue:0.978)
    static let border = Color(red:0.87,green:0.87,blue:0.89)
    static let incoming = Color(red:0.955,green:0.955,blue:0.96)
    static let outgoing = Color(red:0.90,green:0.94,blue:0.99)
    static let accent = Color(red:0.16,green:0.34,blue:0.66)
}

struct GroupDetailView: View {
    @ObservedObject var store: GroupHubStore
    @EnvironmentObject private var presentation: GroupPresentation
    private var sheet: GroupSheet? { get {presentation.sheet} nonmutating set {presentation.sheet = newValue} }
    var onClose: () -> Void
    var onConnect: () -> Void
    private func copy(_ id:String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id,forType:.string)
    }
    var body: some View {
        VStack(spacing:0) {
            if let g=store.current {
                let authorized=store.authorizedMembers(of:g)
                GroupTaskWorkspace(store:store,group:g,
                    connected:authorized.contains{store.eligibleToRun($0,in:g)},
                    connect:onConnect,copy:copy,onClose:onClose,onEdit:{sheet = .editGroup(g.id)})
                    .id(g.id)
            } else {
                HStack {
                    Text("小组").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button(action:onClose){Image(systemName:"sidebar.left").frame(width:24,height:22)}
                        .buttonStyle(.plain).help("收起小组").accessibilityLabel("收起右侧小组")
                }.padding(12)
                Divider()
                VStack(spacing:9) {
                    Image(systemName:"bubble.left.and.bubble.right").font(.title)
                    Text("从一个小组开始").font(.headline)
                    Text("选择成员、默认对接人和可选项目。").foregroundStyle(.secondary)
                    Button("新建小组"){sheet = .newGroup}.buttonStyle(.borderedProminent)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(FlyBoxPanePalette.chat)
        .environment(\.colorScheme,.light)
        .tint(FlyBoxPanePalette.accent)
        .onAppear{store.refreshConnections()}
        .onReceive(Timer.publish(every:2,on:.main,in:.common).autoconnect()){_ in store.refreshConnections()}
        .sheet(item:$presentation.sheet){kind in
            switch kind {
            case .newGroup: GroupInfoSheet(store:store)
            case .editGroup(let id):
                if let group=store.groups.first(where:{$0.id==id}) {GroupInfoSheet(store:store,existing:group)}
            }
        }
    }
}

struct GroupInfoSheet: View {
    @ObservedObject var store: GroupHubStore
    @Environment(\.dismiss) private var dismiss
    private let existing: FlyGroup?
    @State private var name: String
    @State private var members: Set<String>
    @State private var defaultContact: String
    @State private var project: String?
    @State private var models: [String:String]
    @State private var roles: [String:String]
    @State private var modelPanel = false
    @State private var failure = ""

    init(store: GroupHubStore, existing: FlyGroup? = nil) {
        self.store = store
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _members = State(initialValue: Set(existing.map { store.authorizedMembers(of:$0).map(\.id) } ?? []))
        _defaultContact = State(initialValue: existing?.defaultContactID ?? "")
        _project = State(initialValue: existing?.projectPath)
        let savedModels = (existing?.members ?? []).compactMap { agent in
            agent.model.map { (agent.id, $0) }
        }
        _models = State(initialValue: Dictionary(savedModels,uniquingKeysWith:{ first,_ in first }))
        _roles = State(initialValue: Dictionary((existing?.members ?? []).compactMap { a in a.role.map { (a.id,$0) } },uniquingKeysWith:{ first,_ in first }))
    }

    private var memberChoices: [GroupAgent] { store.roster }
    private var configuredAgents: [GroupAgent] {
        memberChoices.filter { members.contains($0.id) }.sorted { $0.name < $1.name }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing == nil ? "新建小组" : "编辑小组").font(.title2.bold())
            TextField("小组名称", text: $name)
            Text("成员").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(memberChoices) { a in
                        Toggle(GroupHubStore.displayAgent(a.name,id:a.id) + " · " + store.connectionLabel(a), isOn: Binding(
                            get: { members.contains(a.id) },
                            set: { selected in
                                if selected { members.insert(a.id) } else { members.remove(a.id) }
                            }
                        )).disabled(members.count >= 9 && !members.contains(a.id))
                    }
                    if memberChoices.isEmpty { Text("还没有已授权成员，请先在「平台接入」授权。").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 132)
            Picker("默认对接人", selection: $defaultContact) {
                Text("请选择小组成员").tag("")
                ForEach(configuredAgents) { agent in Text(agent.name).tag(agent.id) }
            }.disabled(configuredAgents.isEmpty)
            HStack {
                Text(project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "未绑定项目")
                    .foregroundStyle(.secondary).lineLimit(1).help(project ?? "")
                Spacer()
                Button("选择项目目录…", action: chooseProject)
                if project != nil { Button("清除") { project = nil } }
            }
            if !configuredAgents.isEmpty {
                DisclosureGroup("成员职责与模型（\(configuredAgents.count)）", isExpanded: $modelPanel) {
                    ScrollView {
                        VStack(alignment:.leading,spacing: 7) {
                            ForEach(configuredAgents) { agent in
                                TextField(agent.name + " 的职责（可选）",text:Binding(
                                    get:{roles[agent.id] ?? ""},set:{roles[agent.id]=$0}
                                )).textFieldStyle(.roundedBorder)
                                let choices = store.availableModels[agent.id] ?? []
                                Picker(agent.name, selection: Binding(
                                    get: { models[agent.id] ?? "" },
                                    set: { models[agent.id] = $0.isEmpty ? nil : $0 }
                                )) {
                                    Text("平台默认").tag("")
                                    if let saved = models[agent.id], !choices.contains(where: { $0.id == saved }) {
                                        Text(saved + "（暂不可用）").tag(saved)
                                    }
                                    ForEach(choices) { item in Text(item.label).tag(item.id) }
                                }
                                if choices.isEmpty {
                                    Text(agent.name + " 暂未提供可选模型列表").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(idealHeight: min(170, CGFloat(configuredAgents.count)*74), maxHeight: 170)
                    Text("设置只影响之后的新任务，不改平台默认。").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(existing == nil
                 ? "成员来自已授权的平台，不是左侧桌面图标。FlyBox 只绑定已有目录。"
                 : "成员和项目的修改只影响之后的任务。历史任务和会话不变。")
                .font(.caption).foregroundStyle(.secondary)
            if !failure.isEmpty { Text(failure).foregroundStyle(.red).font(.caption) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existing == nil ? "创建" : "保存", action: submit)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!members.contains(defaultContact) || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 500)
            .onChange(of: members, initial: true) { _, choices in
                if !choices.contains(defaultContact) { defaultContact = choices.count == 1 ? (choices.first ?? "") : "" }
            }
            .onChange(of: memberChoices.map(\.id)) { _, ids in members.formIntersection(Set(ids)) }
    }

    private func chooseProject() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = false
        picker.canCreateDirectories = false
        if let project, FileManager.default.fileExists(atPath: project) {
            picker.directoryURL = URL(fileURLWithPath: project, isDirectory: true)
        }
        picker.begin { response in
            if response == .OK { project = picker.url?.path }
        }
    }

    private func submit() {
        do {
            if let existing {
                try store.update(id: existing.id, name: name, members: members, project: project, defaultContactID: defaultContact, models: models, roles:roles)
            } else {
                try store.create(name: name, members: members, project: project, defaultContactID: defaultContact, models: models, roles:roles)
            }
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

struct AgentPairingView: View {
    @ObservedObject var store: GroupHubStore
    @State private var selectedTargets: [UUID:String] = [:]
    @State private var failure = ""
    @State private var copied = ""
    @State private var revokeTarget: BridgeGrant?

    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            HStack {
                Text("小组协作平台").font(.headline)
                Spacer()
                Button {
                    copy(GroupHubStore.setupPrompt, as: "custom")
                } label: {
                    Label(copied == "custom" ? "已复制授权提示词" : "自定义授权", systemImage: copied == "custom" ? "checkmark" : "doc.on.doc")
                }.buttonStyle(.bordered).help("复制接入提示词，发给要授权的 Agent")
            }
            Text("只有已授权的平台才能接单。桌面图标只负责切换。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if !failure.isEmpty { Text(failure).foregroundStyle(.red).font(.caption) }
            Divider()
            Text("已接入").font(.headline)
            if store.grants.isEmpty {
                Text("还没有已接入的平台").foregroundStyle(.secondary)
            }
            ForEach(store.grants) { grant in connectedRow(grant) }
            Divider()
            Text("待接入").font(.headline)
            if !store.pending.isEmpty {
                Text("有授权申请待确认。请核对 Agent 名称和短码。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(store.pending) { request in requestCard(request) }
            if !store.grants.contains(where:{ $0.agentId == Agent.dshID }) &&
                !store.pending.contains(where:{ store.requestLabel($0) == Agent.dshName }) { dshCard }
            if !store.grants.contains(where:{ $0.agentId == GeminiConnections.cliID }) &&
                !store.pending.contains(where:GeminiConnections.isCLI) {
                GeminiCLIConnectionCard(store:store)
            }
            if !store.grants.contains(where:{ $0.agentId == CodexPlatform.id }) &&
                !store.pending.contains(where:CodexPlatform.matches) {
                CodexPlatformCard(store:store)
            }
            if store.pending.isEmpty &&
                [Agent.dshID,GeminiConnections.cliID,CodexPlatform.id].allSatisfy({ id in store.grants.contains { $0.agentId == id } }) {
                Text("内置平台都已接入。可以用「自定义授权」添加其他 Agent。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("撤销小组接入？", isPresented: Binding(
            get: { revokeTarget != nil }, set: { if !$0 { revokeTarget = nil } }
        ), titleVisibility: .visible, presenting: revokeTarget) { grant in
            Button("撤销 " + store.platformLabel(grant), role: .destructive) { store.revoke(grant) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("撤销后 FlyBox 不会再给这个连接派单。已发送到原生会话的任务不会被撤回。") }
    }

    private func connectedRow(_ grant: BridgeGrant) -> some View {
        let online = store.ready.contains(grant.agentId)
        let supportsStop=store.stopReady.contains(grant.agentId)
        let builtIn=[Agent.dshID,CodexPlatform.id,GeminiConnections.cliID].contains(grant.agentId)
        return HStack(spacing:10) {
            VStack(alignment:.leading,spacing:3) {
                Text(store.platformLabel(grant)).font(.body.weight(.medium))
                Text(store.runtimeLabel(grant) + " · " + (grant.supportsProjects ? "支持项目绑定" : "仅接无项目小组") + ((store.availableModels[grant.agentId] ?? []).isEmpty ? "" : " · 支持模型选择"))
                    .font(.caption).foregroundStyle(.secondary)
                if online {
                    Label(supportsStop ? "支持原生停止" : builtIn ? "重启连接后启用停止" : "未声明原生停止能力",
                          systemImage:supportsStop ? "checkmark.circle" : "info.circle")
                        .font(.caption2).foregroundStyle(supportsStop ? Color.secondary : Color.orange)
                }
            }
            Spacer()
            Text(online ? "在线" : "离线").font(.caption).foregroundStyle(.secondary)
            if !online || (builtIn && !supportsStop) {
                if grant.agentId == GeminiConnections.cliID, let command = GeminiConnections.command("serve") {
                    Button(copied == grant.agentId ? "已复制" : "复制启动命令") { copy(command,as:grant.agentId) }
                } else if grant.agentId == CodexPlatform.id, let command = CodexPlatform.setup {
                    Button(copied == grant.agentId ? "已复制" : "复制启动命令") { copy(command,as:grant.agentId) }
                } else if grant.agentId == Agent.dshID && !online {
                    Button("打开应用") { openDSH() }
                }
            }
            Button("撤销…") { revokeTarget = grant }
        }.padding(9).frame(maxWidth:.infinity,alignment:.leading)
            .background(FlyBoxPanePalette.incoming,in:RoundedRectangle(cornerRadius:7))
    }

    private func requestCard(_ request: BridgeRequest) -> some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Text(store.requestLabel(request)).font(.headline)
                Text(String(request.id.uuidString.suffix(8))).font(.system(.caption,design:.monospaced))
                Spacer()
                Text("待确认").font(.caption).foregroundStyle(.secondary)
            }
            Text(request.adapter + (request.runtime.map{" · "+$0} ?? "") + (request.supportsProjects ? " · 支持项目绑定" : " · 仅接无项目群任务"))
                .font(.caption).foregroundStyle(.secondary)
            if GeminiConnections.isCLI(request) || CodexPlatform.matches(request) {
                Text("独立授权，不改变左侧桌面入口。").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("关联入口",selection:Binding(get:{selectedTargets[request.id] ?? ""},set:{selectedTargets[request.id]=$0})){
                    Text("新增独立成员").tag("")
                    ForEach(store.installed){ Text($0.name).tag($0.id) }
                }
            }
            HStack {
                Button("拒绝"){store.reject(request)}
                Button("确认授权"){
                    do { try store.approve(request,target:selectedTargets[request.id] ?? "");failure="" }
                    catch { failure=error.localizedDescription }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(10).frame(maxWidth:.infinity,alignment:.leading)
            .background(.white,in:RoundedRectangle(cornerRadius:8))
            .overlay { RoundedRectangle(cornerRadius:8).strokeBorder(FlyBoxPanePalette.border).allowsHitTesting(false) }
    }

    private var dshCard: some View {
        VStack(alignment:.leading,spacing:6) {
            Label(Agent.dshName, systemImage:"macwindow").font(.headline)
            Text("通过桌面连接器授权，支持原生项目会话。")
                .font(.caption).foregroundStyle(.secondary)
            Button(copied == Agent.dshID ? "已复制接入提示词" : "复制桌面接入提示词") {
                copy(GroupHubStore.setupPrompt + "\n\n这是 DeepSeek Harness 桌面版：请使用桌面宿主的原生项目和会话接口，不要把仅设置工作目录的 ACP 会话当成桌面绑定。",as:Agent.dshID)
            }
        }.padding(10).frame(maxWidth:.infinity,alignment:.leading)
            .background(.white,in:RoundedRectangle(cornerRadius:8))
            .overlay { RoundedRectangle(cornerRadius:8).strokeBorder(FlyBoxPanePalette.border).allowsHitTesting(false) }
    }

    private func copy(_ text: String, as action: String) {
        if GeminiConnections.copy(text) { copied = action; failure = "" }
        else { failure = "复制失败，请再试一次。" }
    }

    private func openDSH() {
        guard let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:Agent.dshID) else {
            failure="找不到 DeepSeek Harness 桌面版。";return
        }
        let config=NSWorkspace.OpenConfiguration()
        config.activates=true
        Task { @MainActor in
            do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration:config);failure="" }
            catch { failure="未能打开 DeepSeek Harness。" }
        }
    }
}

// Navigation is view-only: existing task IDs, native sessions and workflow state stay intact.
struct GroupTaskNavigation: Equatable {
    enum Page: Equatable { case conversation, list, detail(UUID) }
    enum Filter: String, CaseIterable {
        case all = "全部", active = "进行中", attention = "待处理", done = "已完成", stopped = "已停止"
        func includes(_ task: FlyTask) -> Bool {
            switch self {
            case .all: return true
            case .active: return task.state.active
            case .attention: return !task.state.active && task.state != .done && task.state != .stopped
            case .done: return task.state == .done
            case .stopped: return task.state == .stopped
            }
        }
    }
    var page: Page = .conversation
    var filter: Filter = .all

    var showingTasks: Bool { page != .conversation }
    func tasks(in group: FlyGroup) -> [FlyTask] {
        group.tasks.filter(filter.includes).sorted { $0.updated > $1.updated }
    }
    func selected(in group: FlyGroup) -> FlyTask? {
        if case .detail(let id) = page { return group.tasks.first { $0.id == id } }
        return nil
    }
}

struct GroupTaskWorkspace: View {
    @ObservedObject var store: GroupHubStore
    @EnvironmentObject private var presentation: GroupPresentation
    let group: FlyGroup
    let connected: Bool
    let connect: () -> Void
    let copy: (String) -> Void
    let onClose: () -> Void
    let onEdit: () -> Void

    private var nav: GroupTaskNavigation {
        get { presentation.taskNavigation[group.id] ?? GroupTaskNavigation() }
        nonmutating set { presentation.taskNavigation[group.id] = newValue }
    }
    private var selection: Binding<GroupTaskNavigation> {
        Binding(get:{nav},set:{nav=$0})
    }
    var body: some View {
        GeometryReader { geo in
            let taskWidth = min(320,max(216,geo.size.width * 0.36))
            HStack(spacing:0) {
                VStack(spacing:0) {
                    HStack(spacing:8) {
                        HStack(spacing:6) {
                            Image(systemName:"person.2.fill").font(.system(size:11,weight:.medium)).foregroundStyle(FlyBoxPanePalette.accent)
                            Text(group.name).font(.system(size:13,weight:.semibold)).lineLimit(1)
                        }.padding(.horizontal,10).padding(.vertical,6)
                            .background(FlyBoxPanePalette.surface,in:RoundedRectangle(cornerRadius:6))
                        if nav.selected(in:group) != nil {
                            Image(systemName:"chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            Text("任务详情").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength:4)
                        if nav.selected(in:group) != nil {
                            Button("全部对话") {var next=nav;next.page = .conversation;nav=next}
                                .font(.caption).buttonStyle(.link)
                        }
                    }.padding(.horizontal,12).frame(height:42)
                    Divider()
                    GroupConversation(store:store,group:group,connected:connected,connect:connect,copy:copy,
                                      taskID:nav.selected(in:group)?.id)
                        .id(nav.selected(in:group)?.id ?? group.id)
                    Divider()
                    // Sending always creates a new group task, never amends the selected history.
                    if nav.selected(in:group) != nil {
                        HStack {
                            Text("正在查看单个任务").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("返回对话发布新任务") {var next=nav;next.page = .conversation;nav=next}
                                .font(.caption).buttonStyle(.link)
                        }.padding(12)
                    } else {
                        GroupComposer(store:store,group:group)
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity).background(FlyBoxPanePalette.chat)
                Divider()
                GroupTaskSidebar(store:store,group:group,nav:selection,onClose:onClose,onEdit:onEdit)
                    .frame(width:taskWidth)
            }
        }
    }
}

struct GroupTaskSidebar: View {
    @ObservedObject var store: GroupHubStore
    let group: FlyGroup
    @Binding var nav: GroupTaskNavigation
    let onClose: () -> Void
    let onEdit: () -> Void
    private enum Action {
        case stop(FlyTask), continueTask(FlyTask), retry(FlyTask), discard(FlyTask)
        var title:String {
            switch self {
            case .stop: return "停止此任务？"
            case .continueTask: return "继续原生任务"
            case .retry: return "重新发起任务？"
            case .discard: return "放弃续办？"
            }
        }
    }
    @State private var action: Action?
    @State private var error = ""
    private var filter: Binding<GroupTaskNavigation.Filter> {
        Binding(get:{nav.filter},set:{ value in nav.filter=value })
    }
    private func show(_ task:FlyTask) {nav.page = .detail(task.id);error=""}
    private func copy(_ text:String) {NSPasteboard.general.clearContents();NSPasteboard.general.setString(text,forType:.string)}
    private func openNative(_ task:FlyTask) {
        if let sid=task.leadSession {copy(sid)}
        if let owner=task.historicalOwnerID,let app=store.installed.first(where:{$0.id==owner}),
           let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:app.id) {
            NSWorkspace.shared.open(url)
        } else {error="已复制会话 ID，请在对应平台查看。"}
    }
    private func proceed(_ task:FlyTask) {
        if store.canResume(task) {
            do {try store.resume(task,in:group);show(task)}
            catch {self.error=error.localizedDescription}
        } else {action = .continueTask(task)}
    }
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:8) {
                Label("任务",systemImage:"checklist").font(.system(size:13,weight:.semibold))
                Text("\(group.tasks.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength:0)
                Menu {
                    ForEach(GroupTaskNavigation.Filter.allCases,id:\.self) { value in
                        Button {filter.wrappedValue=value} label:{
                            if nav.filter==value {Label(value.rawValue + "（\(group.tasks.filter(value.includes).count)）",systemImage:"checkmark")}
                            else {Text(value.rawValue + "（\(group.tasks.filter(value.includes).count)）")}
                        }
                    }
                } label: {
                    Image(systemName:"line.3.horizontal.decrease").frame(width:18,height:22)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("筛选任务状态").help("筛选任务：\(nav.filter.rawValue)")
                Button(action:onEdit){Image(systemName:"gearshape").frame(width:20,height:22)}
                    .buttonStyle(.plain).disabled(store.isGroupActive(group))
                    .accessibilityLabel("编辑小组").help("编辑小组名称、成员、对接人和项目")
                Button(action:onClose){Image(systemName:"sidebar.left").frame(width:20,height:22)}
                    .buttonStyle(.plain).accessibilityLabel("收起右侧小组").help("收起小组面板")
            }.foregroundStyle(.secondary).padding(.horizontal,12).frame(height:42)
            Divider()
            let members=store.authorizedMembers(of:group)
            VStack(alignment:.leading,spacing:6) {
                HStack(spacing:6) {
                    Image(systemName:"person.2.circle.fill").font(.system(size:24)).foregroundStyle(FlyBoxPanePalette.accent.opacity(0.85))
                    VStack(alignment:.leading,spacing:2) {
                        Text(group.name).font(.system(size:13,weight:.semibold)).lineLimit(1)
                        Text(members.first(where:{$0.id==group.defaultContactID}).map{"对接人："+$0.name} ?? "未设置默认对接人")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength:4)
                    Menu {
                        ForEach(members) { member in
                            Text(member.name + " · " + store.connectionLabel(member))
                        }
                        if members.isEmpty {Text("暂无已授权成员")}
                    } label:{Text("\(members.count) 位成员").font(.caption2)}
                        .menuStyle(.borderlessButton).fixedSize().foregroundStyle(.secondary).help("查看成员与连接状态")
                }
                HStack {
                    Text(nav.filter.rawValue + " · \(nav.tasks(in:group).count)").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer(minLength:0)
                    if group.tasks.contains(where:{$0.state.active}) {
                        Text("\(group.tasks.filter{$0.state.active}.count) 进行中").font(.caption2).foregroundStyle(FlyBoxPanePalette.accent)
                    }
                }
            }.padding(.horizontal,12).padding(.vertical,12)
            Divider()
            if !error.isEmpty {
                Text(error).font(.caption).foregroundStyle(.orange).padding(9)
            }
            let tasks=nav.tasks(in:group)
            if tasks.isEmpty {
                VStack(spacing:8) {
                    Image(systemName:"list.bullet.rectangle").font(.title2)
                    Text(group.tasks.isEmpty ? "还没有任务" : "暂无此状态的任务").font(.caption.weight(.medium))
                    Text(group.tasks.isEmpty ? "在小组对话中发布任务后自动显示。" : "可切换筛选查看其他任务。").font(.caption2)
                }.foregroundStyle(.secondary).multilineTextAlignment(.center).padding(12)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(tasks) { task in
                            let selected=nav.selected(in:group)?.id==task.id
                            VStack(alignment:.leading,spacing:0) {
                                Button {show(task)} label: {GroupTaskRow(task:task)}
                                    .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                                HStack(spacing:10) {
                                    if !task.state.active && task.state != .done {
                                        Button {proceed(task)} label:{Label("继续",systemImage:"play")}
                                            .disabled(store.isGroupActive(group)).help("从安全检查点或已核验原生会话继续")
                                    }
                                    if store.stopping.contains(task.id) {
                                        Label("停止中…",systemImage:"hourglass").foregroundStyle(.secondary)
                                    }
                                    if store.canEnd(task,in:group) {
                                        Button {action = .stop(task)} label:{Label("停止",systemImage:"stop")}
                                            .foregroundStyle(.red)
                                    }
                                    Spacer(minLength:0)
                                    Menu {
                                        if let message=task.userMessage {Button("复制任务原文"){copy(message)}}
                                        if let sid=task.leadSession {
                                            Button("复制原生会话 ID"){copy(sid)}
                                            Button("打开原生 Agent 并复制 ID"){openNative(task)}
                                        }
                                        if !task.state.active && task.userMessage != nil {
                                            Button("重新发起…"){action = .retry(task)}.disabled(store.isGroupActive(group))
                                        }
                                        if store.recoveryLabel(task) != nil {
                                            Button("放弃续办…"){action = .discard(task)}.disabled(store.isGroupActive(group))
                                        }
                                    } label:{Image(systemName:"ellipsis.circle").frame(width:19,height:18)}
                                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                        .accessibilityLabel("更多任务操作")
                                }.font(.caption).buttonStyle(.link).padding(.leading,27).padding(.trailing,8).padding(.bottom,8)
                                if task.state == .stopped || store.stopping.contains(task.id) {
                                    Text(task.note).font(.caption2).foregroundStyle(.secondary).padding(.leading,27).padding(.trailing,8).padding(.bottom,7)
                                }
                                if selected,let label=store.recoveryLabel(task) {
                                    Text(label).font(.caption2).foregroundStyle(.secondary).padding(.leading,27).padding(.bottom,7)
                                }
                            }.background(selected ? FlyBoxPanePalette.outgoing : Color.clear,in:RoundedRectangle(cornerRadius:6))
                            Divider().padding(.horizontal,5)
                        }
                    }.padding(.horizontal,7).padding(.vertical,4)
                }
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(FlyBoxPanePalette.sidebar)
            .alert(action?.title ?? "",isPresented:Binding(get:{action != nil},set:{if !$0 {action=nil}}),presenting:action) { choice in
                switch choice {
                case .stop(let task):
                    Button("停止任务",role:.destructive){store.stop(task,in:group);show(task)}
                case .continueTask(let task):
                    if store.canContinueNative(task,in:group) {
                        Button("在原生会话继续"){
                            do {try store.continueNative(task,in:group);show(task)}
                            catch {self.error=error.localizedDescription}
                        }
                    }
                    if task.leadSession != nil {Button("打开 Agent 并复制会话 ID"){openNative(task)}}
                case .retry(let task):
                    Button("确认重新发起"){
                        do {let id=try store.retry(task,in:group);nav.filter = .all;nav.page = .detail(id);error=""}
                        catch {self.error=error.localizedDescription}
                    }
                case .discard(let task):
                    Button("放弃续办",role:.destructive){store.abandonRecovery(task,in:group);show(task)}
                }
                Button("取消",role:.cancel){}
            } message:{choice in
                switch choice {
                case .stop: Text("停止后续调度，并向正在执行本任务的已支持的 Agent 发送原生停止指令。保留历史，等待并显示停止回执；无回执不视为原生已停止。")
                case .continueTask(let task):
                    Text(store.canContinueNative(task,in:group)
                         ? "已核验原生会话，沿用该会话当前模型。只发起继续未完成事项的指令，不重发原始任务；如仍在运行或等待审批，将停下。"
                         : "缺少安全检查点或可核验的已授权原生会话。请先在原生 Agent 中核对或处理审批。如确认需要从头执行，可在更多菜单选择重新发起。")
                case .retry: Text("将按当前小组配置创建一个新任务并发送原文。请确认原生会话中没有仍在执行或已完成的重复任务；原任务及历史保留。")
                case .discard: Text("只清理 FlyBox 临时检查点，不取消原生任务，也不删除历史。")
                }
            }

    }
}

struct GroupTaskRow: View {
    let task: FlyTask
    private var owner: String {
        let name=task.leadName ?? "历史负责人"
        return (task.ownerID == Agent.dshID || (task.ownerID == nil && ["lead","DSH","DSH 桌面","DSH（本机 Web Host）"].contains(name))) ? Agent.dshName : name
    }
    private var statusColor: Color {
        if task.state == .done { return Color(red:0.15,green:0.43,blue:0.28) }
        if task.state == .stopped {return .secondary}
        if task.state.active { return FlyBoxPanePalette.accent }
        return Color(red:0.63,green:0.30,blue:0.04)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(alignment:.top,spacing:6) {
                Image(systemName:task.state == .done ? "checkmark.circle.fill" : task.state.active ? "circle.dotted" : "circle")
                    .foregroundStyle(statusColor).font(.system(size:13))
                Text(task.userMessage ?? task.title).font(.system(size:12,weight:.medium))
                    .lineLimit(2).frame(maxWidth:.infinity,alignment:.leading)
                Image(systemName:"chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            HStack(spacing:5) {
                Text(task.state.rawValue.replacingOccurrences(of:"主脑",with:"负责人"))
                    .font(.caption2.weight(.medium)).foregroundStyle(statusColor)
                Text("·").foregroundStyle(.tertiary)
                Text("\(task.progress)%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength:3)
                Text(task.updated,format:.dateTime.month().day().hour().minute()).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.leading,19)
            Text(owner).font(.caption2).foregroundStyle(.secondary).lineLimit(1).padding(.leading,19)
            if task.state.active {
                ProgressView(value:Double(min(100,max(0,task.progress))),total:100)
                    .controlSize(.small).tint(statusColor).padding(.leading,19)
            }
        }.padding(.horizontal,8).padding(.vertical,10)
            .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
    }
}

struct GroupConversation: View {
    @ObservedObject var store: GroupHubStore
    let group: FlyGroup
    let connected: Bool
    let connect: () -> Void
    let copy: (String) -> Void
    var taskID: UUID? = nil
    private var tasks: [FlyTask] { taskID.map { id in group.tasks.filter{$0.id == id} } ?? group.tasks }
    private let tail = "conversation-tail"
    @State private var atTail = true
    private var latest: UUID? { tasks.first?.visibleTimeline.last?.id }

    var body: some View {
        if tasks.isEmpty {
            VStack(spacing:8) {
                Text(group.name).font(.headline).foregroundStyle(.primary)
                Text(connected ? "开始小组对话，使用 @ 指定成员。" : "暂无可接单的成员").font(.subheadline)
                if !connected {Button("打开平台接入…",action:connect).font(.caption)}
                Spacer(minLength:0)
            }.multilineTextAlignment(.center).foregroundStyle(.secondary)
                .padding(.horizontal,20).padding(.top,68)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 13) {
                        ForEach(Array(tasks.reversed())) { task in
                            taskMessages(task)
                        }
                        Color.clear.frame(height: 1).id(tail)
                            .onAppear { atTail = true }
                            .onDisappear { atTail = false }
                    }.padding(16)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: latest) { _, _ in
                    if atTail {
                        withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(tail, anchor: .bottom) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func taskMessages(_ task: FlyTask) -> some View {
        let events = task.visibleTimeline
        let historicLead = task.leadName ?? "历史负责人"
        // Old tasks store a label and may predate the app-name mapping; don't relabel another provider.
        let knownDSHAlias = ["lead","DSH","DSH 桌面","DSH（本机 Web Host）"].contains(historicLead)
        let leadLabel = (task.ownerID == Agent.dshID || (task.ownerID == nil && knownDSHAlias)) ? Agent.dshName : historicLead
        HStack(alignment: .firstTextBaseline) {
            Spacer(minLength: 36)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 7) {
                    Text("我")
                    Text("负责人：" + leadLabel).lineLimit(1)
                    if let time = task.timeline?.first?.time { Text(time, style: .time).monospacedDigit() }
                }.font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 5) {
                    if let message = task.userMessage {
                        if task.title != message && !task.title.matchesNumberedTask {
                            Text(task.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        Text(message).font(.body).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    } else {
                        Text(task.title).font(.body.weight(.medium))
                        Text("这条旧任务未保存正文").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 12).padding(.vertical, 8)
                    .background(FlyBoxPanePalette.outgoing, in: RoundedRectangle(cornerRadius: 11))
            }
        }.padding(.top, 4)
        ForEach(events) { event in
            let isSystem = [.planning, .interrupted, .failed, .systemBlocked, .legacy].contains(event.kind)
            let oldMember = task.members.first { $0.name == event.member && $0.id == Agent.dshID }
            let speaker = oldMember != nil ? Agent.dshName : (event.member ?? (isSystem ? "FlyBox" : leadLabel + " · 负责人"))
            let end = event.id == events.last?.id
            let warning = [.blocked, .systemBlocked, .failed, .interrupted].contains(event.kind)
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: icon(event))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(warning ? Color(red:0.63,green:0.30,blue:0.04) : FlyBoxPanePalette.accent)
                    .frame(width: 26, height: 26).background(FlyBoxPanePalette.incoming, in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(speaker).fontWeight(.medium)
                        Text(event.time, style: .time).monospacedDigit()
                    }.font(.caption).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 5) {
                        Text((event.text.isEmpty ? task.state.rawValue : event.text).replacingOccurrences(of: "主脑", with: "负责人")).fixedSize(horizontal: false, vertical: true)
                        if let progress = event.progress {
                            Text(progress == 100 ? "已完成 · 100%" : "进度 \(progress)%")
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        if end && (task.state.active || task.leadSession != nil || store.recoveryLabel(task) != nil) {
                            HStack(spacing: 9) {
                                if task.leadSession != nil {
                                    Menu("原生会话") {
                                        if let id=task.leadSession { Button("复制 " + leadLabel + " 会话 ID") { copy(id) } }
                                        ForEach(task.members) { member in
                                            if let id=member.session { Button("复制 "+GroupHubStore.displayAgent(member.name,id:member.id)+" 会话 ID") { copy(id) } }
                                        }
                                    }.menuStyle(.borderlessButton).fixedSize().font(.caption)
                                }
                            }
                            if !task.state.active, let label=store.recoveryLabel(task) {
                                Text(label).font(.caption).foregroundStyle(.secondary)

                            }
                            let artifacts = (task.artifacts ?? []) + task.members.flatMap{$0.artifacts ?? []}
                            if !artifacts.isEmpty {
                                Menu("成果路径（\(Set(artifacts).count)）") {
                                    ForEach(Array(Set(artifacts)).sorted(),id:\.self){path in Button(path){copy(path)}}
                                }.menuStyle(.borderlessButton).font(.caption)
                            }
                        }
                    }.padding(.horizontal, 11).padding(.vertical, 8)
                        .background(FlyBoxPanePalette.incoming, in: RoundedRectangle(cornerRadius: 11))
                }
                Spacer(minLength: 28)
            }.accessibilityElement(children: .contain)
        }
    }

    private func icon(_ event: GroupEvent) -> String {
        switch event.kind {
        case .planning: return "clock"
        case .leadSession, .memberSession: return "bubble.left"
        case .assignment: return "arrow.triangle.branch"
        case .executing: return "play.fill"
        case .returned: return "arrow.turn.up.left"
        case .review: return "checklist"
        case .completed: return "checkmark"
        case .blocked, .systemBlocked, .failed, .interrupted: return "exclamationmark"
        case .progress, .legacy: return "ellipsis"
        }
    }
}

struct GroupDraft {
    var input = ""
}

struct GroupComposer: View {
    @ObservedObject var store: GroupHubStore
    @EnvironmentObject private var presentation: GroupPresentation
    let group: FlyGroup
    @State private var draft = GroupDraft()
    @State private var error = ""
    @FocusState private var focused: Bool
    private var members: [GroupAgent] { store.authorizedMembers(of:group) }
    private var suggestions: [GroupAgent] { GroupAddress.suggestions(for:draft.input,members:members) }
    private var active: Bool { store.isGroupActive(group) }
    private var hasInput: Bool { !draft.input.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    private var hint: String {
        if active { return "当前任务正在跟进 · 草稿可先编辑" }
        if hasInput, let route = try? GroupAddress.resolve(draft.input,members:members,defaultID:group.defaultContactID) {
            let status = store.eligibleToRun(route.owner,in:group) ? "" : " · " + store.dispatchLabel(route.owner,in:group)
            return (route.direct ? "单发给：" : "由默认对接人跟进：") + route.owner.name + status
        }
        if let contact = members.first(where: { $0.id == group.defaultContactID }) {
            return "不 @ 由 \(contact.name) 跟进；开头输入 @ 可单发"
        }
        return "在「编辑小组」设置默认对接人，或在开头 @ 成员"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !suggestions.isEmpty {
                ScrollView {
                    VStack(alignment:.leading,spacing:3) {
                        ForEach(suggestions) { member in
                            Button {
                                draft.input = "@" + GroupAddress.token(member,among:members) + " "
                                focused = true
                            } label: {
                                HStack {
                                    Text(member.name).lineLimit(1)
                                    Spacer()
                                    Text(store.dispatchLabel(member,in:group)).font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,8).padding(.vertical,4)
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: min(128, CGFloat(suggestions.count) * 29))
                    .padding(4).background(.white,in:RoundedRectangle(cornerRadius:8))
                    .accessibilityLabel("@ 成员建议")
            }
            VStack(alignment:.leading,spacing:7) {
                TextField("发送小组任务，@成员 单发…",text:$draft.input,axis:.vertical)
                    .focused($focused).textFieldStyle(.plain).lineLimit(2...4)
                    .accessibilityLabel("任务内容")
                HStack(alignment:.center,spacing:8) {
                    Text(error.isEmpty ? hint : error).font(.caption2)
                        .foregroundStyle(error.isEmpty ? Color.secondary : Color.orange).lineLimit(2)
                    Spacer(minLength:0)
                    Button(action:send) {
                        Image(systemName:"arrow.up.circle.fill").font(.system(size:26))
                            .foregroundStyle(active || !hasInput ? Color.secondary.opacity(0.35) : FlyBoxPanePalette.accent)
                    }.buttonStyle(.plain).disabled(active || !hasInput)
                        .keyboardShortcut(.return,modifiers:.command)
                        .help("发送任务（⌘↩）").accessibilityLabel("发送任务")
                }
            }.padding(11).background(.white,in:RoundedRectangle(cornerRadius:12))
                .overlay{RoundedRectangle(cornerRadius:12).strokeBorder(FlyBoxPanePalette.border).allowsHitTesting(false)}
            if let path=group.projectPath {
                Label(URL(fileURLWithPath:path).lastPathComponent,systemImage:"folder")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).help(path)
            }
        }.padding(.horizontal,14).padding(.vertical,10)
            .onAppear { draft = presentation.drafts[group.id] ?? GroupDraft() }
            .onChange(of: draft.input) { _, input in
                error = ""
                presentation.drafts[group.id] = input.isEmpty ? nil : draft
            }
    }

    private func send() {
        guard hasInput, !active else { return }
        do {
            try store.submit(group:group,input:draft.input)
            draft = GroupDraft(); presentation.drafts[group.id] = nil; error = ""
        } catch { self.error = error.localizedDescription }
    }
}

private extension String {
    var matchesNumberedTask: Bool {
        guard hasPrefix("任务 ") else { return false }
        return Int(dropFirst(3)) != nil
    }
}
