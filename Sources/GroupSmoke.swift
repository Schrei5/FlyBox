import AppKit
import SwiftUI

@MainActor private final class GroupFixture: GroupTransport {
    var outputs: [String]
    var turns: [String] = []
    var sessionKeys: [String] = []
    var projects: [String?] = []
    var models: [String?] = []
    var returnsProject = true
    var failure: GroupFailure?
    init(_ values:[String]) {outputs=values}
    func createSession(project:String?,preset:String?,model:String?,key:String) async throws -> NativeSession {
        if let failure { throw failure }
        projects.append(project);sessionKeys.append(key);models.append(model)
        return NativeSession(id:"native-"+key,projectID:project != nil && returnsProject ? "fixture-workspace":nil)
    }
    func turn(_ id:String,_ prompt:String,key:String) async throws -> String {
        turns.append(prompt)
        guard !outputs.isEmpty else {throw GroupFailure.stopped("Unexpected fixture turn")}
        return outputs.removeFirst()
    }
}
@MainActor enum GroupSmoke {
    static func fixture() async throws {
        let pm=GroupAgent(id:"pm",name:"主脑",connector:.dsh,model:"test/planner")
        let member=GroupAgent(id:"member",name:"成员",connector:.dsh,model:"test/worker")
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("flybox-fixture-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let canonical=try GroupRules.project(dir.path)
        let group=FlyGroup(id:UUID(),name:"fixture",members:[pm,member],projectPath:canonical)
        let seed=FlyTask(id:UUID(),title:"标题",requested:[member.id],ownerID:pm.id)
        let lead=GroupFixture([
            "{\"assignments\":[{\"agentId\":\"member\",\"task\":\"完成指定的一项\"}]}",
            "{\"progress\":65,\"status\":\"working\",\"note\":\"收到成员回报\"}",
            "{\"progress\":100,\"status\":\"done\",\"note\":\"通过\"}"
        ])
        let worker=GroupFixture(["{\"status\":\"done\",\"summary\":\"fixture\",\"handoff\":\"private-body-fixture\",\"artifacts\":[]}"])
        var updates:[FlyTask]=[]
        try await GroupEngine().run(group:group,task:seed,prompt:"private-user-fixture",transports:[pm.id:lead, member.id:worker]){updates.append($0)}
        precondition(updates.last?.state == .done && updates.last?.progress == 100)
        precondition(updates.contains{$0.progress==65})
        precondition(lead.projects==[canonical] && worker.projects==[canonical])
        precondition(lead.models==["test/planner"] && worker.models==["test/worker"])
        precondition(lead.sessionKeys.first != worker.sessionKeys.first)
        precondition(lead.turns.last?.contains("private-body-fixture")==true)
        let final = updates.last!
        let events = final.visibleTimeline
        precondition(events.map(\.kind) == [.planning, .leadSession, .assignment, .memberSession, .executing, .returned, .progress, .review, .completed])
        precondition(events.filter { $0.member == member.name }.count == 3)
        precondition(events.last?.progress == 100 && events.contains { $0.kind == .progress && $0.progress == 65 })
        let persisted = try JSONDecoder().decode(FlyTask.self,from:JSONEncoder().encode(final))
        precondition(persisted.visibleTimeline.map(\.id) == final.visibleTimeline.map(\.id))
        let prior = try JSONDecoder().decode(FlyTask.self,from:JSONEncoder().encode(seed))
        precondition(prior.timeline == nil && prior.visibleTimeline.map(\.kind) == [.legacy])
        let serialized=String(data:try JSONEncoder().encode(updates),encoding:.utf8)!
        precondition(!serialized.contains("private-body-fixture") && !serialized.contains("private-user-fixture"))
        let unknown=GroupFixture(["{\"assignments\":[{\"agentId\":\"outside\",\"task\":\"test\"}]}"])
        let untouched=GroupFixture([])
        do {
            try await GroupEngine().run(group:group,task:seed,prompt:"test",transports:[pm.id:unknown,member.id:untouched]){_ in}
            preconditionFailure("Out of roster assignment should be rejected")
        } catch {precondition(untouched.turns.isEmpty && untouched.sessionKeys.isEmpty)}
        var old=FlyTask(id:UUID(),title:"历史任务",requested:[],leadName:"lead")
        old.state = .blocked;old.leadSession="native-original";old.userMessage="原任务不应自动重发"
        let legacyScope=FlyGroup(id:UUID(),name:"历史任务测试",members:[pm],projectPath:nil,defaultContactID:pm.id)
        let continuation=WorkflowSnapshot(group:legacyScope,seed:old,prompt:GroupHubStore.continuationPrompt,
            grants:[:],continuationKey:"fresh-continue")
        let followup=GroupFixture(["{\"progress\":80,\"status\":\"blocked\",\"note\":\"等待确认\"}"])
        let continued=try await GroupHubStore.continueExisting(continuation,provider:followup)
        precondition(continued.status=="blocked" && continued.progress==80)
        precondition(followup.sessionKeys.isEmpty && followup.turns.count==1)
        precondition(followup.turns[0]==GroupHubStore.continuationPrompt && !followup.turns[0].contains(old.userMessage!))
        let one=GroupFixture(["{\"assignments\":[]}","{\"status\":\"done\",\"summary\":\"原生自做结果\",\"artifacts\":[]}","{\"progress\":100,\"status\":\"done\",\"note\":\"通过\"}"])
        let solo=FlyGroup(id:UUID(),name:"solo",members:[pm],projectPath:nil)
        var states:[FlyTask.State]=[]
        try await GroupEngine().run(group:solo,task:FlyTask(id:UUID(),title:"solo",requested:[],ownerID:pm.id),prompt:"test",transports:[pm.id:one]){states.append($0.state)}
        precondition(states.last == .done && one.projects == [nil])
        let rotated = GroupFixture(["{\"assignments\":[]}","{\"status\":\"done\",\"summary\":\"另一成员单独执行\",\"artifacts\":[]}","{\"progress\":100,\"status\":\"done\",\"note\":\"通过\"}"])
        var second: FlyTask?
        try await GroupEngine().run(group:group,
            task:FlyTask(id:UUID(),title:"换负责人",requested:[],ownerID:member.id),
            prompt:"test",transports:[member.id:rotated]) { second = $0 }
        precondition(second?.state == .done && second?.ownerID == member.id && second?.leadName == member.name)
        precondition(rotated.models == ["test/worker"] && rotated.projects == [canonical])
        let invalid = GroupFixture([])
        do {
            try await GroupEngine().run(group:group,task:FlyTask(id:UUID(),title:"未指定",requested:[]),prompt:"test",
                                       transports:[pm.id:invalid]){_ in}
            preconditionFailure("No implicit task owner")
        } catch is GroupFailure { precondition(invalid.sessionKeys.isEmpty) }
        let dsh = GroupAgent(id:"com.deepseek.dsh",name:"DeepSeek Harness",connector:.bridge)
        let demo = [dsh, member]
        let normal = try GroupAddress.resolve("看看 dev@example.com 的需求",members:demo,defaultID:dsh.id)
        precondition(!normal.direct && normal.owner.id == dsh.id && normal.body.contains("@example.com"))
        let mention = try GroupAddress.resolve(" ＠dsh：帮我排查",members:demo,defaultID:member.id)
        precondition(mention.direct && mention.owner.id == dsh.id && mention.body == "帮我排查")
        let full = try GroupAddress.resolve("@DeepSeek Harness\n跑测试",members:demo,defaultID:nil)
        precondition(full.body == "跑测试" && full.owner.id == dsh.id)
        precondition(GroupAddress.suggestions(for:"@Dee",members:demo).map(\.id) == [dsh.id])
        let duplicate = GroupAgent(id:"dup",name:dsh.name,connector:.bridge)
        let token = GroupAddress.token(duplicate,among:demo + [duplicate])
        let disambiguated = try GroupAddress.resolve("@\(token) 校对",members:demo+[duplicate],defaultID:dsh.id)
        precondition(disambiguated.owner.id == duplicate.id)
        for bad in ["@不存在 校对","@DSH","@DSH @成员 校对","@DeepSeek Harness 校对"] {
            do {
                _ = try GroupAddress.resolve(bad,members:demo+[duplicate],defaultID:dsh.id)
                preconditionFailure("Bad address must not fall back")
            } catch is GroupFailure {}
        }
        let individual = GroupFixture(["{\"status\":\"done\",\"summary\":\"完成\",\"artifacts\":[]}","{\"progress\":100,\"status\":\"done\",\"note\":\"完成\"}"])
        let notCalled = GroupFixture([])
        var directResult: FlyTask?
        try await GroupEngine().run(group:group,
            task:FlyTask(id:UUID(),title:"单发",requested:[],ownerID:member.id,direct:true),
            prompt:"只给这位成员的原始任务",transports:[pm.id:notCalled, member.id:individual]){directResult=$0}
        precondition(directResult?.state == .done && directResult?.members.isEmpty == true)
        precondition(individual.turns.count == 2 && individual.turns.first?.contains("只给这位成员的原始任务")==true)
        precondition(individual.projects == [canonical] && individual.models == ["test/worker"])
        precondition(notCalled.turns.isEmpty && notCalled.sessionKeys.isEmpty)
        let uncertain=GroupFixture(["{\"assignments\":[{\"agentId\":\"member\",\"task\":\"test\"}]}"])
        let noProject=GroupFixture([]);noProject.returnsProject=false
        do {
            try await GroupEngine().run(group:group,task:seed,prompt:"test",transports:[pm.id:uncertain,member.id:noProject]){_ in}
            preconditionFailure("Project mismatch should block sending")
        } catch {precondition(noProject.turns.isEmpty)}
        // Unordered dependent steps, project artifacts, and verified handoff.
        let qa=GroupAgent(id:"qa",name:"QA",connector:.bridge,role:"测试验收")
        let trio=FlyGroup(id:UUID(),name:"pipeline",members:[pm,member,qa],projectPath:canonical)
        let scenario=FlyTask(id:UUID(),title:"三角色",requested:[],ownerID:pm.id)
        let plan = "{\"assignments\":[{\"agentId\":\"qa\",\"task\":\"测设计\",\"dependsOn\":[\"member\"]},{\"agentId\":\"member\",\"task\":\"设计\",\"dependsOn\":[]}]}"
        let check = "{\"progress\":60,\"status\":\"working\",\"note\":\"回执通过\"}"
        let done = "{\"progress\":100,\"status\":\"done\",\"note\":\"验收通过\"}"
        let artifact = dir.appendingPathComponent("prototype.txt")
        try Data("fixture only".utf8).write(to:artifact)
        let design = "{\"status\":\"done\",\"summary\":\"设计已完成\",\"handoff\":\"设计验收细节\",\"artifacts\":[\"prototype.txt\"]}"
        let verified = "{\"status\":\"done\",\"summary\":\"测试通过\",\"artifacts\":[]}"
        let manager=GroupFixture([plan,check,check,done]),designer=GroupFixture([design]),tester=GroupFixture([verified])
        var pipeline:FlyTask?
        try await GroupEngine().run(group:trio,task:scenario,prompt:"run pipeline",transports:[pm.id:manager,member.id:designer,qa.id:tester]){pipeline=$0}
        precondition(pipeline?.state == .done && pipeline?.members.map(\.id)==[member.id,qa.id])
        precondition(tester.turns.first?.contains("设计验收细节")==true && tester.turns.first?.contains("prototype.txt")==true)
        precondition(pipeline?.members.first?.artifacts == ["prototype.txt"])
        precondition(manager.turns.first?.contains("测试验收")==true)
        let block="{\"status\":\"blocked\",\"summary\":\"未获审批\",\"artifacts\":[]}"
        let blockedManager=GroupFixture([plan,"{\"progress\":0,\"status\":\"blocked\",\"note\":\"等待批准\"}"]),blockedDesigner=GroupFixture([block]),unusedQA=GroupFixture([])
        try await GroupEngine().run(group:trio,task:scenario,prompt:"run pipeline",transports:[pm.id:blockedManager,member.id:blockedDesigner,qa.id:unusedQA]){pipeline=$0}
        precondition(pipeline?.state == .blocked && unusedQA.sessionKeys.isEmpty && blockedManager.turns.count==2)
        let bad = LeadPlan(assignments:[.init(agentId:member.id,task:"x",dependsOn:[qa.id]),.init(agentId:qa.id,task:"y",dependsOn:[member.id])])
        do {_ = try GroupRules.ordered(bad,members:[member,qa],requested:[]);preconditionFailure("Cycle accepted")}
        catch is GroupFailure {}
        for path in ["../secret","missing.txt","/tmp/a"] {
            let receipt=try GroupRules.stableData(WorkerReceipt(status:"done",summary:"bad",artifacts:[path]))
            do {_=try GroupRules.receipt(String(data:receipt,encoding:.utf8)!,project:canonical);preconditionFailure("Unsafe artifact accepted")}
            catch is GroupFailure {}
        }
        // Durable checkpoint: verified receipts replay locally, unknown operation is never invoked again.
        let bridge=FlyBoxBridge(root:dir.appendingPathComponent("bridge"))
        try bridge.prepare()
        let journal=WorkflowJournal(bridge,taskID:scenario.id)
        try journal.create(WorkflowSnapshot(group:trio,seed:scenario,prompt:"run pipeline",grants:[:]))
        let firstOwner=GroupFixture([plan,check,check,done]),firstDesigner=GroupFixture([design]),offline=GroupFixture([verified])
        offline.failure = .notSent("fixture offline")
        func connectors(_ j:WorkflowJournal,_ a:GroupFixture,_ b:GroupFixture,_ c:GroupFixture)->[String:any GroupTransport] {
            [pm.id:CheckpointTransport(j,pm.id,a),member.id:CheckpointTransport(j,member.id,b),qa.id:CheckpointTransport(j,qa.id,c)]
        }
        do {
            try await GroupEngine().run(group:trio,task:scenario,prompt:"run pipeline",transports:connectors(journal,firstOwner,firstDesigner,offline)){_ in}
            preconditionFailure("Expected known-not-sent")
        } catch {precondition(journal.safeToResume)}
        let reopened=WorkflowJournal(bridge,taskID:scenario.id)
        let resumedOwner=GroupFixture([check,done]),resumedDesigner=GroupFixture([]),resumedQA=GroupFixture([verified])
        try await GroupEngine().run(group:trio,task:scenario,prompt:"run pipeline",transports:connectors(reopened,resumedOwner,resumedDesigner,resumedQA)){pipeline=$0}
        precondition(pipeline?.state == .done && resumedDesigner.turns.isEmpty && resumedDesigner.sessionKeys.isEmpty)
        precondition(resumedOwner.sessionKeys.isEmpty && resumedOwner.turns.count == 2 && resumedQA.turns.count == 1)
        reopened.discard()
        let uncertainID=UUID()
        let unknownJournal=WorkflowJournal(bridge,taskID:uncertainID)
        try unknownJournal.create(WorkflowSnapshot(group:trio,seed:FlyTask(id:uncertainID,title:"uncertain",requested:[],ownerID:pm.id),prompt:"test",grants:[:]))
        let uncertainProvider=GroupFixture([])
        uncertainProvider.failure = .uncertain("claimed, no receipt")
        do {_=try await unknownJournal.session(uncertainProvider,agentID:pm.id,project:nil,preset:nil,model:nil,key:"uncertain-test");preconditionFailure("Expected unknown result")}
        catch {precondition(!unknownJournal.safeToResume)}
        let replacement=GroupFixture([])
        do {_=try await unknownJournal.session(replacement,agentID:pm.id,project:nil,preset:nil,model:nil,key:"uncertain-test");preconditionFailure("Duplicate native session")}
        catch {precondition(replacement.sessionKeys.isEmpty)}
        print("PASS: dependency topology, project artifact verification, handoff, blocked downstream, durable checkpoints, no resend after uncertain receipt.")
        print("PASS: Task owner chooses assignment, named member enforced, independent project-bound native sessions, status-only metadata, task owner review, main-only task without project, invalid roster and project fail closed.")
    }

    static func view() throws {
        let key="local.agentconsole.grp-smoke-"+UUID().uuidString
        let defaults=UserDefaults(suiteName:key)!
        defer {defaults.removePersistentDomain(forName:key)}
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(key)
        defer { try? FileManager.default.removeItem(at:root) }
        let bridge=FlyBoxBridge(root:root)
        let store=GroupHubStore(settings:defaults,bridge:bridge)
        store.updateRoster(Agent.initial)
        let request=BridgeRequest(id:UUID(),name:"lead",adapter:"DeepSeek Harness 测试",supportsProjects:true,version:1)
        try bridge.write(request,to:bridge.path("requests",request.id))
        try store.approve(request,target:"com.deepseek.dsh")
        precondition(store.roster.map(\.id) == ["com.deepseek.dsh"] && store.installed.count == 3)
        precondition(store.roster.first?.name == Agent.dshName && store.requestLabel(request) == Agent.dshName)
        precondition(store.grants.first?.name == "lead", "Display normalization must not mutate the grant")
        precondition(GroupHubStore.displayAgent("lead",id:"other-agent") == "lead")

        do {
            try store.create(name:"不能选未配对桌面图标",members:["com.deepseek.dsh","com.google.GeminiMacOS"],project:nil)
            preconditionFailure("Desktop-only icon must not appear in a new group")
        } catch {}
        try store.create(name:"本地界面测试",members:["com.deepseek.dsh"],project:nil)
        let seedGroup = store.current!
        // Simulate a group persisted by an older build; retain its old members and history.
        let legacyOwner = seedGroup.members[0]
        let desktop = GroupAgent(id:"com.google.GeminiMacOS",name:"Gemini",connector:.launcherOnly)
        struct LegacyGroup: Encodable {
            let id: UUID
            let name: String
            let lead: GroupAgent
            let members: [GroupAgent]
            let tasks: [FlyTask]
        }
        var task = FlyTask(id: UUID(),title: "核对小游戏发布流程",requested: [])
        task.record(.planning, "等待主脑制定计划")
        task.record(.assignment, "已派单给 Gemini")
        task.record(.executing, "已创建原生会话并绑定项目，开始执行", member: "Gemini")
        task.record(.returned, "原生会话已回复，已交主脑核对", member: "Gemini")
        task.record(.review, "主脑核对总体结果")
        task.state = .done; task.progress = 100
        task.leadSession = "native-old-lead"
        task.members = [MemberRun(id:"com.google.GeminiMacOS",name:"Gemini",session:"native-old-member",phase:"已回报主脑")]
        task.record(.completed, "已核对，详细结果见原生会话", progress: 100)
        let legacy = LegacyGroup(id:seedGroup.id,name:seedGroup.name,lead:legacyOwner,members:[desktop],tasks:[task])
        defaults.set(try JSONEncoder().encode([legacy]),forKey:"flybox-group-meta-v1")
        let displayStore = GroupHubStore(settings: defaults, bridge: bridge)
        displayStore.updateRoster(Agent.initial)
        let group = displayStore.current!
        precondition(displayStore.authorizedMembers(of:group).map(\.id) == [legacyOwner.id],
                     "old leader becomes a regular member; desktop-only shortcuts stay excluded")
        let migrated = try JSONSerialization.jsonObject(with: defaults.data(forKey:"flybox-group-meta-v1")!) as! [[String:Any]]
        precondition(migrated[0]["lead"] == nil && group.tasks.first?.ownerID == legacyOwner.id && group.defaultContactID == legacyOwner.id)
        precondition(displayStore.current?.tasks.first?.leadSession == "native-old-lead", "legacy task history stays intact")
        // Exercise the same save method used by the edit sheet: renamed group,
        // member changes and project binding without touching the original task/session.
        let newLead = BridgeRequest(id: UUID(), name: "另一个本机 Agent", adapter: "测试", supportsProjects: true, version: 1)
        try bridge.write(newLead,to:bridge.path("requests",newLead.id))
        try displayStore.approve(newLead,target:"")
        let otherID = "bridge-" + newLead.id.uuidString.lowercased()
        let temporaryProject = root.appendingPathComponent("edit-project",isDirectory:true)
        try FileManager.default.createDirectory(at:temporaryProject,withIntermediateDirectories:true)
        func expectInvalid(_ change: () throws -> Void) throws {
            do { try change(); preconditionFailure("Invalid group edit must be rejected") }
            catch is GroupFailure {}
        }
        try expectInvalid { try displayStore.update(id:group.id,name:" ",members:[otherID],project:nil) }
        try expectInvalid { try displayStore.update(id:group.id,name:"测试",members:[],project:nil) }
        try expectInvalid { try displayStore.update(id:group.id,name:"测试",members:[otherID,"unknown"],project:nil) }
        try expectInvalid { try displayStore.update(id:group.id,name:"测试",members:["com.google.GeminiMacOS"],project:nil) }
        try expectInvalid { try displayStore.update(id:group.id,name:"测试",members:[otherID],project:temporaryProject.appendingPathComponent("missing").path) }
        precondition(displayStore.current?.name == group.name)
        try displayStore.update(id:group.id,name:"  已改名  ",members:[otherID,"com.deepseek.dsh"],project:temporaryProject.path,defaultContactID:otherID)
        let edited = displayStore.current!
        precondition(edited.id == group.id && edited.name == "已改名" && edited.members.contains(where: { $0.id == otherID }))
        precondition(Set(edited.members.map(\.id)) == [legacyOwner.id,otherID])
        precondition(edited.projectPath == temporaryProject.resolvingSymlinksInPath().path)
        let oldTask = edited.tasks.first!
        precondition(oldTask.id == task.id && oldTask.leadName == legacyOwner.name && oldTask.leadSession == "native-old-lead")
        precondition(oldTask.members.first?.session == "native-old-member" && oldTask.visibleTimeline.map(\.id) == task.visibleTimeline.map(\.id))
        try displayStore.update(id:group.id,name:edited.name,members:Set(edited.members.map(\.id)),project:nil,defaultContactID:otherID)
        let restored = GroupHubStore(settings:defaults,bridge:bridge).current!
        precondition(restored.id == group.id && restored.projectPath == nil && restored.defaultContactID == otherID && restored.tasks.first?.leadName == legacyOwner.name)
        // A live heartbeat is sufficient for submit() to put the job in the local queue.
        // This synchronous smoke immediately cancels it; no test connects to a real provider.
        struct TestPulse: Codable { let id: UUID; let version: Int; let modelChoices: [PlatformModelChoice] }
        let advertised = PlatformModelChoice(id:"provider/verified",label:"已核验模型")
        try bridge.write(TestPulse(id:newLead.id,version:1,modelChoices:[advertised]),to:bridge.lane(newLead.id).appendingPathComponent("heartbeat.json"))
        try expectInvalid {
            try displayStore.update(id:group.id,name:edited.name,members:Set(edited.members.map(\.id)),
                                    project:nil,defaultContactID:otherID,models:[otherID:"unknown"])
        }
        try displayStore.update(id:group.id,name:edited.name,members:Set(edited.members.map(\.id)),
                                project:nil,defaultContactID:otherID,models:[otherID:advertised.id],roles:[otherID:"视觉设计"])
        precondition(displayStore.current?.members.first(where: { $0.id == otherID })?.model == advertised.id)
        precondition(GroupHubStore(settings:defaults,bridge:bridge).current?.members.first(where:{$0.id==otherID})?.role == "视觉设计")
        precondition(GroupHubStore(settings:defaults,bridge:bridge).current?.members.first(where: { $0.id == otherID })?.model == advertised.id)
        precondition(displayStore.current?.tasks.first?.leadSession == "native-old-lead")

        let beforeBody = GroupHubStore.BodyRecovery(taskID:task.id,sessionID:"different",message:"不应导入")
        precondition(displayStore.restoreTaskBodies([beforeBody]) == 0)
        let correctBody = GroupHubStore.BodyRecovery(taskID:task.id,sessionID:"native-old-lead",message:"已核验的历史任务正文")
        precondition(displayStore.restoreTaskBodies([correctBody]) == 1)
        precondition(displayStore.restoreTaskBodies([correctBody]) == 0)
        precondition(displayStore.current?.tasks.first?.userMessage == correctBody.message)
        try expectInvalid { try displayStore.submit(group:edited,input:"@未知成员 不能错发") }
        try expectInvalid { try displayStore.submit(group:edited,input:"@DSH 离线时不能转给默认对接人") }
        try expectInvalid { try displayStore.submit(group:edited,input:"@另一个本机 Agent") }
        precondition(displayStore.current?.tasks.count == 1)
        try displayStore.submit(group:edited,input:"本地占位")
        precondition(displayStore.current?.tasks.first?.ownerID == otherID)
        precondition(displayStore.current?.tasks.first?.direct == false)
        precondition(displayStore.current?.tasks.first?.userMessage == "本地占位")
        try expectInvalid { try displayStore.update(id:group.id,name:"不可改名",members:[],project:nil) }
        precondition(displayStore.current?.name == edited.name)
        displayStore.stop(group.id)
        let secondKey = key+"-direct"
        let secondDefaults = UserDefaults(suiteName:secondKey)!
        defer { secondDefaults.removePersistentDomain(forName:secondKey) }
        let directStore = GroupHubStore(settings:secondDefaults,bridge:bridge)
        try directStore.create(name:"单发测试",members:[legacyOwner.id,otherID],project:nil,defaultContactID:legacyOwner.id)
        let directGroup = directStore.current!
        try expectInvalid { try directStore.submit(group:directGroup,input:"默认对接人离线，不能自动换人") }
        try directStore.submit(group:directGroup,input:"@另一个本机 Agent：单发")
        precondition(directStore.current?.tasks.first?.ownerID == otherID)
        precondition(directStore.current?.tasks.first?.direct == true)
        precondition(directStore.current?.tasks.first?.userMessage == "@另一个本机 Agent：单发")
        let runningTask=directStore.current!.tasks.first!
        let unrelated=FlyTask(id:UUID(),title:"其他任务",requested:[])
        precondition(directStore.canStop(runningTask,in:directGroup))
        precondition(!directStore.canStop(unrelated,in:directGroup))
        directStore.stop(unrelated,in:directGroup)
        precondition(directStore.canStop(runningTask,in:directGroup))
        directStore.stop(runningTask,in:directGroup)
        // Render a separate read-only snapshot so pending smoke work is not shown.
        var previewGroup = restored
        previewGroup.tasks[0].userMessage = "请核对小游戏的发布流程，列出上线前要确认的事项。"
        let completed=previewGroup.tasks[0]
        var pending=FlyTask(id:UUID(),title:"任务 2",requested:[],leadName:"测试成员")
        pending.userMessage="检查新版本兼容性"
        pending.state = .blocked; pending.progress=25; pending.record(.blocked,"需要确认依赖")
        var active=FlyTask(id:UUID(),title:"任务 3",requested:[],leadName:"测试成员")
        active.userMessage="编写独立验收报告"; active.state = .working; active.progress=50
        active.record(.executing,"正在整理",progress:50)
        // Active state belongs to the pure snapshot, not the persisted fixture
        // (store initialization correctly interrupts saved in-flight work).
        var listFixture=previewGroup
        listFixture.tasks=[active,pending,completed]
        var nav=GroupTaskNavigation()
        precondition(nav.tasks(in:listFixture).count == 3 && !nav.showingTasks)
        nav.page = .list; nav.filter = .active
        precondition(nav.tasks(in:listFixture).map(\.id) == [active.id])
        nav.filter = .attention
        precondition(nav.tasks(in:listFixture).map(\.id) == [pending.id])
        nav.filter = .done
        precondition(nav.tasks(in:listFixture).map(\.id) == [completed.id])
        nav.page = .detail(pending.id)
        precondition(nav.selected(in:listFixture)?.userMessage == pending.userMessage)
        precondition(nav.selected(in:previewGroup)==nil)
        nav.page = .list; nav.filter = .all
        precondition(nav.tasks(in:listFixture).first?.id == active.id)
        previewGroup.tasks=[pending,completed]
        defaults.set(try JSONEncoder().encode([previewGroup]),forKey:"flybox-group-meta-v1")
        let previewStore = GroupHubStore(settings:defaults,bridge:bridge)
        previewStore.updateRoster(Agent.initial)
        // A fixture with an explicit safe checkpoint exposes the Continue
        // action without dispatching a real provider turn.
        let checkpoint=WorkflowJournal(bridge,taskID:pending.id)
        try checkpoint.create(WorkflowSnapshot(group:previewGroup,seed:pending,prompt:pending.userMessage!,grants:[:]))
        precondition(previewStore.canResume(pending))
        precondition(!previewStore.canResume(completed))
        precondition(!previewStore.canStop(pending,in:previewGroup))
        precondition(GeminiConnections.handoff(input:"  测试草稿  ",title:"交接") == "交接\n\n测试草稿")
        precondition(GeminiConnections.handoff(input:"   ",title:"不可交接空草稿") == nil)
        let gemini = BridgeRequest(id:UUID(),name:"Gemini CLI",adapter:"Gemini CLI ACP (official local runtime)",supportsProjects:false,version:1)
        try bridge.write(gemini,to:bridge.path("requests",gemini.id))
        try store.approve(gemini,target:Agent.initial[1].id)
        precondition(store.grants.contains { $0.agentId == GeminiConnections.cliID })
        precondition(!store.grants.contains { $0.agentId == GeminiConnections.desktopID })
        let cli = store.roster.first { $0.id == GeminiConnections.cliID }!
        let cliGroup = FlyGroup(id:UUID(),name:"仅平台成员",members:[desktop,cli],projectPath:nil)
        precondition(store.authorizedMembers(of:cliGroup).map(\.id) == [GeminiConnections.cliID], "authorized offline CLI still counts as a member")
        store.revoke(store.grants.first { $0.agentId == GeminiConnections.cliID }!)
        precondition(store.authorizedMembers(of:cliGroup).isEmpty, "revocation immediately removes live membership")
        try bridge.write(gemini,to:bridge.path("requests",gemini.id))
        try store.approve(gemini,target:"")

        let codex = BridgeRequest(id:UUID(),name:"ChatGPT",adapter:"ChatGPT 桌面版 Codex CLI（codex app-server）",supportsProjects:false,version:1)
        try bridge.write(codex,to:bridge.path("requests",codex.id))
        try store.approve(codex,target:"")
        precondition(store.grants.contains { $0.agentId == CodexPlatform.id })
        store.updateRoster([])
        precondition(store.roster.contains { $0.id == CodexPlatform.id })
        store.updateRoster(Agent.initial)
        do {
            try store.create(name:"不能绑定项目",members:[GeminiConnections.cliID],project:root.path)
            preconditionFailure("CLI must be rejected for a project-bound group")
        } catch {}
        let win=NSWindow(contentRect:NSRect(x:0,y:0,width:820,height:565),styleMask:[.titled],backing:.buffered,defer:false)
        let presentation=GroupPresentation()
        let view=NSHostingView(rootView:GroupDetailView(store:previewStore,onClose:{},onConnect:{}).environmentObject(presentation))
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView=view
        view.layoutSubtreeIfNeeded()
        precondition(view.bounds.width>=720 && store.current?.name=="本地界面测试")
        precondition(group.members.first(where: { $0.id == desktop.id }).map(store.connectionLabel)=="未配对")
        precondition(GroupHubStore(settings:defaults,bridge:bridge).groups.first?.id==store.current?.id)
        if let path=ProcessInfo.processInfo.environment["FLYBOX_GROUP_PREVIEW"],
           let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) {
            view.cacheDisplay(in:view.bounds,to:bitmap)
            try? bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path))
        }
        let before=try JSONEncoder().encode(previewStore.groups)
        presentation.taskNavigation[previewGroup.id]=GroupTaskNavigation(page:.list)
        view.layoutSubtreeIfNeeded()
        if let folder=ProcessInfo.processInfo.environment["FLYBOX_TASK_PREVIEW_DIR"],
           let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) {
            view.cacheDisplay(in:view.bounds,to:bitmap)
            try? bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:folder).appendingPathComponent("task-list.png"))
        }
        presentation.taskNavigation[previewGroup.id]=GroupTaskNavigation(page:.detail(pending.id))
        view.layoutSubtreeIfNeeded()
        if let folder=ProcessInfo.processInfo.environment["FLYBOX_TASK_PREVIEW_DIR"],
           let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) {
            view.cacheDisplay(in:view.bounds,to:bitmap)
            try? bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:folder).appendingPathComponent("task-detail.png"))
        }
        let after=try JSONEncoder().encode(previewStore.groups)
        let beforeObject=try JSONSerialization.jsonObject(with:before) as? NSArray
        let afterObject=try JSONSerialization.jsonObject(with:after) as? NSArray
        precondition(beforeObject == afterObject)
        precondition(previewStore.canEnd(pending,in:previewGroup))
        precondition(!previewStore.canEnd(completed,in:previewGroup))
        previewStore.stop(pending,in:previewGroup)
        let stopped=previewStore.current!.tasks.first(where:{$0.id==pending.id})!
        precondition(stopped.state == .stopped && stopped.userMessage==pending.userMessage)
        precondition(!previewStore.canEnd(stopped,in:previewGroup))
        precondition(previewStore.canResume(stopped))
        precondition(previewStore.current?.tasks.first(where:{$0.id==completed.id})?.state == .done)
        let reloaded=GroupHubStore(settings:defaults,bridge:bridge)
        precondition(reloaded.current?.tasks.first(where:{$0.id==pending.id})?.state == .stopped)
        precondition(GroupTaskNavigation.Filter.stopped.includes(stopped))
        print("PASS: rendered task controls, persisted historical stop, independent task safeguards, checkpoint continuation, history and pairing.")
    }

    static func realDSH() async throws {
        guard let file=ProcessInfo.processInfo.environment["FLYBOX_DSH_SMOKE_LOG"],let path=ProcessInfo.processInfo.environment["FLYBOX_DSH_SMOKE_PROJECT"] else {
            throw GroupFailure.invalid("Native DSH smoke requires a disposable local test host.")
        }
        let source=try String(contentsOfFile:file,encoding:.utf8)
        let rx=try NSRegularExpression(pattern:"https?://127\\.0\\.0\\.1:\\d+/\\?token=[^\\s\\x1b]+")
        guard let match=rx.firstMatch(in:source,range:NSRange(source.startIndex...,in:source)),let range=Range(match.range,in:source) else {
            throw GroupFailure.invalid("Temporary DSH Host did not announce an authorized link.")
        }
        let link=String(source[range])
        let client=try DSHGroupTransport(authenticationLink:link)
        try await client.connect(authenticationLink:link)
        let project=try GroupRules.project(path)
        let id=UUID().uuidString.lowercased()
        let a=try await client.createSession(project:project,preset:nil,key:"flybox-smoke-"+id+"-pm")
        let b=try await client.createSession(project:project,preset:nil,key:"flybox-smoke-"+id+"-member")
        let c=try await client.createSession(project:nil,preset:nil,key:"flybox-smoke-"+id+"-no-project")
        precondition(a.projectID != nil && a.projectID==b.projectID && a.id != b.id && c.projectID==nil)
        if let project {
            let adopted=try await client.rpc("workspace/create",args:["request":["path":project]])
            let workspace=adopted["workspace"] as? [String:Any]
            let ids=Set((workspace?["sessionIds"] as? [String]) ?? [])
            precondition(ids.contains(a.id) && ids.contains(b.id) && !ids.contains(c.id))
        }
        let state=try await client.rpc("session/state",args:["request":["sessionId":a.id]])
        guard let cursor=state["cursor"] as? Int else {throw GroupFailure.blocked("Native DSH did not return a session cursor.")}
        let wait=try await client.rpc("session/wait",args:["request":["sessionId":a.id,"afterSeq":cursor,"timeoutMs":700,"maxMessages":2]])
        precondition(wait["reason"] as? String=="idle")
        print("PASS: real authorized DSH Web Host, native workspace reuse, two distinct native sessions listed under that project, optional unbound session; no real prompt sent.")
    }
}
