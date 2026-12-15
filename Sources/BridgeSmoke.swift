import Foundation
@MainActor enum BridgeSmoke {
    static func check() async throws {
        let fm=FileManager.default
        let temp=fm.temporaryDirectory.appendingPathComponent("flybox-pair-smoke-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:temp,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:temp)}
        let projected=temp.appendingPathComponent("project",isDirectory:true)
        try fm.createDirectory(at:projected,withIntermediateDirectories:true)
        let root=temp.appendingPathComponent("bridge",isDirectory:true)
        let bridge=FlyBoxBridge(root:root)
        try bridge.prepare()
        let id=UUID()
        let process=Process()
        process.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        let bootstrap="""
        import sys,time
        from pathlib import Path
        sys.path.insert(0,sys.argv[1])
        from flybox_bridge import run
        def ensure(job):
          return dict(status="ok",sessionId="fixture-session",projectId="fixture-project",projectPath=job["projectPath"],model=job.get("model"))
        def turn(job):
          assert job["sessionId"]=="fixture-session" and job["text"]=="sandbox-only"
          return dict(status="ok",output="fixture-result")
        def turn_with_stop(job,stop):
          if job["text"]=="hold-for-stop":
            until=time.monotonic()+10
            while time.monotonic()<until:
              if stop(): return dict(status="stopped",sessionId=job["sessionId"],stopState="confirmed")
              time.sleep(.05)
            return dict(status="needs_user")
          return turn(job)
        raise SystemExit(run("Stub Native Agent","Test-only fixture",ensure,turn,turn_with_stop=turn_with_stop,worker_id=sys.argv[2],supports_projects=True,root=Path(sys.argv[3]),runtime="service",model_choices=[dict(id="fixture-model",label="Fixture Model")]))
        """
        guard let dir=Bundle.main.resourceURL?.appendingPathComponent("Integrations") else {throw GroupFailure.invalid("SDK not bundled")}
        process.arguments=["-c",bootstrap,dir.path,id.uuidString.lowercased(),root.path]
        var env=ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"]="1"
        process.environment=env
        process.standardOutput=FileHandle.nullDevice
        try process.run()
        defer {if process.isRunning {process.terminate()}}
        func wait(_ condition:()->Bool) async throws {
            for _ in 0..<50 {
                if condition() {return}
                try await Task.sleep(nanoseconds:100_000_000)
            }
            throw GroupFailure.stopped("Bridge fixture timed out")
        }
        try await wait{bridge.pending().contains(where:{$0.id==id})}
        precondition(bridge.grants().isEmpty)
        let pending=bridge.pending().first!
        let grant=try bridge.approve(pending,existing:"fixture-app")
        try await wait{bridge.connected(grant)}
        let connector=LocalGroupTransport(bridge,grant)
        let p=try GroupRules.project(projected.path)!
        let session=try await connector.createSession(project:p,preset:nil,model:"fixture-model",key:"create-once")
        let outcome=try await connector.turn(session.id,"sandbox-only",key:"message-once")
        precondition(session.projectID=="fixture-project" && outcome=="fixture-result")
        precondition(grant.runtime=="service" && bridge.modelChoices(for:grant).first?.id=="fixture-model")
        do {
            _=try await connector.turn(session.id,"sandbox-only",key:"message-once")
            preconditionFailure("Same key must not re-execute")
        } catch is GroupFailure {}
        precondition(bridge.files(bridge.lane(id).appendingPathComponent("in")).isEmpty && bridge.files(bridge.lane(id).appendingPathComponent("out")).isEmpty)
        precondition(bridge.supportsStop(grant))
        let active=Task { @MainActor in try await connector.turn(session.id,"hold-for-stop",key:"stop-once") }
        try await Task.sleep(nanoseconds:850_000_000)
        active.cancel()
        do {_=try await active.value;preconditionFailure("Expected native stop receipt")}
        catch let error as GroupFailure {
            guard case .nativeStop(let note)=error else {throw error}
            precondition(note.contains("已确认停止执行"))
        }
        precondition(bridge.files(bridge.lane(id).appendingPathComponent("cancel")).isEmpty)
        bridge.revoke(id)
        do {
            _ = try await connector.turn(session.id,"never-dispatched",key:"revoked")
            preconditionFailure("Revoked bridge accepted new work")
        } catch {precondition(bridge.grant(id)==nil)}
        print("PASS: Python worker requests pairing; no grant before approval; project and turn receipts; cleanup; revoked connection blocked.")
    }
}
