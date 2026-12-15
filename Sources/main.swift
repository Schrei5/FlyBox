import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct Agent: Codable, Equatable {
    let id: String
    let name: String
    var hint: String? = nil

    static let dshID = "com.deepseek.dsh"
    static let dshName = "DeepSeek Harness"

    static let chatGPT = Agent(id: "com.openai.codex", name: "ChatGPT", hint: "/Applications/ChatGPT.app")
    static let initial = [
        Agent(id: dshID, name: dshName),
        Agent(id: "com.google.GeminiMacOS", name: "Gemini"),
        chatGPT
    ]

    func resolve(_ workspace: NSWorkspace = .shared) -> URL? {
        if let hint {
            let url = URL(fileURLWithPath: hint, isDirectory: true)
            if url.pathExtension.lowercased() == "app", Bundle(url: url)?.bundleIdentifier == id {
                return url
            }
        }
        return workspace.urlForApplication(withBundleIdentifier: id)
    }
}

@MainActor
final class Switcher: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static var uiSmoke: Bool { CommandLine.arguments.contains("--ui-smoke") }
    private let store: UserDefaults = {
        if uiSmoke { return UserDefaults(suiteName: "local.agentconsole.ui-smoke")! }
        return .standard
    }()
    private let workspace = NSWorkspace.shared
    private var agents = Agent.initial
    private var statusItem: NSStatusItem?
    private var panel: NSPanel?
    private var focusCheck: Task<Void, Never>?
    private var focusWatchdog: Timer?
    private var recentExternalPID: pid_t?
    private var showsGroupDetail = false
    private var showsSettings = false
    private let settingsState = FlyBoxSettingsState()
    private weak var settingsButton: NSButton?
    private weak var settingsView: NSView?
    private let groupPresentation = GroupPresentation()
    private weak var groupSidebar: NSView?
    private weak var groupDetail: NSView?
    private var groupCountObservation: AnyCancellable?
    private lazy var groupStore = GroupHubStore(settings:store, bridge: Self.uiSmoke
        ? FlyBoxBridge(root: FileManager.default.temporaryDirectory.appendingPathComponent("flybox-panel-smoke-"+UUID().uuidString))
        : nil)
    private weak var floatingIcon: FloatingIcon?
    private weak var headerIcon: NSButton?
    private var wholePanelCompact: Bool {
        if let value = store.object(forKey: "whole-panel-compact") as? Bool { return value }
        return store.object(forKey: "show-panel") as? Bool == false
    }
    private var rows = [String: AgentButton]()
    private var avatars = [String: NSButton]()
    private var statusLabel: NSTextField?
    private var notifications = [NSObjectProtocol]()
    private var switching = false
    private var smokeLastAgent: String?
    private let windowControl = WindowControl()
    private weak var listView: NSStackView?
    private var insertion: Int? = nil
    private var draggingID: String? = nil
    private var agentsCollapsed: Bool { store.object(forKey: "agents-collapsed") as? Bool ?? true }
    private var minimizeOthers: Bool { store.object(forKey: "minimize-others") as? Bool ?? true }
    private static let tint = FlyBoxBrand.blue

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let data = store.data(forKey: "agent-list"),
           let saved = try? JSONDecoder().decode([Agent].self, from: data) {
            agents = saved.map {
                $0.id == Agent.dshID ? Agent(id: $0.id, name: Agent.dshName, hint: $0.hint) : $0
            }
        }
        // Existing installs get the new entry once; preserve ordering and intentionally removed entries.
        if !store.bool(forKey: "added-chatgpt-default-v2") {
            if !agents.contains(where: { $0.id == Agent.chatGPT.id }) {
                agents.append(Agent.chatGPT)
                if let data = try? JSONEncoder().encode(agents) { store.set(data, forKey: "agent-list") }
            }
            store.set(true, forKey: "added-chatgpt-default-v2")
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = FlyBoxBrand.menuIcon()
        item.button?.image?.isTemplate = true
        item.button?.toolTip = FlyBoxBrand.name
        statusItem = item
        if Self.uiSmoke {
            store.set(false, forKey: "agents-collapsed")
            store.set(false, forKey: "whole-panel-compact")
        }
        groupStore.updateRoster(agents)
        groupCountObservation = groupStore.$groups.map(\.count).removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async {
                // Creation happens inside an attached sheet. Resize the window, not the view hosting that sheet.
                self?.resizePanel()
            }
        }
        rebuildPanel()
        rebuildMenu()
        for event in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            let token = workspace.notificationCenter.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                let activatedPID: pid_t? = note.name == NSWorkspace.didActivateApplicationNotification
                    ? (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier : nil
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshIndicators()
                    if let activatedPID, activatedPID != ProcessInfo.processInfo.processIdentifier {
                        self.scheduleFocusCheck(externalPID: activatedPID)
                    }
                }
            }
            notifications.append(token)
        }
        refreshIndicators()
        if !Self.uiSmoke {
            panel?.orderFrontRegardless()
            // Recover a covered workspace even when AppKit misses an activation
            // notification (for example clicking the already-frontmost app).
            focusWatchdog=Timer.scheduledTimer(withTimeInterval:0.8,repeats:true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.displayingRightPane, !NSApp.isActive,
                          self.focusCheck == nil else {return}
                    self.scheduleFocusCheck()
                }
            }
        }
        if Self.uiSmoke { verifyPanelAndDrop() }
        if let i = CommandLine.arguments.firstIndex(of:"--restore-task-bodies"),
           CommandLine.arguments.indices.contains(i+1) {
            let file = URL(fileURLWithPath:CommandLine.arguments[i+1])
            if let info = try? file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),
               info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? Int.max) <= 2_000_000,
               let payload = try? Data(contentsOf:file),
               let items = try? JSONDecoder().decode([GroupHubStore.BodyRecovery].self,from:payload) {
                groupStore.restoreTaskBodies(items)
            }
        }
        if CommandLine.arguments.contains("--open-groups") { openGroups() }
        if CommandLine.arguments.contains("--open-settings") {
            openSettings(CommandLine.arguments.contains("--pairing") ? .pairing : .agents)
        }
        if let i=CommandLine.arguments.firstIndex(of:"--report-task-actions"),CommandLine.arguments.indices.contains(i+1) {
            groupStore.refreshConnections()
            let counts=groupStore.groups.flatMap { group in group.tasks.map { task in
                (task.state != .done && !task.state.active, groupStore.canEnd(task,in:group),
                 groupStore.canResume(task),groupStore.canContinueNative(task,in:group))
            }}
            let text="Tasks: \(counts.count); continue entries: \(counts.filter{$0.0}.count); stoppable: \(counts.filter{$0.1}.count); checkpoints: \(counts.filter{$0.2}.count); verified native continuations: \(counts.filter{$0.3}.count)\n"
            try? text.write(to:URL(fileURLWithPath:CommandLine.arguments[i+1]),atomically:true,encoding:.utf8)
        }
        if let i=CommandLine.arguments.firstIndex(of:"--report-window-permission"),CommandLine.arguments.indices.contains(i+1) {
            let text="macOS Accessibility: "+(WindowControl.trusted ? "granted\n" : "not granted\n")
            try? text.write(to:URL(fileURLWithPath:CommandLine.arguments[i+1]),atomically:true,encoding:.utf8)
        }
    }

    private func verifyPanelAndDrop() {
        panel?.contentView?.layoutSubtreeIfNeeded()
        precondition(panel?.title == FlyBoxBrand.name)
        func require(_ value: @autoclosure () -> Bool, _ message: String) {
            if !value() { fputs("FAIL: "+message+"\n", stderr); exit(1) }
        }
        let initial = agents
        let first = initial[0].id
        let last = initial[initial.count - 1].id
        guard let source = rows[first], let target = rows[last] else { preconditionFailure("Missing rows") }
        fputs("Expanded layout: \(source.bounds.width)x\(source.bounds.height)\n", stderr)
        require(source.bounds.width > 170 && source.bounds.height >= 39, "row size")
        for row in rows.values { require(abs(row.bounds.width - source.bounds.width) <= 1, "row widths") }
        let begin = source.convert(NSPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil)
        let end = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
        source.onDrag?(first, begin, .begin)
        source.onDrag?(first, end, .move)
        source.onDrag?(first, end, .end)
        require(agents.last?.id == first, "drag target order")
        let snapshot = try? JSONDecoder().decode([Agent].self, from: store.data(forKey: "agent-list") ?? Data())
        require(snapshot == agents, "stored order")
        require(statusItem?.menu?.items.first?.title == agents.first?.name, "menu order")
        let expandedHeight = panel?.frame.height ?? 0
        func render(_ name: String) {
            if let folder = ProcessInfo.processInfo.environment["FLYBOX_PREVIEW_DIR"], let content = panel?.contentView {
                content.layoutSubtreeIfNeeded()
                if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: bitmap)
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
                }
            }
        }
        render("panel-expanded.png")
        toggleAgentList()
        require(agentsCollapsed, "collapsed flag")
        require((panel?.frame.height ?? 0) < expandedHeight, "collapsed height")
        require(store.bool(forKey: "agents-collapsed"), "stored collapsed")
        render("panel-collapsed.png")
        // Test five shortcuts and overflow with extra isolated fixtures; no actual apps are opened.
        let reordered = agents
        let extras = (1...max(1,6-reordered.count)).map {
            Agent(id:"local.flybox.smoke.\($0)",name:"测试 Agent \($0)")
        }
        agents = Array((reordered+extras).prefix(6))
        rebuildPanel()
        panel?.contentView?.layoutSubtreeIfNeeded()
        require(avatars.count == 5, "five Agent avatars in collapsed row")
        let visible = agents.prefix(5).compactMap { avatars[$0.id] }
        require(visible.count == 5, "first five agents in saved order")
        for (index, button) in visible.enumerated() {
            require(button.tag == index && button.bounds.width >= 24, "shortcut index and click target")
            let rect = button.convert(button.bounds,to:panel?.contentView)
            require(panel?.contentView?.bounds.contains(rect) == true, "five shortcuts inside sidebar")
            if index > 0 {
                let prior = visible[index-1].convert(visible[index-1].bounds,to:panel?.contentView)
                require(rect.minX >= prior.maxX && abs(rect.midY-prior.midY) < 2, "five distinct same-row shortcuts")
            }
            button.performClick(nil)
            require(smokeLastAgent == agents[index].id, "all five switch via real button action")
        }
        if let more = visible.last?.superview?.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.title == "+1" }) {
            let rect = more.convert(more.bounds,to:panel?.contentView)
            require(panel?.contentView?.bounds.contains(rect) == true, "overflow inside sidebar")
            render("panel-five-plus.png")
            more.performClick(nil)
            require(!agentsCollapsed && rows.count == 6, "overflow expands all entries")
        } else { require(false, "sixth Agent reachable through overflow") }
        agents = Array(agents.prefix(5))
        toggleAgentList()
        panel?.contentView?.layoutSubtreeIfNeeded()
        require(avatars.count == 5 && agentsCollapsed, "exactly five avatars without overflow")
        render("panel-five.png")
        agents = reordered
        rebuildPanel()
        panel?.contentView?.layoutSubtreeIfNeeded()
        let beforeCompact = panel?.frame ?? .zero
        require(headerIcon != nil && headerIcon?.imagePosition == .imageLeading &&
                headerIcon?.attributedTitle.string == FlyBoxBrand.name, "logo and name share one button")
        if let headerIcon, let content = panel?.contentView {
            for fraction: CGFloat in [0.15,0.75] {
                let point = headerIcon.convert(NSPoint(x:headerIcon.bounds.width * fraction,y:headerIcon.bounds.midY),to:content)
                require(content.hitTest(point) === headerIcon, "both logo and title hit the toggle button")
            }
        }
        headerIcon?.performClick(nil)
        require(wholePanelCompact, "header logo shrinks the panel")
        require(panel?.level == .floating && panel?.isFloatingPanel == true, "compact rail floats")
        require(panel?.frame.width == railWidth && panel?.frame.height == railHeight, "compact rail size")
        require(avatars.count == agents.count, "all ordered Agent icons are visible")
        for (index, agent) in agents.enumerated() {
            guard let button = avatars[agent.id] else { preconditionFailure("Missing compact Agent button") }
            require(button.window === panel && button.tag == index && button.frame.height >= 34, "compact icon target")
            require(button.frame.maxY <= (floatingIcon?.frame.minY ?? 0), "Agent icon below FlyBox")
            require(panel?.contentView?.bounds.contains(button.frame) == true, "Agent icon fits in compact rail")
            button.performClick(nil)
            require(smokeLastAgent == agent.id && wholePanelCompact, "Agent icon switches to its app without expanding")
        }
        require(store.bool(forKey: "whole-panel-compact"), "stored compact")
        render("panel-icon.png")
        guard let floatingIcon else { preconditionFailure("Missing compact icon click target") }
        floatingIcon.performClick(nil)
        require(!wholePanelCompact && agentsCollapsed, "expanded flag")
        require(panel?.frame == beforeCompact, "same frame")
        require(!store.bool(forKey: "whole-panel-compact"), "stored expanded")
        let nativePanel = panel
        let groupOne = FlyGroup(id:UUID(),name:"界面测试小组",members:[GroupAgent(id:"fixture",name:"测试成员",connector:.launcherOnly)],projectPath:nil)
        let groupTwo = FlyGroup(id:UUID(),name:"第二个小组",members:groupOne.members,projectPath:nil)
        groupStore.installPreviewGroups([groupOne, groupTwo])
        resizePanel()
        require(groupSidebar?.window === nativePanel && groupDetail == nil, "group list under Agent in narrow panel")
        selectGroup(groupOne.id)
        nativePanel?.contentView?.layoutSubtreeIfNeeded()
        require(panel === nativePanel && groupSidebar?.window === nativePanel && groupDetail?.window === nativePanel, "group content shares the identical panel")
        require(panel?.level == .normal && panel?.isFloatingPanel == false, "expanded group doesn't stay above other apps")
        require(panel?.canBecomeMain == true && panel?.canBecomeKey == true && panel?.styleMask.contains(.nonactivatingPanel) == false,
                "workspace can activate and take key/main focus")
        require((panel?.frame.width ?? 0) >= 1020 || (NSScreen.main?.visibleFrame.width ?? 0) < 1032,
                "workspace provides room for all three columns")
        require(panel?.collectionBehavior.contains(.canJoinAllSpaces) == false, "expanded group doesn't span Spaces")
        require((groupDetail?.frame.minX ?? 0) > sidebarWidth && (groupDetail?.frame.width ?? 0) > 370, "group detail fills the right column")
        require(groupStore.current?.id == groupOne.id, "first group selected")
        let firstDetail = groupDetail
        selectGroup(groupTwo.id)
        require(groupStore.current?.id == groupTwo.id && firstDetail === groupDetail, "second group updates the existing detail")
        compactOnFocusLoss(visible:true,ownInteraction:true,holdsFocus:false,externalActivation:true)
        require(displayingGroupDetail, "own sheet or picker prevents automatic folding")
        compactOnFocusLoss(visible:true,ownInteraction:false,holdsFocus:true,externalActivation:false)
        require(displayingGroupDetail, "background events do not fold the focused group")
        compactOnFocusLoss(visible:true,ownInteraction:false,holdsFocus:true,externalActivation:true)
        require(wholePanelCompact && panel?.level == .floating && groupStore.current?.id == groupTwo.id,
                "switching apps folds group into the always-on-top rail")
        self.floatingIcon?.performClick(nil)
        require(displayingGroupDetail && groupStore.current?.id == groupTwo.id && panel?.level == .normal,
                "reopening restored the same group at normal level")
        render("panel-group.png")
        headerIcon?.performClick(nil)
        require(panel === nativePanel && groupDetail == nil && wholePanelCompact, "logo collapses from group detail")
        require(panel?.level == .floating, "collapsing group restores floating rail")
        self.floatingIcon?.performClick(nil)
        require(panel === nativePanel && groupDetail?.window === nativePanel && groupStore.current?.id == groupTwo.id, "icon restores group selection in the same panel")
        togglePanel()
        guard let railButton = avatars[agents.last!.id] else { preconditionFailure("Missing compact Agent") }
        let compactFrame = panel?.frame
        railButton.performClick(nil)
        require(panel === nativePanel && panel?.frame == compactFrame && wholePanelCompact && groupDetail == nil,
                "Agent click while compact does not resize or reopen the panel")
        self.floatingIcon?.performClick(nil)
        require(groupDetail == nil && groupSidebar?.window === nativePanel && groupStore.current?.id == groupTwo.id,
                "Agent click clears hidden detail but keeps group selection")
        openGroups()
        closeGroupDetail()
        require(panel === nativePanel && groupDetail == nil && groupSidebar?.window === nativePanel, "close detail leaves the group list available")
        require(panel?.level == .floating, "narrow sidebar returns to floating level")
        guard let footerSettings = settingsButton else { preconditionFailure("Missing bottom Settings button") }
        if let surface = nativePanel?.contentView {
            surface.layoutSubtreeIfNeeded()
            let position = footerSettings.convert(footerSettings.bounds, to: surface)
            require(position.minX < 30 && position.minY >= 0 && position.maxY < 55, "Settings anchored bottom-left")
        }
        footerSettings.performClick(nil)
        nativePanel?.contentView?.layoutSubtreeIfNeeded()
        require(settingsView?.window === nativePanel && groupDetail == nil && settingsState.section == .agents,
                "bottom Settings opens in original FlyBox panel")
        require(panel?.level == .normal && panel?.isFloatingPanel == false, "expanded settings isn't always on top")
        let orderBeforeSettings = agents
        moveAgent(id: agents[0].id, by: 1)
        require(settingsState.agents == agents && agents[1].id == orderBeforeSettings[0].id && settingsView?.window === nativePanel,
                "settings reorders desktop shortcuts without closing")
        moveAgent(id: agents[1].id, by: -1)
        require(settingsState.agents == orderBeforeSettings, "settings can restore shortcut order")
        render("panel-settings-agents.png")
        let openedSettings = settingsView
        openSettings(.pairing)
        require(settingsView === openedSettings && settingsState.section == .pairing, "pairing inside settings")
        render("panel-settings.png")
        openSettings(.system)
        require(settingsView === openedSettings && settingsState.section == .system, "system permissions inside settings")
        let autoBefore = minimizeOthers
        toggleMinimize()
        require(settingsState.autoMinimize != autoBefore && settingsView === openedSettings, "auto-minimize toggle updates in place")
        toggleMinimize()
        require(settingsState.autoMinimize == autoBefore, "auto-minimize restored in test")
        compactOnFocusLoss(visible:true,ownInteraction:false,holdsFocus:false,externalActivation:false)
        require(wholePanelCompact && panel?.level == .floating, "loss of keyboard focus folds settings")
        self.floatingIcon?.performClick(nil)
        require(displayingSettings && settingsState.section == .system && panel?.level == .normal, "same settings tab restored")
        render("panel-settings-system.png")
        closeSettings()
        require(settingsView == nil && groupSidebar?.window === nativePanel, "close Settings leaves sidebar and group")
        togglePanel()
        settingsButton?.performClick(nil)
        require(!wholePanelCompact && settingsView?.window === nativePanel, "compact rail gear opens settings directly")
        closeSettings()
        guard let avatar = avatars[agents[0].id] else { preconditionFailure("Missing Agent avatar") }
        avatar.performClick(nil)
        require(groupDetail == nil && groupSidebar?.window === nativePanel && groupStore.current?.id == groupTwo.id,
                "clicking a collapsed Agent avatar closes group detail without clearing selection")
        openGroups()
        toggleAgentList()
        guard let agentButton = rows[agents[0].id] else { preconditionFailure("Missing Agent row") }
        agentButton.performClick(nil)
        require(groupDetail == nil && groupSidebar?.window === nativePanel && groupStore.current?.id == groupTwo.id,
                "clicking an expanded Agent row closes group detail")
        openGroups()
        guard let menuItem = statusItem?.menu?.items.first else { preconditionFailure("Missing Agent menu item") }
        switchFromMenu(menuItem)
        require(groupDetail == nil && groupSidebar?.window === nativePanel && groupStore.current?.id == groupTwo.id,
                "switching Agent from the menu closes group detail")
        require(NSApp.windows.filter { $0.title == FlyBoxBrand.name }.count == 1, "single FlyBox panel")
        store.removePersistentDomain(forName: "local.agentconsole.ui-smoke")
        print("PASS: FlyBox vertical compact rail, each Agent click without expanding, brand-button expansion, group collapse, Settings tabs and controls, panel placement and reorder. Accessibility trusted: \(WindowControl.trusted)")
        fflush(stdout)
        exit(0)
    }


    private func item(_ title: String, _ action: Selector, id: String? = nil, icon: NSImage? = nil) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: "")
        row.target = self
        row.representedObject = id
        row.image = icon
        return row
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        for agent in agents {
            let icon = agent.resolve(workspace).map { workspace.icon(forFile: $0.path) }
            if let icon { icon.size = NSSize(width: 18, height: 18) }
            menu.addItem(item(agent.name, #selector(switchFromMenu(_:)), id: agent.id, icon: icon))
        }
        if !agents.isEmpty { menu.addItem(.separator()) }
        menu.addItem(item(wholePanelCompact ? "展开 FlyBox" : "收起为悬浮栏", #selector(togglePanel)))
        menu.addItem(item("小组", #selector(openGroups)))
        menu.addItem(item("设置…", #selector(openSettingsFromButton)))
        menu.addItem(.separator())
        menu.addItem(item("退出 FlyBox", #selector(quit)))
        statusItem?.menu = menu
    }

    private let sidebarWidth: CGFloat = 252
    private let railWidth: CGFloat = 46
    private let railRow: CGFloat = 43
    private let railInset: CGFloat = 6
    private var railHeight: CGFloat { railWidth + CGFloat(agents.count)*railRow + railInset + 31 }
    private var displayingGroupDetail: Bool { !wholePanelCompact && showsGroupDetail }
    private var displayingSettings: Bool { !wholePanelCompact && showsSettings }
    private var displayingRightPane: Bool { displayingGroupDetail || displayingSettings }
    private var groupListHeight: CGFloat { 28 + CGFloat(min(max(groupStore.groups.count,1),4)) * 31 }

    private func panelSize(on screen: NSRect) -> NSSize {
        guard !wholePanelCompact else { return NSSize(width: railWidth, height: railHeight) }
        let minHeight = CGFloat(142 + (agentsCollapsed ? 0 : 43 * max(agents.count, 1))) + groupListHeight
        let wide: CGFloat = displayingGroupDetail ? 1120 : 812
        return NSSize(width: displayingRightPane ? min(wide, screen.width - 12) : sidebarWidth,
                      height: min(max(minHeight, displayingGroupDetail ? 580 : (displayingRightPane ? 520 : 0)), screen.height - 12))
    }

    private func resizePanel() {
        guard let panel, !wholePanelCompact else { return }
        let anchor = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        let screen = PanelPlacement.screenFrame(anchor: anchor)
        panel.setFrame(PanelPlacement.rect(size: panelSize(on: screen), anchor: anchor, within: screen), display: true)
    }

    private func rebuildPanel() {
        cancelFocusCheck()
        let previousFrame = panel?.frame
        let anchor = previousFrame.map { NSPoint(x: $0.minX, y: $0.maxY) } ?? savedAnchor()
        let defaultScreen = NSScreen.main?.visibleFrame ?? NSRect(x:0,y:0,width:1024,height:800)
        let preferred = anchor ?? NSPoint(x: defaultScreen.minX + 22, y: defaultScreen.maxY - 22)
        let size = panelSize(on: PanelPlacement.screenFrame(anchor: preferred))
        let width = size.width
        let height = size.height
        let w = panel ?? FlyBoxPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless],
                        backing: .buffered, defer: false)
        w.title = FlyBoxBrand.name
        w.delegate = self
        // Only the switcher rail stays above other apps. The wider workspace
        // behaves like an ordinary window and follows standard macOS stacking.
        let utilityRail = !displayingRightPane
        w.isFloatingPanel = utilityRail
        w.becomesKeyOnlyIfNeeded = false
        w.level = utilityRail ? .floating : .normal
        w.collectionBehavior = utilityRail ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.moveToActiveSpace]
        w.hidesOnDeactivate = false
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = wholePanelCompact ? .hudWindow : .sidebar
        effect.blendingMode = wholePanelCompact ? .behindWindow : .withinWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: wholePanelCompact ? .darkAqua : .aqua)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = wholePanelCompact ? 13 : 17
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = (wholePanelCompact ? NSColor.white.withAlphaComponent(0.10) : NSColor(srgbRed:0.85,green:0.85,blue:0.87,alpha:1)).cgColor
        if !wholePanelCompact { effect.layer?.backgroundColor = NSColor(srgbRed:0.95,green:0.95,blue:0.96,alpha:1).cgColor }
        w.contentView = effect
        w.setFrame(PanelPlacement.rect(size: size, anchor: preferred, within: PanelPlacement.screenFrame(anchor: preferred)), display: false)
        groupSidebar = nil
        groupDetail = nil
        headerIcon = nil
        settingsView = nil
        settingsButton = nil
        panel = w

        if wholePanelCompact {
            rows.removeAll()
            avatars.removeAll()
            let icon = FloatingIcon()
            icon.frame = NSRect(x: 0, y: height - railWidth, width: railWidth, height: railWidth)
            icon.image = FlyBoxBrand.panelIcon()
            icon.imagePosition = .imageOnly
            icon.isBordered = false
            icon.target = self
            icon.action = #selector(togglePanel)
            icon.toolTip = "点击展开 FlyBox；也可拖动图标"
            icon.setAccessibilityLabel("展开 FlyBox")
            icon.onMoved = { [weak self] in self?.rememberAnchor() }
            effect.addSubview(icon)
            floatingIcon = icon
            if !agents.isEmpty {
                let divider = NSView(frame: NSRect(x: 8, y: height - railWidth, width: width - 16, height: 1))
                divider.wantsLayer = true
                divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.13).cgColor
                effect.addSubview(divider)
            }
            for (index, agent) in agents.enumerated() {
                let button = makeAvatar(agent, index: index, glyph: 26)
                let hit: CGFloat = 36
                button.frame = NSRect(x: (width-hit)/2,
                    y: height - railWidth - (CGFloat(index)+0.5)*railRow - hit/2, width: hit, height: hit)
                effect.addSubview(button)
            }
            let gear = makeSettingsButton(withText: false)
            gear.frame = NSRect(x: 8, y: 4, width: width - 16, height: 28)
            settingsButton = gear
            effect.addSubview(gear)
            refreshIndicators()
            return
        }

        let brand = AgentAvatar(image: FlyBoxBrand.panelIcon(), target: self, action: #selector(togglePanel))
        brand.isBordered = false
        brand.imagePosition = .imageLeading
        brand.imageScaling = .scaleNone
        brand.attributedTitle = NSAttributedString(string: FlyBoxBrand.name, attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ])
        brand.toolTip = "收起为最小悬浮栏"
        brand.setAccessibilityLabel("收起 FlyBox")
        brand.widthAnchor.constraint(equalToConstant: 92).isActive = true
        brand.heightAnchor.constraint(equalToConstant: 23).isActive = true
        headerIcon = brand
        let separator = NSView()
        let hide = NSButton(image: (NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: "收起为悬浮栏") ?? NSImage(systemSymbolName: "minus", accessibilityDescription: "收起为悬浮栏")!), target: self, action: #selector(togglePanel))
        hide.isBordered = false
        hide.contentTintColor = .secondaryLabelColor
        hide.toolTip = "收起为悬浮栏"
        hide.widthAnchor.constraint(equalToConstant: 17).isActive = true
        let header = NSStackView(views: [brand, separator, hide])
        header.alignment = .centerY
        header.spacing = 6

        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 4
        self.listView = list
        rows.removeAll()
        for agent in agents {
            let button = AgentButton(agent: agent)
            button.target = self
            button.action = #selector(switchFromButton(_:))
            button.heightAnchor.constraint(equalToConstant: 39).isActive = true
            button.onDrag = { [weak self] id, point, stage in self?.dragRow(id, at: point, stage: stage) }
            list.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            rows[agent.id] = button
        }
        if agents.isEmpty {
            let hint = NSTextField(labelWithString: "在设置里添加桌面 App")
            hint.font = .systemFont(ofSize: 11)
            hint.textColor = NSColor.white.withAlphaComponent(0.65)
            list.addArrangedSubview(hint)
        }

        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 10)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.alignment = .right
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel = status
        let gear = makeSettingsButton(withText: true)
        settingsButton = gear
        let footer = NSStackView(views: [gear, NSView(), status])
        footer.alignment = .centerY
        footer.spacing = 5

        // The compact row follows the layout reference: label, chevron, then app avatars.
        let toggle = NSButton(title: "Agent", target: self, action: #selector(toggleAgentList))
        toggle.image = NSImage(systemSymbolName: agentsCollapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)
        toggle.imagePosition = .imageTrailing
        toggle.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        toggle.isBordered = false
        toggle.attributedTitle = NSAttributedString(string: "Agent", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        toggle.setAccessibilityLabel(agentsCollapsed ? "展开 Agent 列表" : "收起 Agent 列表")

        let quick = NSStackView()
        quick.alignment = .centerY
        quick.spacing = 2
        avatars.removeAll()
        if agentsCollapsed {
            for (index, agent) in agents.prefix(5).enumerated() {
                let button = makeAvatar(agent, index: index, glyph: 22)
                button.widthAnchor.constraint(equalToConstant: 24).isActive = true
                button.heightAnchor.constraint(equalToConstant: 26).isActive = true
                quick.addArrangedSubview(button)
            }
            if agents.count > 5 {
                let more = AgentAvatar(title: "+\(agents.count - 5)", target: self, action: #selector(toggleAgentList))
                more.isBordered = false
                more.font = .systemFont(ofSize: 10, weight: .semibold)
                more.contentTintColor = Self.tint
                more.toolTip = "展开全部 Agent"
                more.setAccessibilityLabel("展开剩余 Agent")
                more.widthAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
                quick.addArrangedSubview(more)
            }
        }
        let agentsHeader = NSStackView(views: [toggle, NSView(), quick])
        agentsHeader.alignment = .centerY
        agentsHeader.spacing = 4
        agentsHeader.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor(srgbRed:0.86,green:0.86,blue:0.87,alpha:1).cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let sidebar = NSHostingView(rootView: GroupSidebar(store: groupStore, showingDetail: displayingGroupDetail,
            onSelect: { [weak self] id in self?.selectGroup(id) },
            onNew: { [weak self] in self?.openGroupSheet(.newGroup) }))
        sidebar.sizingOptions = []
        sidebar.appearance = NSAppearance(named:.aqua)
        sidebar.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        sidebar.setContentHuggingPriority(.defaultLow, for: .vertical)
        groupSidebar = sidebar

        // Keep Agent entries scrollable when a small display or a long list limits panel height.
        var content: [NSView] = [header, agentsHeader]
        if !agentsCollapsed {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.documentView = list
            list.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
            ])
            let rowsHeight = CGFloat(43 * max(agents.count, 1) - 4)
            let desired = scroll.heightAnchor.constraint(equalToConstant: rowsHeight)
            desired.priority = .defaultHigh
            desired.isActive = true
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: min(39, rowsHeight)).isActive = true
            content.append(scroll)
        }
        content += [line, sidebar, footer]
        let layout = NSStackView(views: content)
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 8
        layout.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(layout)
        for view in content {
            view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 12),
            layout.widthAnchor.constraint(equalToConstant: sidebarWidth - 24),
            layout.topAnchor.constraint(equalTo: effect.topAnchor, constant: 12),
            layout.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -11)
        ])

        if displayingRightPane {
            let divider = NSBox()
            divider.boxType = .separator
            divider.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(divider)
            let detail: NSView
            if displayingSettings {
                refreshSettings()
                let host = NSHostingView(rootView: FlyBoxSettingsView(state: settingsState, store: groupStore,
                    close: { [weak self] in self?.closeSettings() }, add: { [weak self] in self?.addAgent() },
                    remove: { [weak self] in self?.removeAgent(id: $0) }, move: { [weak self] in self?.moveAgent(id: $0, by: $1) },
                    restore: { [weak self] in self?.restoreDefaults() }, toggleMinimize: { [weak self] in self?.toggleMinimize() },
                    openAccessibility: { [weak self] in self?.requestWindowPermission() },
                    refresh: { [weak self] in self?.refreshSettings() }))
                host.sizingOptions = []
                host.appearance = NSAppearance(named: .aqua)
                settingsView = host
                detail = host
            } else {
                let host = NSHostingView(rootView: GroupDetailView(store: groupStore,
                    onClose: { [weak self] in self?.closeGroupDetail() },
                    onConnect: { [weak self] in self?.openSettings(.pairing) }).environmentObject(groupPresentation))
                host.sizingOptions = []
                host.appearance = NSAppearance(named: .aqua)
                groupDetail = host
                detail = host
            }
            detail.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(detail)
            NSLayoutConstraint.activate([
                divider.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: sidebarWidth),
                divider.widthAnchor.constraint(equalToConstant: 1),
                divider.topAnchor.constraint(equalTo: effect.topAnchor),
                divider.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
                detail.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
                detail.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                detail.topAnchor.constraint(equalTo: effect.topAnchor),
                detail.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
            ])
        }
        refreshIndicators()
    }

    private func makeSettingsButton(withText: Bool) -> NSButton {
        let button = AgentAvatar(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")!,
                                 target: self, action: #selector(openSettingsFromButton))
        button.isBordered = false
        button.contentTintColor = withText ? .secondaryLabelColor : NSColor.white.withAlphaComponent(0.74)
        button.symbolConfiguration = .init(pointSize: withText ? 12 : 15, weight: .medium)
        button.toolTip = "设置：Agent 和授权"
        button.setAccessibilityLabel("设置")
        if withText {
            button.title = "设置"
            button.imagePosition = .imageLeading
            button.font = .systemFont(ofSize: 11, weight: .medium)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        return button
    }

    private func makeAvatar(_ agent: Agent, index: Int, glyph: CGFloat) -> NSButton {
        let icon = agent.resolve(workspace).map { workspace.icon(forFile: $0.path) }
            ?? NSImage(systemSymbolName: "questionmark.app", accessibilityDescription: nil)!
        let sized = (icon.copy() as? NSImage) ?? icon
        sized.size = NSSize(width: glyph, height: glyph)
        let button = AgentAvatar(image: sized, target: self, action: #selector(switchFromAvatar(_:)))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.tag = index
        button.wantsLayer = true
        button.layer?.cornerRadius = 8
        button.layer?.borderWidth = 1
        button.toolTip = "切换到 " + agent.name
        button.setAccessibilityLabel("切换到 " + agent.name)
        avatars[agent.id] = button
        return button
    }

    private func savedAnchor() -> NSPoint? {
        guard let x = store.object(forKey: "flybox-anchor-x") as? Double,
              let y = store.object(forKey: "flybox-anchor-y") as? Double,
              x.isFinite, y.isFinite else { return nil }
        return NSPoint(x: x, y: y)
    }

    private func rememberAnchor() {
        guard let frame = panel?.frame else { return }
        store.set(Double(frame.minX), forKey: "flybox-anchor-x")
        store.set(Double(frame.maxY), forKey: "flybox-anchor-y")
    }

    private func refreshIndicators() {
        let frontID = workspace.frontmostApplication?.bundleIdentifier
        for (id, avatar) in avatars {
            avatar.layer?.borderColor = (frontID == id ? Self.tint.withAlphaComponent(0.72) : .clear).cgColor
        }
        for (id, button) in rows {
            let front = workspace.frontmostApplication?.bundleIdentifier == id
            let running = !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
            button.update(front: front, running: running, path: button.agent.resolve(workspace)?.path)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        rememberAnchor()
        windowControl.restoreAll { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    @objc private func toggleMinimize() {
        store.set(!minimizeOthers, forKey: "minimize-others")
        if !minimizeOthers { windowControl.restoreAll() }
        if minimizeOthers && !WindowControl.trusted { notify("开启辅助功能后可自动最小化") }
        else { notify(minimizeOthers ? "已开启自动最小化" : "已关闭自动最小化") }
        refreshIndicators()
        refreshSettings()
        rebuildMenu()
    }
    @objc private func requestWindowPermission() {
        WindowControl.askForPermission()
        if let settingsURL=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            workspace.open(settingsURL)
        }
        notify(WindowControl.trusted ? "已授权；切换时自动最小化" : "在辅助功能中重新添加 FlyBox")
        refreshIndicators()
        refreshSettings()
        rebuildMenu()
    }

    private func dragRow(_ id: String, at point: NSPoint, stage: DragStage) {
        guard let list = listView else { return }
        if stage == .begin {
            draggingID = id
            rows[id]?.markForDrag(source: true, destination: false)
            statusLabel?.stringValue = "拖到新位置后松开"
            return
        }
        guard draggingID == id else { return }
        let within = list.convert(list.bounds, to: nil).insetBy(dx: -26, dy: -28).contains(point)
        insertion = within ? agents.indices.min { lhs, rhs in
            guard let l = rows[agents[lhs].id], let r = rows[agents[rhs].id] else { return false }
            return abs(l.convert(l.bounds, to: nil).midY - point.y) < abs(r.convert(r.bounds, to: nil).midY - point.y)
        } : nil
        if stage == .move {
            let target = insertion.map { agents[$0].id }
            for (key, row) in rows { row.markForDrag(source: key == id, destination: key == target && key != id) }
            return
        }
        for row in rows.values { row.markForDrag(source: false, destination: false) }
        draggingID = nil
        if stage == .end, let insertion, let agent = agents.first(where: { $0.id == id }) {
            let new = OrderChange.make(agents, moving: agent, to: insertion)
            if new != agents { agents = new; saveAgents(); notify("排序已保存"); return }
        }
        statusLabel?.stringValue = ""
    }
    func applicationDidResignActive(_ notification: Notification) { scheduleFocusCheck() }

    func applicationShouldHandleReopen(_ sender: NSApplication,hasVisibleWindows flag: Bool) -> Bool {
        // Clicking the running app is an explicit request to bring it forward.
        if wholePanelCompact { setPanelVisible(true) }
        else if displayingRightPane { bringWorkspaceForward() }
        else { panel?.orderFrontRegardless() }
        return false
    }

    private func bringWorkspaceForward() {
        guard !Self.uiSmoke, let panel else {return}
        cancelFocusCheck()
        // A nonactivating normal-level NSPanel can remain behind the other app.
        // A real activating workspace owns key/main focus until the user switches.
        NSApp.activate(ignoringOtherApps:true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeMain()
        panel.orderFrontRegardless()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === panel { cancelFocusCheck() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === panel { scheduleFocusCheck() }
    }

    private func cancelFocusCheck() {
        focusCheck?.cancel()
        focusCheck = nil
        recentExternalPID = nil
    }

    private func scheduleFocusCheck(externalPID: pid_t? = nil) {
        guard !Self.uiSmoke, displayingRightPane else { return }
        if let externalPID { recentExternalPID = externalPID }
        focusCheck?.cancel()
        focusCheck = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 260_000_000) } catch { return }
            guard let self, let panel = self.panel else { return }
            let internalWindow = NSApp.keyWindow.map { $0 !== panel && $0.isVisible } ?? false
            let isPresenting = panel.attachedSheet != nil || NSApp.modalWindow != nil || internalWindow || self.groupPresentation.sheet != nil
            let frontPID=self.workspace.frontmostApplication?.processIdentifier
            let switched = !NSApp.isActive && frontPID != nil && frontPID != ProcessInfo.processInfo.processIdentifier
            self.recentExternalPID = nil
            self.focusCheck = nil
            self.compactOnFocusLoss(visible: panel.isVisible, ownInteraction: isPresenting,
                                    holdsFocus: panel.isKeyWindow, externalActivation: switched)
        }
    }

    private func compactOnFocusLoss(visible: Bool, ownInteraction: Bool, holdsFocus: Bool, externalActivation: Bool) {
        guard displayingRightPane, visible, !ownInteraction, externalActivation || !holdsFocus else { return }
        // Switch modes in the existing panel without taking focus from the other app.
        // This doesn't clear the selected group, Settings tab, or active jobs.
        setPanelVisible(false)
    }

    @objc private func togglePanel() { setPanelVisible(wholePanelCompact) }
    private func setPanelVisible(_ expanded: Bool) {
        cancelFocusCheck()
        let needsRebuild = expanded == wholePanelCompact
        rememberAnchor()
        store.set(!expanded, forKey: "whole-panel-compact")
        if needsRebuild { rebuildPanel() }
        if !Self.uiSmoke {
            if displayingRightPane { bringWorkspaceForward() }
            else { panel?.orderFrontRegardless() }
        }
        rebuildMenu()
    }

    private func selectGroup(_ id: UUID) {
        groupStore.selected = id
        openGroups()
    }

    @objc private func openGroups() {
        cancelFocusCheck()
        if groupStore.current == nil { groupStore.selected = groupStore.groups.first?.id }
        let resize = !displayingGroupDetail
        showsSettings = false
        showsGroupDetail = true
        store.set(false, forKey: "whole-panel-compact")
        if resize { rebuildPanel(); rebuildMenu() }
        if !Self.uiSmoke { bringWorkspaceForward() }
    }

    @objc private func openSettingsFromButton() {
        if displayingSettings { closeSettings() }
        else { openSettings(settingsState.section) }
    }

    private func openSettings(_ section: FlyBoxSettingsSection) {
        cancelFocusCheck()
        settingsState.section = section
        let resize = !displayingSettings
        groupPresentation.sheet = nil
        showsGroupDetail = false
        showsSettings = true
        store.set(false, forKey: "whole-panel-compact")
        if resize { rebuildPanel(); rebuildMenu() }
        if !Self.uiSmoke { bringWorkspaceForward() }
    }

    private func closeSettings() {
        let wasShowing = displayingSettings
        showsSettings = false
        if wasShowing { rebuildPanel() }
    }

    private func refreshSettings() {
        if settingsState.agents != agents { settingsState.agents = agents }
        if settingsState.autoMinimize != minimizeOthers { settingsState.autoMinimize = minimizeOthers }
        let granted = WindowControl.trusted
        if settingsState.accessibilityGranted != granted { settingsState.accessibilityGranted = granted }
        // Only the pairing tab needs live request and heartbeat updates.
        if settingsState.section == .pairing { groupStore.refreshConnections() }
    }

    private func openGroupSheet(_ sheet: GroupSheet) {
        openGroups()
        groupPresentation.sheet = sheet
    }

    private func closeGroupDetail() {
        let wasShowing = displayingGroupDetail
        groupPresentation.sheet = nil
        showsGroupDetail = false
        if wasShowing { rebuildPanel() }
    }

    @objc private func toggleAgentList() {
        store.set(!agentsCollapsed, forKey: "agents-collapsed")
        rebuildPanel()
    }
    @objc private func switchFromAvatar(_ sender: NSButton) {
        guard agents.indices.contains(sender.tag) else { return }
        switchAgent(agents[sender.tag])
    }
    @objc private func switchFromButton(_ sender: AgentButton) { switchAgent(sender.agent) }
    @objc private func switchFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String, let agent = agents.first(where: { $0.id == id }) {
            switchAgent(agent)
        }
    }
    private func switchAgent(_ agent: Agent) {
        // Switching the desktop app changes only the visible pane; group tracking keeps running.
        if showsGroupDetail { closeGroupDetail() }
        if showsSettings { closeSettings() }
        if Self.uiSmoke { smokeLastAgent = agent.id; return }
        guard !switching else { return }
        guard let url = agent.resolve(workspace) else {
            notify("找不到 \(agent.name) 桌面 App")
            return
        }
        switching = true
        notify("正在切换到 \(agent.name)…")
        if WindowControl.trusted {
            windowControl.prepare(agent.id) { [weak self] restored in
                guard let self else { return }
                if restored,
                   let running = NSRunningApplication.runningApplications(withBundleIdentifier: agent.id).first,
                   running.activate() {
                    self.afterActivation(agent, tries: 45)
                } else {
                    self.launchOrFocus(agent, at: url)
                }
            }
        } else {
            launchOrFocus(agent, at: url)
        }
    }
    private func launchOrFocus(_ agent: Agent, at url: URL) {
        workspace.openApplication(at: url, configuration: activationConfig()) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.switching = false
                    self.notify("未能打开 \(agent.name)", detail: error.localizedDescription)
                } else {
                    self.afterActivation(agent, tries: 45)
                }
                self.refreshIndicators()
            }
        }
    }
    private func afterActivation(_ agent: Agent, tries: Int) {
        if workspace.frontmostApplication?.bundleIdentifier != agent.id {
            if tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
                    self?.afterActivation(agent, tries: tries - 1)
                }
                return
            }
            switching = false
            notify("已打开 \(agent.name)，未确认前台")
            return
        }
        guard WindowControl.trusted else {
            switching = false
            notify(minimizeOthers ? "已切换 · 未授权最小化" : "已切换到 \(agent.name)")
            return
        }
        let others: [(id: String, pid: pid_t)] = minimizeOthers ? agents.filter { $0.id != agent.id }.flatMap { other in
            NSRunningApplication.runningApplications(withBundleIdentifier: other.id).filter { !$0.isHidden && !$0.isTerminated }.map { (id: other.id, pid: $0.processIdentifier) }
        } : []
        windowControl.switchTo(agent.id, minimizing: others) { [weak self] report in
            guard let self else { return }
            self.switching = false
            if report.failed > 0 { self.notify("已切换 · 部分窗口无法最小化") }
            else if report.minimized > 0 { self.notify("已最小化 \(report.minimized) 个其他窗口") }
            else { self.notify("已切换到 \(agent.name)") }
            self.refreshIndicators()
        }
    }

    private func notify(_ text: String, detail: String? = nil) {
        statusLabel?.stringValue = text
        statusLabel?.toolTip = detail ?? text
        if (wholePanelCompact || panel?.isVisible != true) && (text.hasPrefix("找不到") || text.hasPrefix("未能")) {
            setPanelVisible(true)
            statusLabel?.stringValue = text
            statusLabel?.toolTip = detail ?? text
        }
    }
    private func saveAgents() {
        if let data = try? JSONEncoder().encode(agents) { store.set(data, forKey: "agent-list") }
        groupStore.updateRoster(agents)
        rebuildPanel()
        rebuildMenu()
    }

    @objc private func addAgent() {
        guard agents.count < 8 else { setPanelVisible(true); notify("最多添加 8 个入口"); return }
        NSApp.activate()
        let picker = NSOpenPanel()
        picker.title = "选择 macOS 桌面 App"
        picker.prompt = "添加"
        picker.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = false
        picker.treatsFilePackagesAsDirectories = false
        picker.allowedContentTypes = [.applicationBundle]
        picker.begin { [weak self] answer in
            Task { @MainActor in
                guard let self, answer == .OK, let url = picker.url,
                      url.pathExtension.lowercased() == "app",
                      let bundle = Bundle(url: url),
                      let id = bundle.bundleIdentifier,
                      bundle.executableURL != nil,
                      id != Bundle.main.bundleIdentifier else { return }
                guard !self.agents.contains(where: { $0.id == id }) else {
                    self.setPanelVisible(true); self.notify("该 App 已有入口"); return
                }
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                self.agents.append(Agent(id: id, name: name, hint: url.path))
                self.saveAgents()
                self.setPanelVisible(true)
            }
        }
    }
    private func removeAgent(id: String) {
        windowControl.restoreEntry(id)
        agents.removeAll { $0.id == id }
        saveAgents()
    }
    private func moveAgent(id: String, by delta: Int) {
        guard let index = agents.firstIndex(where: { $0.id == id }),
              agents.indices.contains(index + delta) else { return }
        agents.swapAt(index, index + delta)
        saveAgents()
    }
    @objc private func restoreDefaults() {
        for agent in Agent.initial where !agents.contains(where: { $0.id == agent.id }) {
            if agents.count < 8 { agents.append(agent) }
        }
        saveAgents()
        setPanelVisible(true)
    }
}

final class AgentAvatar: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

final class FlyBoxPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { !isFloatingPanel }
}

enum DragStage { case begin, move, end, cancel }

final class AgentButton: NSButton {
    let agent: Agent
    var onDrag: ((String, NSPoint, DragStage) -> Void)?
    private let glyph = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let dot = NSView()
    private let grip = NSTextField(labelWithString: "⠿")
    private var active = false
    private var held = false
    private var destination = false
    private var hover = false
    private var hoverArea: NSTrackingArea?
    private var iconPath: String?
    private let tint = FlyBoxBrand.blue

    init(agent: Agent) {
        self.agent = agent
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        title = ""
        setAccessibilityLabel("切到 \(agent.name)")
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        glyph.imageScaling = .scaleProportionallyUpOrDown
        nameLabel.stringValue = agent.name
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        grip.font = .systemFont(ofSize: 14)
        grip.textColor = .tertiaryLabelColor
        grip.toolTip = "长按拖动排序"
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 2.5
        for v in [glyph, nameLabel, dot, grip] as [NSView] {
            addSubview(v)
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 23),
            glyph.heightAnchor.constraint(equalTo: glyph.widthAnchor),
            nameLabel.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 8),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: dot.leadingAnchor, constant: -6),
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.trailingAnchor.constraint(equalTo: grip.leadingAnchor, constant: -9),
            grip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            grip.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === self || hit.isDescendant(of: self) ? self : hit
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let added = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways], owner: self)
        addTrackingArea(added)
        hoverArea = added
    }
    override func mouseEntered(with event: NSEvent) { hover = true; redraw() }
    override func mouseExited(with event: NSEvent) { hover = false; redraw() }
    override func mouseDown(with event: NSEvent) {
        guard let window, isEnabled else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseUp, .leftMouseDragged]
        let start = event.locationInWindow
        let deadline = Date().addingTimeInterval(0.35)
        var position = start
        while let next = window.nextEvent(matching: mask, until: deadline, inMode: .eventTracking, dequeue: true) {
            position = next.locationInWindow
            if next.type == .leftMouseUp {
                if bounds.contains(convert(position, from: nil)),
                   hypot(position.x-start.x,position.y-start.y) < 8 {
                    _ = sendAction(action, to: target)
                }
                return
            }
        }
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
        let callback = onDrag
        callback?(agent.id, position, .begin)
        NSCursor.closedHand.push()
        defer { NSCursor.pop() }
        let stop = Date().addingTimeInterval(30)
        while let next = window.nextEvent(matching: mask, until: stop, inMode: .eventTracking, dequeue: true) {
            position = next.locationInWindow
            if next.type == .leftMouseUp {
                callback?(agent.id, position, .end)
                return
            }
            callback?(agent.id, position, .move)
        }
        callback?(agent.id, position, .cancel)
    }
    func markForDrag(source: Bool, destination: Bool) {
        held = source
        self.destination = destination
        redraw()
    }
    func update(front: Bool, running: Bool, path: String?) {
        active = front
        if path != iconPath || glyph.image == nil {
            if let path { glyph.image = NSWorkspace.shared.icon(forFile: path) }
            else {
                glyph.image = NSImage(systemSymbolName: "questionmark.app.dashed", accessibilityDescription: nil)
                glyph.contentTintColor = .secondaryLabelColor
            }
            iconPath = path
        }
        let status = path == nil ? "未安装" : front ? "当前前台" : running ? "运行中" : "未启动"
        dot.layer?.backgroundColor = (front ? tint : running ? NSColor.systemGray : NSColor.clear).cgColor
        nameLabel.textColor = path == nil ? .secondaryLabelColor : .labelColor
        toolTip = "\(agent.name) · \(status) · 长按可拖动"
        setAccessibilityHelp(status + "；可用菜单栏调整顺序")
        redraw()
    }
    private func redraw() {
        let base = held || destination ? tint.withAlphaComponent(0.23) : active ? tint.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(hover ? 0.045 : 0)
        layer?.backgroundColor = base.cgColor
        layer?.borderColor = (held || destination ? tint.withAlphaComponent(0.85) : active ? tint.withAlphaComponent(0.32) : NSColor.clear).cgColor
        grip.textColor = tint.withAlphaComponent(held || destination || hover ? 0.90 : 0.30)
    }
}

func activationConfig() -> NSWorkspace.OpenConfiguration {
    let options = NSWorkspace.OpenConfiguration()
    options.activates = true
    options.createsNewApplicationInstance = false
    options.addsToRecentItems = false
    return options
}

@MainActor
func runSwitchSmoke() {
    let original = NSWorkspace.shared.frontmostApplication
    let sequence = [Agent.chatGPT, Agent.initial[0], Agent.initial[1], Agent.chatGPT]
    var pids = [String: pid_t]()
    func run(_ index: Int) {
        if index == sequence.count {
            _ = original?.activate()
            print("PASS: ChatGPT → DSH → Gemini → ChatGPT, actual frontmost App verified and ChatGPT PID reused.")
            fflush(stdout)
            exit(0)
        }
        let agent = sequence[index]
        guard let url = agent.resolve() else { fputs("Not installed: \(agent.name)\n", stderr); exit(1) }
        NSWorkspace.shared.openApplication(at: url, configuration: activationConfig()) { app, error in
            Task { @MainActor in
                guard let app, error == nil else { _ = original?.activate(); exit(2) }
                if let previous = pids[agent.id], previous != app.processIdentifier { _ = original?.activate(); exit(3) }
                pids[agent.id] = app.processIdentifier
                let deadline = Date().addingTimeInterval(7)
                func wait() {
                    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == agent.id {
                        print("Foreground: \(agent.name)")
                        fflush(stdout)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { run(index + 1) }
                    } else if Date() < deadline {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { wait() }
                    } else {
                        _ = original?.activate()
                        fputs("Could not verify foreground: \(agent.name)\n", stderr)
                        exit(4)
                    }
                }
                wait()
            }
        }
    }
    run(0)
}

let args = CommandLine.arguments
if args.contains("--probe") {
    var all = true
    for agent in Agent.initial {
        let url = agent.resolve()
        print("\(agent.name): \(url?.path ?? "not installed")")
        all = all && url != nil
    }
    exit(all ? 0 : 1)
}

if args.contains("--logic-smoke") {
    let a = ["DSH", "Gemini", "ChatGPT"]
    precondition(OrderChange.make(a, moving: "DSH", to: 2) == ["Gemini", "ChatGPT", "DSH"])
    precondition(OrderChange.make(a, moving: "ChatGPT", to: 0) == ["ChatGPT", "DSH", "Gemini"])
    precondition(OrderChange.make(a, moving: "Gemini", to: 1) == a)
    precondition(OrderChange.make(a, moving: "DSH", to: 99) == a)
    let frame = NSRect(x: 0,y: 24,width: 900,height: 600)
    let a1 = NSPoint(x: 35,y: 550)
    let compact = PanelPlacement.rect(size: NSSize(width:46,height:46), anchor:a1, within:frame)
    let expanded = PanelPlacement.rect(size: NSSize(width:252,height:167), anchor:a1, within:frame)
    precondition(compact.minX == expanded.minX && compact.maxY == expanded.maxY)
    let edge = PanelPlacement.rect(size: NSSize(width:252,height:167), anchor:NSPoint(x:995,y:15), within:frame)
    precondition(edge.minY >= frame.minY && edge.maxX <= frame.maxX)
    print("PASS: panel anchor, screen edge clamping, upward, downward, same-position and invalid drops. Accessibility trusted in test process: \(WindowControl.trusted)")
    exit(0)
}

if args.contains("--phase2-smoke") || args.contains("--dsh-phase2-smoke") || args.contains("--phase2-ui-smoke") || args.contains("--bridge-smoke") {
    let testApp=NSApplication.shared
    testApp.setActivationPolicy(.accessory)
    DispatchQueue.main.async {
        Task { @MainActor in
            do {
                if args.contains("--bridge-smoke") {try await BridgeSmoke.check()}
                else if args.contains("--dsh-phase2-smoke") {try await GroupSmoke.realDSH()}
                else if args.contains("--phase2-ui-smoke") {try GroupSmoke.view()}
                else {try await GroupSmoke.fixture()}
                fflush(stdout)
                exit(0)
            } catch {
                fputs("Phase two smoke: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
    }
    testApp.run()
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
if args.contains("--switch-smoke") {
    DispatchQueue.main.async { runSwitchSmoke() }
} else {
    MainActor.assumeIsolated {
        let delegate = Switcher()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    exit(0)
}
app.run()
