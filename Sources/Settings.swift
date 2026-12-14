import AppKit
import SwiftUI

enum FlyBoxSettingsSection: String, CaseIterable, Identifiable {
    case agents = "桌面入口"
    case pairing = "平台接入"
    case system = "系统权限"
    var id: Self { self }
    var icon: String {
        switch self {
        case .agents: return "square.grid.2x2"
        case .pairing: return "link"
        case .system: return "lock.shield"
        }
    }
}

@MainActor final class FlyBoxSettingsState: ObservableObject {
    @Published var section: FlyBoxSettingsSection = .agents
    @Published var agents: [Agent] = []
    @Published var autoMinimize = true
    @Published var accessibilityGranted = false
}

struct FlyBoxSettingsView: View {
    @ObservedObject var state: FlyBoxSettingsState
    @ObservedObject var store: GroupHubStore
    let close: () -> Void
    let add: () -> Void
    let remove: (String) -> Void
    let move: (String, Int) -> Void
    let restore: () -> Void
    let toggleMinimize: () -> Void
    let openAccessibility: () -> Void
    let refresh: () -> Void
    @State private var removeTarget: Agent?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("设置", systemImage: "gearshape").font(.title2.bold())
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 25, height: 25)
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("关闭设置").accessibilityLabel("关闭设置")
            }.padding(.bottom, 12)
            HStack(spacing: 6) {
                ForEach(FlyBoxSettingsSection.allCases) { section in
                    let selected = section == state.section
                    Button { state.section = section } label: {
                        Label(section.rawValue, systemImage: section.icon)
                            .font(.system(size: 12, weight: selected ? .semibold : .regular))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .foregroundStyle(selected ? FlyBoxPanePalette.accent : Color.secondary)
                            .background(selected ? FlyBoxPanePalette.outgoing : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }.padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    switch state.section {
                    case .agents: entries
                    case .pairing: AgentPairingView(store: store)
                    case .system: permissions
                    }
                }.padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
            }.id(state.section)
        }.padding(16).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .background(FlyBoxPanePalette.surface)
            .environment(\.colorScheme, .light)
            .tint(FlyBoxPanePalette.accent)
            .onAppear(perform: refresh)
            .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in refresh() }
            .confirmationDialog("移除这个桌面入口？", isPresented: Binding(
                get: { removeTarget != nil }, set: { if !$0 { removeTarget = nil } }
            ), titleVisibility: .visible, presenting: removeTarget) { target in
                Button("移除 " + target.name, role: .destructive) { remove(target.id) }
                Button("取消", role: .cancel) {}
            } message: { _ in Text("不卸载 App，也不撤销平台配对。需要断开接单时，请到「平台接入」撤销。") }
    }

    private var entries: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("桌面切换入口").font(.headline)
                Spacer()
                Button("添加桌面 App…", action: add).disabled(state.agents.count >= 8)
            }
            Text("这些图标用于切换桌面 App。要让 Agent 接收群任务，请在「平台接入」里接入。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(state.agents.enumerated()), id: \.element.id) { index, agent in
                HStack(spacing: 9) {
                    if let url = agent.resolve() {
                        Image(nsImage: NSWorkspace.shared.icon(forFile:url.path))
                            .resizable().aspectRatio(contentMode: .fit).frame(width: 24, height: 24)
                    } else {
                        Image(systemName:"app.dashed").frame(width: 24, height: 24)
                    }
                    Text(agent.name).lineLimit(1)
                    Spacer()
                    Button { move(agent.id, -1) } label: { Image(systemName:"chevron.up").frame(width:20,height:24) }
                        .help("上移").accessibilityLabel("上移 " + agent.name).disabled(index == 0)
                    Button { move(agent.id, 1) } label: { Image(systemName:"chevron.down").frame(width:20,height:24) }
                        .help("下移").accessibilityLabel("下移 " + agent.name).disabled(index == state.agents.count - 1)
                    Button { removeTarget = agent } label: { Image(systemName:"minus.circle").frame(width:20,height:24) }
                        .help("移除入口").accessibilityLabel("移除 " + agent.name)
                }.buttonStyle(.plain).padding(.horizontal, 8).padding(.vertical, 5)
                    .background(FlyBoxPanePalette.incoming,in:RoundedRectangle(cornerRadius:7))
            }
            if state.agents.isEmpty { Text("还没有桌面切换入口").foregroundStyle(.secondary) }
            if Agent.initial.contains(where: { initial in !state.agents.contains(where: {$0.id == initial.id}) }) {
                Button("恢复默认入口", action: restore).disabled(state.agents.count >= 8)
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("切换时自动最小化其他 Agent", isOn: Binding(
                get: { state.autoMinimize }, set: { desired in if desired != state.autoMinimize { toggleMinimize() } }
            )).toggleStyle(.switch)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("macOS 辅助功能").font(.headline)
                    Label(state.accessibilityGranted ? "已授权" : "未授权",
                          systemImage: state.accessibilityGranted ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(state.accessibilityGranted ? "打开系统设置…" : "前往授权…", action: openAccessibility)
            }
            Text("此权限只用于跨 App 最小化和恢复窗口。没授权仍能切换。授权需要你在 macOS 系统设置里完成。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
