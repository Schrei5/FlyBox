import Foundation
import CryptoKit

// Only unfinished workflow checkpoints, kept in the already-private bridge directory.
struct WorkflowSnapshot: Codable {
    let group: FlyGroup
    let seed: FlyTask
    let prompt: String
    let grants: [String:UUID]
    var unavailable: [String]? = nil
    // A newly authorized follow-up in the same native session (not a replay).
    var continuationKey: String? = nil
}
private struct WorkflowStep: Codable {
    let signature: String
    var session: NativeSession?
    var output: String?
    var received: Bool { session != nil || output != nil }
}
@MainActor final class WorkflowJournal {
    private let bridge: FlyBoxBridge
    private let folder: URL
    private let fm = FileManager.default
    let taskID: UUID
    init(_ bridge: FlyBoxBridge, taskID: UUID) {
        self.bridge=bridge;self.taskID=taskID
        folder=bridge.root.appendingPathComponent("workflows",isDirectory:true).appendingPathComponent(taskID.uuidString.lowercased(),isDirectory:true)
    }
    private var metadata:URL {folder.appendingPathComponent("snapshot.json")}
    func create(_ snapshot:WorkflowSnapshot) throws {
        try bridge.privateDirectory(folder.deletingLastPathComponent())
        guard !fm.fileExists(atPath:folder.path) else {throw GroupFailure.invalid("任务检查点已存在。")}
        try bridge.privateDirectory(folder)
        try bridge.write(snapshot,to:metadata)
    }
    var snapshot:WorkflowSnapshot? {
        guard let info=try? folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
              info.isDirectory==true,info.isSymbolicLink != true,
              let s=bridge.read(WorkflowSnapshot.self,metadata),s.seed.id==taskID else {return nil}
        return s
    }
    var safeToResume:Bool {
        guard snapshot != nil,
              let files=try? fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil) else {return false}
        return files.filter { $0.pathExtension=="json" && $0.lastPathComponent != "snapshot.json" }.allSatisfy {
            bridge.read(WorkflowStep.self,$0)?.received == true
        }
    }
    var hasCheckpoint:Bool { snapshot != nil }
    func discard() {
        guard snapshot != nil else { return }
        try? fm.removeItem(at:folder)
    }
    private func digest(_ parts:[String]) -> String {
        let data=(try? JSONEncoder().encode(parts)) ?? Data()
        return SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
    }
    private func url(_ key:String) -> URL {folder.appendingPathComponent(digest([key])+".json")}
    private func begin(_ key:String,_ parts:[String]) throws -> (URL, WorkflowStep) {
        guard snapshot != nil else {throw GroupFailure.blocked("未找到有效的任务检查点，未发送。")}
        let file=url(key), sig=digest(parts)
        if fm.fileExists(atPath:file.path) {
            guard let record=bridge.read(WorkflowStep.self,file),record.signature==sig,record.received else {
                throw GroupFailure.uncertain("原生操作回执缺失或上下文改变；请核对原生会话，不会重发。")
            }
            return (file,record)
        }
        let step=WorkflowStep(signature:sig)
        // Write intent before interacting with the provider. A crash anytime after this is ambiguous.
        try bridge.write(step,to:file)
        return (file,step)
    }
    func session(_ provider:any GroupTransport, agentID:String, project:String?,preset:String?,model:String?,key:String) async throws -> NativeSession {
        let (file,start)=try begin(key,["session",agentID,project ?? "",preset ?? "",model ?? ""])
        if let session=start.session {return session}
        do {
            let result=try await provider.createSession(project:project,preset:preset,model:model,key:key)
            var next=start;next.session=result
            try bridge.write(next,to:file)
            return result
        } catch {
            if let failure=error as? GroupFailure, case .notSent = failure {bridge.remove(file)}
            throw error
        }
    }
    func turn(_ provider:any GroupTransport, agentID:String, session:String,text:String,key:String) async throws -> String {
        let (file,start)=try begin(key,["turn",agentID,session,text])
        if let output=start.output {return output}
        do {
            let result=try await provider.turn(session,text,key:key)
            // Retain only compact structured control replies, not raw agent chat.
            let data:Data
            if key.hasSuffix("-plan") {
                data=try GroupRules.stableData(GroupRules.parse(LeadPlan.self,result))
            } else if key.hasSuffix("-self") || key.contains("-member-turn-") {
                let r=try GroupRules.parse(WorkerReceipt.self,result)
                guard r.summary.utf8.count <= 1200,(r.handoff?.utf8.count ?? 0) <= 9000,
                      (r.artifacts?.count ?? 0) <= 12 else {throw GroupFailure.blocked("工作回执过大，未保存原文。")}
                data=try GroupRules.stableData(r)
            } else {
                let r=try GroupRules.parse(LeadReport.self,result)
                guard r.note.utf8.count <= 2000 else {throw GroupFailure.blocked("进度回执过大，未保存原文。")}
                data=try GroupRules.stableData(r)
            }
            guard let normalized=String(data:data,encoding:.utf8) else {throw GroupFailure.uncertain("回执无法编码，请核对原生会话。")}
            var next=start;next.output=normalized
            try bridge.write(next,to:file)
            return normalized
        } catch {
            if let failure=error as? GroupFailure, case .notSent = failure {bridge.remove(file)}
            throw error
        }
    }
}
@MainActor final class CheckpointTransport: GroupTransport {
    let journal:WorkflowJournal
    let agentID:String
    let provider:any GroupTransport
    init(_ journal:WorkflowJournal,_ id:String,_ provider:any GroupTransport) {
        self.journal=journal;agentID=id;self.provider=provider
    }
    func createSession(project:String?,preset:String?,model:String?,key:String) async throws -> NativeSession {
        try await journal.session(provider,agentID:agentID,project:project,preset:preset,model:model,key:key)
    }
    func turn(_ id:String,_ text:String,key:String) async throws -> String {
        try await journal.turn(provider,agentID:agentID,session:id,text:text,key:key)
    }
}
