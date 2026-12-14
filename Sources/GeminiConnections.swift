import AppKit
import SwiftUI

@MainActor enum GeminiConnections {
    static let desktopID = "com.google.GeminiMacOS"
    static let cliID = "local.flybox.gemini-cli"
    static var app: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: desktopID) }
    static func isCLI(_ request: BridgeRequest) -> Bool {
        request.name == "Gemini CLI" && request.adapter == "Gemini CLI ACP (official local runtime)"
    }
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
    static func command(_ mode: String) -> String? {
        guard ["login","serve"].contains(mode), let entry = Bundle.main.resourceURL?.appendingPathComponent("Integrations/gemini-cli/worker.py"),
              FileManager.default.isReadableFile(atPath: entry.path) else { return nil }
        return "/usr/bin/python3 -B " + quote(entry.path) + " " + mode
    }
    static func handoff(input: String, title: String) -> String? {
        let content = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, content.utf8.count <= 24_000 else { return nil }
        return label.isEmpty ? content : label + "\n\n" + content
    }
    @discardableResult static func copy(_ text: String) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(text, forType: .string)
    }
    static func openDesktop(copying text: String? = nil) async throws {
        guard let app else { throw GroupFailure.blocked("找不到 Gemini 桌面版。") }
        if let text, !copy(text) { throw GroupFailure.blocked("复制失败，原草稿仍在。") }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = true
        do { _ = try await NSWorkspace.shared.openApplication(at: app, configuration: options) }
        catch {
            throw GroupFailure.blocked(text == nil ? "未能打开 Gemini 桌面版。" : "任务已复制。请手动打开 Gemini 后粘贴。")
        }
    }
}

struct GeminiCLIConnectionCard: View {
    @ObservedObject var store: GroupHubStore
    @State private var copied = ""
    @State private var showCLI = false
    private var cliGrant: BridgeGrant? { store.grants.first { $0.agentId == GeminiConnections.cliID } }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Gemini CLI", systemImage: "terminal").font(.headline)
                Spacer()
                Text(cliGrant.map { store.ready.contains($0.agentId) ? "在线 · 自动接单" : "已授权 · 离线" } ?? "独立配对")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("独立接收不绑定项目的群任务。结果在 CLI 会话里，不会出现在 Gemini 桌面版。")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("查看授权步骤", isExpanded: $showCLI) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("将登录命令粘贴到终端，由你完成 Google 登录。退出 CLI 后，再运行启动命令，保持终端开启。出现短码后，在上方核对并允许接入。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    HStack { commandButton("复制登录命令", "login"); commandButton("复制启动命令", "serve") }
                    if GeminiConnections.command("serve") == nil {
                        Text("当前应用未包含 Gemini CLI 连接器。").font(.caption).foregroundStyle(.orange)
                    }
                }.padding(.top, 6)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(FlyBoxPanePalette.border).allowsHitTesting(false) }
    }
    private func commandButton(_ label: String, _ mode: String) -> some View {
        Button(copied == mode ? "已复制" : label) {
            if let script = GeminiConnections.command(mode), GeminiConnections.copy(script) { copied = mode }
        }.disabled(GeminiConnections.command(mode) == nil)
    }
}

@MainActor enum CodexPlatform {
    static let id = "com.openai.codex"
    static func matches(_ request: BridgeRequest) -> Bool {
        request.name == "ChatGPT" && request.adapter == "ChatGPT 桌面版 Codex CLI（codex app-server）" && !request.supportsProjects
    }
    static var setup: String? {
        guard let url=Bundle.main.resourceURL?.appendingPathComponent("Integrations/chatgpt-cli/worker.py"),
              FileManager.default.isReadableFile(atPath:url.path) else {return nil}
        return "/usr/bin/python3 -B " + GeminiConnections.quote(url.path) + " serve"
    }
}

struct CodexPlatformCard: View {
    @ObservedObject var store: GroupHubStore
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading,spacing: 6) {
            HStack {
                Label("Codex（ChatGPT Work）",systemImage:"terminal").font(.headline)
                Spacer()
                Text(store.ready.contains(CodexPlatform.id) ? "在线 · 自动接单" : "独立授权").font(.caption).foregroundStyle(.secondary)
            }
            Text("走 ChatGPT.app 内置的 Codex CLI，仅接无项目群的任务。这不是 ChatGPT 普通聊天。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            DisclosureGroup("查看授权步骤") {
                VStack(alignment:.leading,spacing:8) {
                    Text("先确认你已登录 ChatGPT 桌面版，再把启动命令粘贴到终端。保持终端开启，在上方核对配对短码。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Button(copied ? "已复制" : "复制启动命令") {
                        if let command = CodexPlatform.setup { copied = GeminiConnections.copy(command) }
                    }.disabled(CodexPlatform.setup == nil)
                }.padding(.top,6)
            }
        }.padding(10).frame(maxWidth:.infinity,alignment:.leading)
            .background(.white,in:RoundedRectangle(cornerRadius:8))
            .overlay { RoundedRectangle(cornerRadius:8).strokeBorder(FlyBoxPanePalette.border).allowsHitTesting(false) }
    }
}

struct GeminiHandoffSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var error = ""
    @State private var opening = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("交接给 Gemini 桌面版", systemImage: "macwindow").font(.title2.bold())
            Text("只复制下面的内容。打开 Gemini 后由你在 Gemini 新建会话后粘贴和发送；原群草稿会保留，不计作自动派单。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity,alignment: .leading).padding(10) }
                .frame(minHeight: 80,maxHeight: 145).background(.quaternary.opacity(0.3),in:RoundedRectangle(cornerRadius:8))
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("仅复制") {
                    if GeminiConnections.copy(text) { dismiss() }
                    else { error = "复制失败，草稿仍保留。" }
                }
                Button("复制并打开 Gemini") {
                    opening = true
                    Task { @MainActor in
                        defer { opening = false }
                        do { try await GeminiConnections.openDesktop(copying: text); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent).disabled(opening || GeminiConnections.app == nil)
            }
        }.padding(18).frame(width: 472)
    }
}
