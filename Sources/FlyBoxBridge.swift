import Foundation

struct BridgeRequest: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let adapter: String
    let supportsProjects: Bool
    let version: Int
    var runtime: String? = nil // desktop, cli, service; informational and optional for v1 workers.
}
struct BridgeGrant: Codable, Identifiable, Equatable {
    let id: UUID
    let agentId: String
    let name: String
    let supportsProjects: Bool
    let version: Int
    var runtime: String? = nil
    var adapter: String? = nil
}
struct PlatformModelChoice: Codable, Identifiable, Equatable {
    let id: String
    let label: String
}
private struct BridgePulse: Codable {
    let id: UUID
    let version: Int
    var backend: String?
    var modelChoices: [PlatformModelChoice]?
    var runtime: String?
    var stopCommands: Bool?
}
struct BridgeJob: Codable, Identifiable {
    let id: UUID
    let version: Int
    let operation: String
    let key: String
    var projectPath: String? = nil
    var preset: String? = nil
    var model: String? = nil
    var sessionId: String? = nil
    var text: String? = nil
    var expiresAt: Double
}
struct BridgeReply: Codable {
    let id: UUID
    let version: Int
    let status: String
    var sessionId: String? = nil
    var projectId: String? = nil
    var projectPath: String? = nil
    var output: String? = nil
    var model: String? = nil
    var key: String? = nil
    var stopState: String? = nil
}
struct BridgeStop: Codable {
    let id: UUID
    let version: Int
    let key: String
    let sessionId: String
    let expiresAt: Double
}
@MainActor final class FlyBoxBridge {
    static let directoryPath = "Library/Application Support/FlyBox/Bridge/v1"
    let root: URL
    private let fm=FileManager.default
    init(root:URL?=nil) {
        self.root=(root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(Self.directoryPath)).standardizedFileURL
    }
    static func filename(_ id:UUID) -> String { id.uuidString.lowercased()+".json" }
    func path(_ name:String,_ id:UUID) -> URL {root.appendingPathComponent(name,isDirectory:true).appendingPathComponent(Self.filename(id))}
    func lane(_ id:UUID) -> URL {root.appendingPathComponent("agents",isDirectory:true).appendingPathComponent(id.uuidString.lowercased(),isDirectory:true)}
    func prepare() throws {
        for dir in [root,root.appendingPathComponent("requests"),root.appendingPathComponent("grants"),root.appendingPathComponent("agents")] {
            try privateDirectory(dir)
        }
        clearExpiredTransport()
    }
    func privateDirectory(_ url:URL) throws {
        if !fm.fileExists(atPath:url.path) {try fm.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])}
        let meta=try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard meta.isDirectory==true,meta.isSymbolicLink != true else {throw GroupFailure.invalid("FlyBox 接入目录无效。")}
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:url.path)
    }
    func files(_ folder:URL) -> [URL] {
        let items=(try? fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles])) ?? []
        return Array(items.lazy.filter{$0.pathExtension=="json"}.prefix(128))
    }
    func read<T:Decodable>(_ type:T.Type,_ url:URL,max:Int=130_000) -> T? {
        guard let meta=try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
              meta.isRegularFile==true,meta.isSymbolicLink != true,let size=meta.fileSize,size<=max,let data=try? Data(contentsOf:url) else {return nil}
        return try? JSONDecoder().decode(type,from:data)
    }
    func write<T:Encodable>(_ value:T,to url:URL) throws {
        let data=try JSONEncoder().encode(value)
        guard data.count<=130_000 else {throw GroupFailure.invalid("本机接入消息过大。")}
        try data.write(to:url,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    func remove(_ url:URL) {try? fm.removeItem(at:url)}
    func pending() -> [BridgeRequest] {
        files(root.appendingPathComponent("requests")).compactMap { file in
            guard let r=read(BridgeRequest.self,file,max:6000),file.lastPathComponent==Self.filename(r.id),
                  r.version==1,!r.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,r.name.count<=48,
                  r.adapter.count<=96,!r.adapter.isEmpty, (r.runtime == nil || ["desktop","cli","service"].contains(r.runtime!)), grant(r.id)==nil,
                  let date=try? file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate,
                  abs(Date().timeIntervalSince(date))<=900 else {return nil}
            return r
        }.sorted{$0.name.localizedStandardCompare($1.name) == .orderedAscending}
    }
    func grant(_ id:UUID) -> BridgeGrant? {
        guard let g=read(BridgeGrant.self,path("grants",id),max:6000),g.id==id,g.version==1 else {return nil}
        return g
    }
    func grants() -> [BridgeGrant] {
        files(root.appendingPathComponent("grants")).compactMap {
            guard let id=UUID(uuidString:$0.deletingPathExtension().lastPathComponent) else {return nil}
            return grant(id)
        }.sorted{$0.name.localizedStandardCompare($1.name) == .orderedAscending}
    }
    func approve(_ request:BridgeRequest, existing:String?) throws -> BridgeGrant {
        try prepare()
        guard pending().contains(request) else {throw GroupFailure.blocked("请求已失效，请让 Agent 重新发起。")}
        guard grants().count<12 else {throw GroupFailure.invalid("授权连接已达到上限。")}
        let id=existing ?? "bridge-"+request.id.uuidString.lowercased()
        guard !grants().contains(where:{$0.agentId==id}) else {throw GroupFailure.invalid("该 Agent 已有授权；先撤销旧连接。")}
        let folder=lane(request.id)
        for d in [folder,folder.appendingPathComponent("in"),folder.appendingPathComponent("out")] {try privateDirectory(d)}
        let next=BridgeGrant(id:request.id,agentId:id,name:request.name,supportsProjects:request.supportsProjects,version:1,runtime:request.runtime,adapter:request.adapter)
        try write(next,to:path("grants",request.id))
        remove(path("requests",request.id))
        return next
    }
    private func pulse(for grant: BridgeGrant) -> BridgePulse? {
        let file = lane(grant.id).appendingPathComponent("heartbeat.json")
        guard let payload=read(BridgePulse.self,file,max:48_000),payload.id==grant.id,payload.version==1,
              grant.agentId != "com.deepseek.dsh" || payload.backend == "dsh-desktop",
              let date=try? file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate,
              abs(Date().timeIntervalSince(date)) < 20 else { return nil }
        return payload
    }
    func connected(_ grant:BridgeGrant) -> Bool { pulse(for:grant) != nil }
    func runtimeLabel(for grant:BridgeGrant) -> String {
        let mode = grant.runtime ?? (grant.agentId == "com.deepseek.dsh" ? "desktop" :
                   ["com.openai.codex","local.flybox.gemini-cli"].contains(grant.agentId) ? "cli" : "service")
        switch mode {case "desktop": return "原生桌面";case "cli": return "CLI"; default: return "本机连接端"}
    }
    func modelChoices(for grant: BridgeGrant) -> [PlatformModelChoice] {
        guard let choices = pulse(for:grant)?.modelChoices else { return [] }
        var known = Set<String>()
        return choices.prefix(128).filter {
            !$0.id.isEmpty && $0.id.utf8.count <= 220 && !$0.id.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } &&
            !$0.label.isEmpty && $0.label.count <= 100 && known.insert($0.id).inserted
        }
    }
    func revoke(_ id:UUID) {
        remove(path("grants",id))
        for name in ["in","out","cancel"] {
            files(lane(id).appendingPathComponent(name)).forEach(remove)
        }
        remove(lane(id).appendingPathComponent("heartbeat.json"))
    }
    private func clearExpiredTransport() {
        let now=Date().timeIntervalSince1970
        for g in grants() {
            for f in files(lane(g.id).appendingPathComponent("in")) {
                if let q=read(BridgeJob.self,f),q.expiresAt<now {remove(f)}
            }
            for f in files(lane(g.id).appendingPathComponent("cancel")) {
                if let q=read(BridgeStop.self,f),q.expiresAt<now {remove(f)}
            }
            for f in files(lane(g.id).appendingPathComponent("out")) {
                if let then=try? f.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(then)>420 {remove(f)}
            }
        }
    }
    func supportsStop(_ grant:BridgeGrant) -> Bool { pulse(for:grant)?.stopCommands == true }
    private func requestStop(_ grant:BridgeGrant, job:BridgeJob, output:URL) async -> String {
        let name=GroupHubStore.displayAgent(grant.name,id:grant.agentId)
        guard job.operation=="turn",let sid=job.sessionId else {return "已停止调度；未继续提交原生任务。"}
        guard self.grant(grant.id)?.agentId==grant.agentId,connected(grant),supportsStop(grant) else {
            return "已停止 FlyBox 调度；"+name+" 连接端未在线或未支持停止指令，原生停止未确认。"
        }
        func result(_ reply:BridgeReply) -> String {
            switch reply.stopState {
            case "confirmed": return name+" 已确认停止执行；后续调度已停止。"
            case "not_sent": return "任务尚未提交原生 Agent，已停止。"
            case "already_finished": return name+" 本轮已结束；未继续后续调度。"
            case "requested": return "停止指令已被 "+name+" 接收，尚未确认执行结束；后续调度已停止。"
            default:
                if reply.status=="ok" {return name+" 本轮已返回；已停止后续调度。"}
                return "已请求 "+name+" 停止，但未确认原生执行结束；后续调度已停止。"
            }
        }
        func matching() -> BridgeReply? {
            guard let reply=read(BridgeReply.self,output),reply.id==job.id,reply.version==1,
                  reply.key==job.key,reply.sessionId==nil || reply.sessionId==sid else {return nil}
            return reply
        }
        if let existing=matching() {return result(existing)}
        let dir=lane(grant.id).appendingPathComponent("cancel",isDirectory:true)
        let request=dir.appendingPathComponent(Self.filename(job.id))
        let expiry=min(job.expiresAt,Date().timeIntervalSince1970+12)
        guard expiry>Date().timeIntervalSince1970 else {return "原生请求已到期；未确认是否停止。"}
        do {
            try privateDirectory(dir)
            try write(BridgeStop(id:job.id,version:1,key:job.key,sessionId:sid,expiresAt:expiry),to:request)
        } catch {return "停止指令写入失败；未确认原生停止。"}
        defer {remove(request)}
        while Date().timeIntervalSince1970<expiry {
            if let reply=matching() {return result(reply)}
            if self.grant(grant.id)?.agentId != grant.agentId {break}
            try? await Task.sleep(nanoseconds:150_000_000)
        }
        return "停止指令已发送给 "+name+"，但未收到确认；已停止 FlyBox 后续调度。"
    }
    func call(_ grant:BridgeGrant, job:BridgeJob) async throws -> BridgeReply {
        let folder=lane(grant.id)
        let input=folder.appendingPathComponent("in").appendingPathComponent(Self.filename(job.id))
        let output=folder.appendingPathComponent("out").appendingPathComponent(Self.filename(job.id))
        try Task.checkCancellation()
        guard self.grant(grant.id)?.agentId==grant.agentId,connected(grant) else {throw GroupFailure.notSent("本机 Agent 未在线或授权已撤销；没有发送。")}
        try write(job,to:input)
        defer {remove(input);remove(output)}
        do {
            while Date().timeIntervalSince1970<job.expiresAt {
                try Task.checkCancellation()
                guard self.grant(grant.id)?.agentId==grant.agentId else {throw GroupFailure.blocked("本机 Agent 授权已撤销；不会重发。")}
                if let reply=read(BridgeReply.self,output),reply.id==job.id,reply.version==1,reply.key == nil || reply.key == job.key {
                    switch reply.status {
                    case "ok":return reply
                    case "needs_user":throw GroupFailure.uncertain("Agent 需要用户确认；请在原生会话处理，FlyBox 不会重发。")
                    case "unsupported":throw GroupFailure.blocked("该 Agent 不提供此原生操作，未伪造会话。")
                    default:throw GroupFailure.uncertain("Agent 未确认原生操作完成，请核对原生会话。")
                    }
                }
                try await Task.sleep(nanoseconds:150_000_000)
            }
            throw GroupFailure.uncertain("等待本机 Agent 响应超时；没有重发。")
        } catch is CancellationError {
            // The cancelled orchestration cannot wait on Task.sleep itself.
            // An independent short control call sends the precisely matched stop request,
            // waits for a native receipt and leaves no long-lived command.
            let control=Task { @MainActor in await self.requestStop(grant,job:job,output:output) }
            let note=await control.value
            throw GroupFailure.nativeStop(note)
        }
    }
}

@MainActor final class LocalGroupTransport: GroupTransport {
    let bridge:FlyBoxBridge
    let grant:BridgeGrant
    init(_ bridge:FlyBoxBridge,_ grant:BridgeGrant) {self.bridge=bridge;self.grant=grant}
    func createSession(project:String?,preset:String?,model:String? = nil,key:String) async throws -> NativeSession {
        guard project==nil || grant.supportsProjects else {throw GroupFailure.notSent("该 Agent 未支持原生项目绑定，未创建会话。")}
        if let model, !bridge.modelChoices(for:grant).contains(where: { $0.id == model }) {
            throw GroupFailure.notSent("所选模型不在此平台当前可用列表，未发送任务。")
        }
        let result=try await bridge.call(grant,job:BridgeJob(id:UUID(),version:1,operation:"ensure_session",key:key,projectPath:project,preset:preset,model:model,expiresAt:Date().timeIntervalSince1970+90))
        if let model, result.model != model {
            throw GroupFailure.blocked("平台没确认所选模型，未使用默认模型继续派单。")
        }
        guard let id=result.sessionId, !id.isEmpty,id.count<=512 else {throw GroupFailure.blocked("Agent 未返回原生会话 ID。")}
        if let project {
            guard result.projectPath==project,let p=result.projectId,!p.isEmpty,p.count<=512,
                  grant.agentId != "com.deepseek.dsh" || (!p.hasPrefix("/") && p != project) else {
                throw GroupFailure.blocked("没有核验到同一项目的原生绑定；未发送任务。")
            }
        }
        return NativeSession(id:id,projectID:result.projectId)
    }
    func turn(_ id:String,_ text:String,key:String) async throws -> String {
        let result=try await bridge.call(grant,job:BridgeJob(id:UUID(),version:1,operation:"turn",key:key,sessionId:id,text:text,expiresAt:Date().timeIntervalSince1970+360))
        guard (result.sessionId == nil || result.sessionId == id),let output=result.output,!output.isEmpty,output.utf8.count<=48_000 else {throw GroupFailure.blocked("Agent 未返回本轮可核验的输出。")}
        return output
    }
}
