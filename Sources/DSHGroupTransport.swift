import Foundation

private final class DSHLocalDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {completionHandler(nil)}
}
@MainActor final class DSHGroupTransport: GroupTransport {
    private let base: URL
    private let session: URLSession
    private var cookies: [HTTPCookie] = []
    private var enveloped = true

    init(authenticationLink: String) throws {
        guard let c = URLComponents(string:authenticationLink.trimmingCharacters(in:.whitespacesAndNewlines)),
              let host=c.host?.lowercased(),["127.0.0.1","localhost","::1","[::1]"].contains(host),
              ["http","https"].contains(c.scheme?.lowercased() ?? ""),c.user==nil,c.password==nil,c.fragment==nil,
              c.path.isEmpty || c.path=="/",c.port != nil,c.queryItems?.contains(where:{$0.name=="token" && !($0.value ?? "").isEmpty})==true else {
            throw GroupFailure.invalid("请输入本机 dsh web 启动生成的完整登录链接；仅支持回环地址。")
        }
        var normalized=c;normalized.path="/";normalized.query=nil
        guard let b=normalized.url else {throw GroupFailure.invalid("DSH 地址格式不正确。")}
        base=b
        let config=URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false;config.urlCache=nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest=45;config.connectionProxyDictionary=[:]
        session=URLSession(configuration:config,delegate:DSHLocalDelegate(),delegateQueue:nil)
    }
    func connect(authenticationLink: String) async throws {
        guard let incoming=URLComponents(string:authenticationLink.trimmingCharacters(in:.whitespacesAndNewlines)),
              let token=incoming.queryItems?.first(where:{$0.name=="token"})?.value,!token.isEmpty else {throw GroupFailure.invalid("登录链接缺少令牌。")}
        var c=URLComponents(url:base.appendingPathComponent("connect"),resolvingAgainstBaseURL:false)!
        c.queryItems=[URLQueryItem(name:"token",value:token),URLQueryItem(name:"interactions",value:"none")]
        let (_,response)=try await transfer(URLRequest(url:c.url!))
        var headers=[String:String]()
        for (k,v) in response.allHeaderFields {if let k=k as? String,let v=v as? String {headers[k]=v}}
        cookies=HTTPCookie.cookies(withResponseHeaderFields:headers,for:base)
        guard (200...399).contains(response.statusCode),!cookies.isEmpty else {throw GroupFailure.blocked("DSH 登录未成功，请用本机 Web Host 最新链接。")}
        // Negotiate with a read only. Never retry a write with another envelope.
        do {
            let value=try await rpc("session/list",args:["_request":[:]])
            guard value["items"] is [[String:Any]] else {throw GroupFailure.blocked("DSH 回包不兼容。")}
        } catch {
            enveloped=false
            let value=try await rpc("session/list",args:["_request":[:]])
            guard value["items"] is [[String:Any]] else {throw GroupFailure.blocked("DSH 回包不兼容。")}
        }
    }
    func createSession(project: String?, preset: String?, model: String? = nil, key: String) async throws -> NativeSession {
        guard model == nil else { throw GroupFailure.blocked("此 DSH 连接未验证自选模型。") }
        var workspace:String?
        if let project {
            let result=try await rpc("workspace/create",args:["request":["path":project]])
            guard let value=result["workspace"] as? [String:Any],let id=value["workspaceId"] as? String,
                  let path=value["path"] as? String,URL(fileURLWithPath:path).standardizedFileURL.resolvingSymlinksInPath().path==project else {
                throw GroupFailure.blocked("DSH 无法确认原生项目绑定；没有创建会话。")
            }
            workspace=id
        }
        var body=["sessionId":"session-"+key]
        if let preset,!preset.isEmpty {body["agentPreset"]=preset}
        if let workspace {body["workspaceId"]=workspace}
        let output=try await rpc("session/create",args:["request":body])
        guard let id=output["sessionId"] as? String,!id.isEmpty else {throw GroupFailure.blocked("DSH 没有确认原生会话。")}
        return NativeSession(id:id,projectID:workspace)
    }
    func turn(_ id: String, _ text: String, key: String) async throws -> String {
        let state=try await rpc("session/state",args:["request":["sessionId":id]])
        guard let cursor=state["cursor"] as? Int else {throw GroupFailure.blocked("DSH 未返回会话游标。")}
        if state["running"] as? Bool == true {throw GroupFailure.blocked("该会话已有任务在运行，没有追加。")}
        let accepted=try await rpc("session/prompt",args:["request":["requestId":key,"sessionId":id,"mode":"queue","content":[["type":"text","text":text]]]])
        guard accepted["accepted"] as? Bool == true else {throw GroupFailure.blocked("DSH 未确认接收任务。")}
        let limit=Date().addingTimeInterval(360)
        while Date()<limit {
            try Task.checkCancellation()
            let reply=try await rpc("session/wait",args:["request":["sessionId":id,"timeoutMs":20_000,"afterSeq":cursor,"maxMessages":6]])
            let reason=reply["reason"] as? String
            if reason=="input-required" {throw GroupFailure.blocked("DSH 等待用户答复或批准，请到原生会话处理。")}
            if reason=="idle",let output=reply["output"] as? [String:Any],let records=output["records"] as? [[String:Any]] {
                for rec in records {
                    let event=(rec["event"] as? [String:Any]) ?? rec
                    guard event["type"] as? String == "assistant/message", let data=event["data"] as? [String:Any] else {continue}
                    if let value=Self.plainText(data["message"] ?? data),!value.isEmpty {return value}
                }
            }
            try await Task.sleep(nanoseconds:800_000_000)
        }
        throw GroupFailure.stopped("等待 DSH 结果超时，没有自动重发；请核对原生会话。")
    }
    static func plainText(_ raw: Any?) -> String? {
        if let arr=raw as? [Any] {
            let s=arr.compactMap{plainText($0)}.joined()
            return s.isEmpty ? nil:s
        }
        guard let value=raw as? [String:Any] else {return nil}
        if value["type"] as? String=="text",let s=value["text"] as? String {return s}
        for k in ["content","message","blocks","data"] {if let s=plainText(value[k]),!s.isEmpty {return s}}
        return nil
    }
    private func transfer(_ req:URLRequest) async throws -> (Data,HTTPURLResponse) {
        do {
            let (data, response)=try await session.data(for:req)
            guard let http=response as? HTTPURLResponse,data.count<8_000_000 else {throw GroupFailure.blocked("DSH 响应无效或过大。")}
            return (data,http)
        } catch is CancellationError {throw CancellationError()}
        catch let error as GroupFailure {throw error}
        catch {throw GroupFailure.blocked("无法连到本机 DSH Web Host；没有自动重发。")}
    }
    func rpc(_ method:String,args:[String:Any]) async throws -> [String:Any] {
        var req=URLRequest(url:base.appendingPathComponent("api").appendingPathComponent(method))
        req.httpMethod="POST";req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        HTTPCookie.requestHeaderFields(with:cookies).forEach{req.setValue($0.value,forHTTPHeaderField:$0.key)}
        let payload=["args":args]
        let body:[String:Any]=enveloped ? ["type":"client-request","rpcId":UUID().uuidString,"method":method,"payload":payload]:payload
        req.httpBody=try JSONSerialization.data(withJSONObject:body)
        let (data,http)=try await transfer(req)
        guard http.statusCode==200,let envelope=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else {throw GroupFailure.blocked("DSH 接口未确认 \(method)（HTTP \(http.statusCode)）。")}
        if let error=(envelope["error"] as? [String:Any]) ?? ((envelope["payload"] as? [String:Any])?["error"] as? [String:Any]) {
            let code=((error["code"] as? String) ?? "").filter{$0.isASCII && ($0.isLetter || $0.isNumber || "/-_. ".contains($0))}
            throw GroupFailure.blocked("DSH 拒绝 \(method)（\(String(code.prefix(80)))）。请检查原生会话。")
        }
        for k in ["result","value","data","payload"] {
            if let value=envelope[k] as? [String:Any] {return (value["result"] as? [String:Any]) ?? (value["value"] as? [String:Any]) ?? (value["data"] as? [String:Any]) ?? value}
        }
        return envelope
    }
}
