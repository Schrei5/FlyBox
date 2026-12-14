import AppKit
import ApplicationServices

// Accessibility access is limited to window state for Agents in the switcher's list.
final class WindowControl {
    private var parked: [String: [AXUIElement]] = [:]
    private let queue = DispatchQueue(label: "local.agentconsole.window-control", qos: .userInitiated)
    struct Report { var minimized = 0; var failed = 0 }
    static var trusted: Bool { AXIsProcessTrusted() }
    static func askForPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    func switchTo(_ id: String, minimizing others: [(id: String, pid: pid_t)], completion: @escaping (Report) -> Void) {
        queue.async {
            _ = self.restore(id)
            var report = Report()
            for target in others {
                let app = AXUIElementCreateApplication(target.pid)
                AXUIElementSetMessagingTimeout(app, 0.28)
                var value: CFTypeRef?
                let code = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
                guard code == .success, let windows = value as? [AXUIElement] else {
                    if code != .noValue && code != .attributeUnsupported { report.failed += 1 }
                    continue
                }
                for window in windows {
                    AXUIElementSetMessagingTimeout(window, 0.28)
                    if self.flag(window, "AXFullScreen") == true { report.failed += 1; continue }
                    guard let previous=self.flag(window,kAXMinimizedAttribute) else {report.failed += 1;continue}
                    if previous {continue}
                    var settable: DarwinBoolean = false
                    let status = AXUIElementIsAttributeSettable(window,kAXMinimizedAttribute as CFString,&settable)
                    var result:AXError = .failure
                    if status == .success,settable.boolValue {
                        result=AXUIElementSetAttributeValue(window,kAXMinimizedAttribute as CFString,kCFBooleanTrue)
                    }
                    if result != .success {
                        var raw:CFTypeRef?
                        if AXUIElementCopyAttributeValue(window,kAXMinimizeButtonAttribute as CFString,&raw) == .success,
                           let element=raw,CFGetTypeID(element)==AXUIElementGetTypeID() {
                            let button=unsafeBitCast(element,to:AXUIElement.self)
                            AXUIElementSetMessagingTimeout(button,0.28)
                            result=AXUIElementPerformAction(button,kAXPressAction as CFString)
                        }
                    }
                    if result == .success && self.awaitMinimized(window) {
                        if !self.parked[target.id, default: []].contains(where: { CFEqual($0, window) }) {
                            self.parked[target.id, default: []].append(window)
                        }
                        report.minimized += 1
                    } else { report.failed += 1 }
                }
            }
            let result = report
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func awaitMinimized(_ window:AXUIElement) -> Bool {
        for _ in 0..<13 {
            if flag(window,kAXMinimizedAttribute)==true {return true}
            Thread.sleep(forTimeInterval:0.055)
        }
        return false
    }

    private func flag(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.boolValue
    }

    @discardableResult
    private func restore(_ id: String) -> Bool {
        var restored = false
        for window in parked.removeValue(forKey: id) ?? [] {
            if flag(window, kAXMinimizedAttribute) == true {
                switch AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) {
                case .success: restored = true
                case .invalidUIElement: break
                default: parked[id, default: []].append(window)
                }
            }
        }
        return restored
    }

    func prepare(_ id: String, completion: @escaping (Bool) -> Void) {
        queue.async {
            let restored = self.restore(id)
            DispatchQueue.main.async { completion(restored) }
        }
    }

    func restoreAll(completion: (() -> Void)? = nil) {
        queue.async {
            for id in Array(self.parked.keys) { self.restore(id) }
            if let completion { DispatchQueue.main.async { completion() } }
        }
    }

    func restoreEntry(_ id: String) {
        queue.async { self.restore(id) }
    }
}

enum OrderChange {
    static func make<T: Equatable>(_ input: [T], moving item: T, to target: Int) -> [T] {
        guard let from = input.firstIndex(of: item), input.indices.contains(target), from != target else { return input }
        var result = input
        result.remove(at: from)
        result.insert(item, at: target)
        return result
    }
}
