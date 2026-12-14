import Foundation
import CoreGraphics
import AppKit
import SwiftUI
import IOKit
import ApplicationServices

// China Mobile Cloud Computer (移动云电脑) SPICE desktop viewer & launcher bundle IDs
private let viewerBundleID = "com.chinaMobile.SOHOCloudComputer"
private let launcherBundleID = "com.komect.soho"
private let viewerLogDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/移动云电脑")
private let ownLogPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/yidong-keepalive.log")

// MARK: - Keep-Alive Engine

enum KeepAliveOutcome {
    case delivered(pid: Int32, wid: Int)
    case viewerNotRunning
    case skippedActiveInUse(idleSec: Int)
    case noDisplayWindow(pid: Int32)
    case permissionDenied(pid: Int32, wid: Int)
    case failed(String)
}

final class KeepAliveEngine {
    static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }

    static func shortTime() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    static func appendLog(_ msg: String) {
        let line = "[\(timestamp())] \(msg)\n"
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: ownLogPath),
           let size = attrs[.size] as? UInt64, size > 1_048_576 {
            try? fm.removeItem(atPath: ownLogPath)
        }
        if !fm.fileExists(atPath: ownLogPath) {
            fm.createFile(atPath: ownLogPath, contents: Data(line.utf8))
        } else if let fh = FileHandle(forWritingAtPath: ownLogPath) {
            fh.seekToEndOfFile()
            fh.write(Data(line.utf8))
            try? fh.close()
        }
    }

    static func systemHIDIdleSeconds() -> Double {
        var iter: io_iterator_t = 0
        let match = IOServiceMatching("IOHIDSystem")
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else {
            return 0
        }
        defer { IOObjectRelease(iter) }
        let entry = IOIteratorNext(iter)
        guard entry != 0 else { return 0 }
        defer { IOObjectRelease(entry) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any],
              let idleNS = dict["HIDIdleTime"] as? UInt64 else {
            return 0
        }
        return Double(idleNS) / 1_000_000_000.0
    }

    static func runningViewer() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == viewerBundleID }
    }

    static func runningLaunchers() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == launcherBundleID }
    }

    static func runningAllCloudApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == viewerBundleID || $0.bundleIdentifier == launcherBundleID
        }
    }

    static func hasAccessibilityPermission() -> Bool {
        // AXIsProcessTrusted updates immediately after granting permission;
        // CGPreflightPostEventAccess is cached per-process until restart.
        AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    static func latestViewerLogFile() -> String? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: viewerLogDir) else { return nil }
        let candidates = items
            .filter { $0.hasPrefix("com.chinaMobile.SOHOCloudComputer") && $0.hasSuffix(".log") }
            .map { (viewerLogDir as NSString).appendingPathComponent($0) }
        return candidates.max { a, b in
            let da = (try? fm.attributesOfItem(atPath: a)[.modificationDate] as? Date) ?? .distantPast
            let db = (try? fm.attributesOfItem(atPath: b)[.modificationDate] as? Date) ?? .distantPast
            return da < db
        }
    }

    static func fileSize(_ path: String?) -> UInt64 {
        guard let path = path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64 else { return 0 }
        return size
    }

    static func checkDelivered(logPath: String?, offset: UInt64) -> Bool {
        guard let path = logPath,
              let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        fh.seek(toFileOffset: offset)
        let data = fh.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("stage=api_return")
    }

    /// Finds the main window bounds (layer 0, largest area) for a given PID.
    static func mainWindowInfo(pid: Int32, minWidth: Double = 600.0, minHeight: Double = 400.0) -> (wid: Int, bounds: CGRect)? {
        guard let winList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let candidates = winList.filter { info in
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let b = info[kCGWindowBounds as String] as? [String: Double],
                  let w = b["Width"], let h = b["Height"] else {
                return false
            }
            return w >= minWidth && h >= minHeight
        }
        guard let best = candidates.max(by: { a, b in
            let ba = a[kCGWindowBounds as String] as? [String: Double] ?? [:]
            let bb = b[kCGWindowBounds as String] as? [String: Double] ?? [:]
            return (ba["Width"] ?? 0) * (ba["Height"] ?? 0) < (bb["Width"] ?? 0) * (bb["Height"] ?? 0)
        }),
        let wid = best[kCGWindowNumber as String] as? Int,
        let b = best[kCGWindowBounds as String] as? [String: Double] else {
            return nil
        }
        let rect = CGRect(
            x: b["X"] ?? 0,
            y: b["Y"] ?? 0,
            width: b["Width"] ?? 0,
            height: b["Height"] ?? 0
        )
        return (wid, rect)
    }

    /// Searches the Electron launcher's Accessibility tree for a "连接" / "开机" button center point.
    static func findLauncherConnectButtonCenterAX(pid: Int32, windowBounds: CGRect) -> (element: AXUIElement, center: CGPoint)? {
        let axApp = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
            var val: AnyObject?
            return AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success ? val : nil
        }

        func frameOf(_ el: AXUIElement) -> CGRect? {
            var pos = CGPoint.zero
            var size = CGSize.zero
            guard let pv = axAttr(el, kAXPositionAttribute),
                  let sv = axAttr(el, kAXSizeAttribute),
                  AXValueGetValue(pv as! AXValue, .cgPoint, &pos),
                  AXValueGetValue(sv as! AXValue, .cgSize, &size),
                  size.width > 10, size.height > 10 else {
                return nil
            }
            return CGRect(origin: pos, size: size)
        }

        var found: (AXUIElement, CGPoint)?
        var visited = 0

        func walk(_ el: AXUIElement, depth: Int) {
            if found != nil || depth > 22 || visited > 400 { return }
            visited += 1

            let title = (axAttr(el, kAXTitleAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = (axAttr(el, kAXDescriptionAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let val = (axAttr(el, kAXValueAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let texts = [title, desc, val].filter { !$0.isEmpty }

            let isConnect = texts.contains { t in
                t == "连接" || t == "→ 连接" || t == "立即连接" || t == "开机" || t == "唤醒"
            }

            if isConnect, let rect = frameOf(el) {
                let center = CGPoint(x: rect.midX, y: rect.midY)
                if windowBounds.contains(center) {
                    found = (el, center)
                    return
                }
            }

            if let children = axAttr(el, kAXChildrenAttribute) as? [AXUIElement] {
                for child in children {
                    walk(child, depth: depth + 1)
                    if found != nil { return }
                }
            }
        }

        if let wins = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
            for w in wins {
                walk(w, depth: 0)
                if found != nil { break }
            }
        }
        return found
    }

    /// Sends a real foreground left-click at screen coordinates (used when clicking the launcher's "连接" button).
    static func performForegroundClick(at point: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
        usleep(60_000)
        if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.post(tap: .cghidEventTap)
        }
        usleep(70_000)
        if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.post(tap: .cghidEventTap)
        }
    }

    /// Clicks the "连接" button inside the 移动云电脑 launcher window.
    /// Prefers AX tree lookup; falls back to the measured button center (16.6%, 38.1%) in the fixed 1122x653 launcher.
    static func clickLauncherConnectButton(launcher: NSRunningApplication) -> Bool {
        let pid = launcher.processIdentifier
        guard let win = mainWindowInfo(pid: pid, minWidth: 800, minHeight: 450) else {
            return false
        }

        DispatchQueue.main.sync {
            if #available(macOS 14.0, *) {
                launcher.activate()
            } else {
                launcher.activate(options: [.activateIgnoringOtherApps])
            }
        }
        usleep(350_000)

        // Re-read bounds in case activating moved/restored the window
        let rect = mainWindowInfo(pid: pid, minWidth: 800, minHeight: 450)?.bounds ?? win.bounds

        // Stage 1: Try Accessibility tree first
        if let axHit = findLauncherConnectButtonCenterAX(pid: pid, windowBounds: rect) {
            let pressErr = AXUIElementPerformAction(axHit.element, kAXPressAction as CFString)
            if pressErr != .success {
                performForegroundClick(at: axHit.center)
            }
            appendLog("auto-connect clicked via AX at (\(Int(axHit.center.x)), \(Int(axHit.center.y)))")
            return true
        }

        // Stage 2: Exact relative fallback for the fixed 1122x653 launcher's first card "连接" pill button
        let fallbackPt = CGPoint(
            x: rect.origin.x + rect.size.width * 0.166,
            y: rect.origin.y + rect.size.height * 0.381
        )
        performForegroundClick(at: fallbackPt)
        appendLog("auto-connect clicked via window coords at (\(Int(fallbackPt.x)), \(Int(fallbackPt.y))) in bounds \(rect)")
        return true
    }

    /// Dispatches zero-side-effect background SPICE keep-alive events to the cloud desktop window.
    /// Safe to call from a background worker queue.
    static func performKeepAlive(force: Bool = false) -> KeepAliveOutcome {
        guard let app = runningViewer() else {
            return .viewerNotRunning
        }
        let pid = app.processIdentifier

        // Skip if user is actively operating the cloud desktop in the foreground
        if app.isActive && !force {
            let idleSec = Int(systemHIDIdleSeconds())
            if idleSec < 120 {
                return .skippedActiveInUse(idleSec: idleSec)
            }
        }

        guard let winList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            appendLog("error: CGWindowListCopyWindowInfo failed (pid=\(pid))")
            return .failed("无法获取窗口列表")
        }

        // Locate the main display window (layer 0, largest area, excluding floating toolbars)
        let candidateWins = winList.filter { info in
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Double],
                  let w = bounds["Width"], let h = bounds["Height"] else {
                return false
            }
            return w >= 600.0 && h >= 400.0
        }

        guard let mainWin = candidateWins.max(by: { a, b in
            let ba = a[kCGWindowBounds as String] as? [String: Double] ?? [:]
            let bb = b[kCGWindowBounds as String] as? [String: Double] ?? [:]
            return (ba["Width"] ?? 0) * (ba["Height"] ?? 0) < (bb["Width"] ?? 0) * (bb["Height"] ?? 0)
        }),
        let wid = mainWin[kCGWindowNumber as String] as? Int,
        let bounds = mainWin[kCGWindowBounds as String] as? [String: Double] else {
            return .noDisplayWindow(pid: pid)
        }

        let bx = bounds["X"] ?? 0.0
        let by = bounds["Y"] ?? 0.0
        let bw = bounds["Width"] ?? 1728.0

        // Target the blank area on the left side of the Windows taskbar (view.y = 20pt from bottom)
        let pt1 = NSPoint(x: bx + round(bw * 0.20), y: 20.0 + by)
        let pt2 = NSPoint(x: bx + round(bw * 0.20) + 2.0, y: 20.0 + by)

        let logBefore = latestViewerLogFile()
        let offsetBefore = fileSize(logBefore)

        func postEvent(_ type: NSEvent.EventType, at pt: NSPoint) {
            guard let nsEv = NSEvent.mouseEvent(
                with: type,
                location: pt,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: wid,
                context: nil,
                eventNumber: 0,
                clickCount: 0,
                pressure: 0.0
            ), let cgEv = nsEv.cgEvent else { return }
            cgEv.setIntegerValueField(CGEventField(rawValue: 40)!, value: Int64(pid)) // kCGEventTargetUnixProcessID
            cgEv.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(wid)) // kCGMouseEventWindowUnderMousePointer
            cgEv.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(wid)) // kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent
            cgEv.postToPid(pid)
        }

        // 1. otherMouseDragged -> SPICE kind=absolute, button=0 (moves cursor 2px without pressing any button)
        // 2. standalone leftMouseUp -> SPICE kind=up, button=1 (never triggers click-to-activate or clicks links)
        postEvent(.otherMouseDragged, at: pt1)
        usleep(40_000)
        postEvent(.otherMouseDragged, at: pt2)
        usleep(40_000)
        postEvent(.leftMouseUp, at: pt2)
        usleep(40_000)
        postEvent(.otherMouseDragged, at: pt1)

        usleep(300_000)
        let delivered = checkDelivered(logPath: logBefore, offset: offsetBefore)
        let postPerm = CGPreflightPostEventAccess()
        let axPerm = AXIsProcessTrusted()

        appendLog("keepalive pid=\(pid) wid=\(wid) active=\(app.isActive) delivered=\(delivered) postPerm=\(postPerm) axPerm=\(axPerm)")

        if delivered {
            return .delivered(pid: pid, wid: wid)
        } else if !postPerm || !axPerm {
            return .permissionDenied(pid: pid, wid: wid)
        } else {
            return .failed("事件已发送但未在日志确认")
        }
    }
}

// MARK: - View Model

final class KeepAliveStore: ObservableObject {
    @Published var isEnabled: Bool = true {
        didSet {
            if isEnabled {
                scheduleNext(fromNow: Double(intervalMinutes * 60))
                triggerNow(force: false)
            } else {
                nextTriggerDate = nil
                countdownText = "已关闭"
                KeepAliveEngine.appendLog("monitor paused by user")
            }
        }
    }

    @Published var intervalMinutes: Int = 10 {
        didSet {
            if isEnabled {
                scheduleNext(fromNow: Double(intervalMinutes * 60))
            }
        }
    }

    @Published var autoConnectOnOpen: Bool = {
        if UserDefaults.standard.object(forKey: "autoConnectOnOpen") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "autoConnectOnOpen")
    }() {
        didSet {
            UserDefaults.standard.set(autoConnectOnOpen, forKey: "autoConnectOnOpen")
        }
    }

    @Published var viewerRunning: Bool = false
    @Published var launcherRunning: Bool = false
    @Published var viewerPID: Int32? = nil
    @Published var hasPermission: Bool = false
    @Published var isBusy: Bool = false
    @Published var isConnectingCloudApp: Bool = false
    @Published var isClosingCloudApp: Bool = false
    @Published var lastStatusText: String = "尚未触发"
    @Published var lastSuccess: Bool? = nil
    @Published var countdownText: String = "10:00"
    @Published var deliveredCount: Int = 0

    var anyCloudAppRunning: Bool {
        viewerRunning || launcherRunning
    }

    private var nextTriggerDate: Date?
    private var heartbeatTimer: Timer?
    private var autoConnectedLauncherPID: Int32?
    private let workQueue = DispatchQueue(label: "com.yidongkeepalive.app.worker", qos: .userInitiated)

    init() {
        // Don't hijack an already-open launcher on app startup; trigger when user clicks "打开并连接" or newly launches 移动云电脑
        autoConnectedLauncherPID = KeepAliveEngine.runningLaunchers().first?.processIdentifier
        refreshSystemState()
        scheduleNext(fromNow: Double(intervalMinutes * 60))

        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self, self.isEnabled else { return }
            self.triggerNow(force: false)
        }
    }

    func stopAll() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        KeepAliveEngine.appendLog("app closed: monitor stopped")
    }

    func scheduleNext(fromNow seconds: Double) {
        nextTriggerDate = Date().addingTimeInterval(seconds)
        updateCountdown()
    }

    private func refreshSystemState() {
        if let app = KeepAliveEngine.runningViewer() {
            viewerRunning = true
            viewerPID = app.processIdentifier
        } else {
            viewerRunning = false
            viewerPID = nil
        }
        let launchers = KeepAliveEngine.runningLaunchers()
        let wasLauncherRunning = launcherRunning
        launcherRunning = !launchers.isEmpty
        if !launcherRunning {
            autoConnectedLauncherPID = nil
        }
        hasPermission = KeepAliveEngine.hasAccessibilityPermission()

        // If the user opened 移动云电脑.app externally while auto-connect is ON, auto-click "连接" once per launcher PID
        if autoConnectOnOpen,
           !wasLauncherRunning,
           let launcher = launchers.first,
           !viewerRunning,
           !isConnectingCloudApp,
           !isClosingCloudApp,
           autoConnectedLauncherPID != launcher.processIdentifier {
            autoConnectedLauncherPID = launcher.processIdentifier
            autoConnectExistingOrLaunching(waitInitialSeconds: 3.0)
        }
    }

    private func updateCountdown() {
        guard isEnabled else {
            countdownText = "已关闭"
            return
        }
        guard viewerRunning else {
            countdownText = "等待云电脑启动"
            return
        }
        guard let target = nextTriggerDate else {
            countdownText = "--:--"
            return
        }
        let remain = max(0, Int(ceil(target.timeIntervalSinceNow)))
        countdownText = String(format: "%02d:%02d", remain / 60, remain % 60)
    }

    private func tick() {
        refreshSystemState()
        updateCountdown()

        guard isEnabled, !isBusy, let target = nextTriggerDate else { return }
        if Date() >= target {
            scheduleNext(fromNow: Double(intervalMinutes * 60))
            if viewerRunning {
                triggerNow(force: false)
            }
        }
    }

    func triggerNow(force: Bool) {
        guard !isBusy else { return }
        refreshSystemState()
        guard viewerRunning else {
            lastStatusText = "\(KeepAliveEngine.shortTime()) 云电脑未运行，已跳过"
            lastSuccess = nil
            return
        }

        isBusy = true
        workQueue.async { [weak self] in
            let outcome = KeepAliveEngine.performKeepAlive(force: force)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isBusy = false
                self.refreshSystemState()
                let t = KeepAliveEngine.shortTime()
                switch outcome {
                case .delivered:
                    self.deliveredCount += 1
                    self.lastStatusText = "\(t) 保活成功（第 \(self.deliveredCount) 次）"
                    self.lastSuccess = true
                    if self.isEnabled {
                        self.scheduleNext(fromNow: Double(self.intervalMinutes * 60))
                    }
                case .viewerNotRunning:
                    self.lastStatusText = "\(t) 云电脑未运行，已跳过"
                    self.lastSuccess = nil
                case .skippedActiveInUse:
                    self.lastStatusText = "\(t) 正在前台使用，已跳过"
                    self.lastSuccess = true
                case .noDisplayWindow:
                    self.lastStatusText = "\(t) 未检测到云桌面窗口"
                    self.lastSuccess = false
                case .permissionDenied:
                    self.lastStatusText = "\(t) 缺少辅助功能权限"
                    self.lastSuccess = false
                case .failed(let msg):
                    self.lastStatusText = "\(t) \(msg)"
                    self.lastSuccess = false
                }
            }
        }
    }

    func openCloudComputerApp() {
        if let viewer = KeepAliveEngine.runningViewer() {
            if #available(macOS 14.0, *) {
                viewer.activate()
            } else {
                viewer.activate(options: [.activateIgnoringOtherApps])
            }
            return
        }

        let launcherAlreadyRunning = !KeepAliveEngine.runningLaunchers().isEmpty
        if let launcher = KeepAliveEngine.runningLaunchers().first {
            if #available(macOS 14.0, *) {
                launcher.activate()
            } else {
                launcher.activate(options: [.activateIgnoringOtherApps])
            }
            if autoConnectOnOpen {
                autoConnectedLauncherPID = launcher.processIdentifier
                autoConnectExistingOrLaunching(waitInitialSeconds: 0.6)
            }
            return
        }

        let candidates = [
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications/移动云电脑.app"),
            "/Applications/移动云电脑.app"
        ]
        var launched = false
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config, completionHandler: nil)
            launched = true
            break
        }
        if !launched, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: launcherBundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
            launched = true
        }

        guard launched else {
            lastStatusText = "\(KeepAliveEngine.shortTime()) 未找到移动云电脑.app"
            lastSuccess = false
            return
        }

        if autoConnectOnOpen {
            autoConnectExistingOrLaunching(waitInitialSeconds: launcherAlreadyRunning ? 0.6 : 2.8)
        } else {
            lastStatusText = "\(KeepAliveEngine.shortTime()) 正在打开移动云电脑…"
            lastSuccess = nil
        }
    }

    private func autoConnectExistingOrLaunching(waitInitialSeconds: Double) {
        guard !isConnectingCloudApp else { return }
        if !KeepAliveEngine.hasAccessibilityPermission() {
            lastStatusText = "\(KeepAliveEngine.shortTime()) 已打开客户端（自动连接需先授权）"
            lastSuccess = false
            return
        }

        isConnectingCloudApp = true
        lastStatusText = "\(KeepAliveEngine.shortTime()) 正在自动连接云电脑…"
        lastSuccess = nil

        workQueue.async { [weak self] in
            // 1. Wait up to 15s for launcher process & main 1122x653 window to appear
            var launcherApp: NSRunningApplication?
            for _ in 0..<30 {
                if KeepAliveEngine.runningViewer() != nil {
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.isConnectingCloudApp = false
                        self.refreshSystemState()
                        self.lastStatusText = "\(KeepAliveEngine.shortTime()) 云电脑已连接"
                        self.lastSuccess = true
                    }
                    return
                }
                if let app = KeepAliveEngine.runningLaunchers().first,
                   KeepAliveEngine.mainWindowInfo(pid: app.processIdentifier, minWidth: 800, minHeight: 450) != nil {
                    launcherApp = app
                    break
                }
                usleep(500_000)
            }

            guard let launcher = launcherApp else {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.isConnectingCloudApp = false
                    self.refreshSystemState()
                    self.lastStatusText = "\(KeepAliveEngine.shortTime()) 等待启动器窗口超时"
                    self.lastSuccess = false
                }
                return
            }

            DispatchQueue.main.async {
                self?.autoConnectedLauncherPID = launcher.processIdentifier
            }

            // 2. Wait briefly for Electron cloud PC list to finish rendering
            if waitInitialSeconds > 0 {
                usleep(useconds_t(waitInitialSeconds * 1_000_000))
            }

            // 3. Try clicking "连接" (up to 2 attempts in case cold start loaded the card list slowly)
            var connected = false
            for attempt in 1...2 {
                if KeepAliveEngine.runningViewer() != nil {
                    connected = true
                    break
                }
                if launcher.isTerminated { break }

                _ = KeepAliveEngine.clickLauncherConnectButton(launcher: launcher)

                // Wait up to 6s per attempt for the SPICE desktop viewer process to spawn
                let waitTicks = attempt == 1 ? 12 : 16
                for _ in 0..<waitTicks {
                    usleep(500_000)
                    if KeepAliveEngine.runningViewer() != nil {
                        connected = true
                        break
                    }
                }
                if connected { break }
            }

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isConnectingCloudApp = false
                self.refreshSystemState()
                let t = KeepAliveEngine.shortTime()
                if connected {
                    self.lastStatusText = "\(t) 已自动连接云电脑"
                    self.lastSuccess = true
                    if self.isEnabled {
                        self.scheduleNext(fromNow: Double(self.intervalMinutes * 60))
                    }
                } else {
                    self.lastStatusText = "\(t) 已点连接，请确认登录或云电脑状态"
                    self.lastSuccess = nil
                }
            }
        }
    }

    func closeCloudComputerApp() {
        guard !isClosingCloudApp else { return }
        let targets = KeepAliveEngine.runningAllCloudApps()
        guard !targets.isEmpty else {
            refreshSystemState()
            return
        }

        isClosingCloudApp = true
        autoConnectedLauncherPID = nil
        KeepAliveEngine.appendLog("closing 移动云电脑 (\(targets.count) process(es))")

        // First request graceful termination (viewer first, then launcher)
        let ordered = targets.sorted { a, _ in a.bundleIdentifier == viewerBundleID }
        for app in ordered {
            app.terminate()
        }

        workQueue.async { [weak self] in
            // Wait up to 1.5s for graceful exit, then forceTerminate any leftover cloud client process
            for _ in 0..<10 {
                usleep(150_000)
                if KeepAliveEngine.runningAllCloudApps().isEmpty {
                    break
                }
            }
            let remaining = KeepAliveEngine.runningAllCloudApps()
            for app in remaining {
                app.forceTerminate()
            }
            if !remaining.isEmpty {
                usleep(300_000)
            }
            let stillRunning = !KeepAliveEngine.runningAllCloudApps().isEmpty
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isClosingCloudApp = false
                self.refreshSystemState()
                let t = KeepAliveEngine.shortTime()
                if stillRunning {
                    self.lastStatusText = "\(t) 关闭移动云电脑未完全退出"
                    self.lastSuccess = false
                } else {
                    self.lastStatusText = "\(t) 已关闭移动云电脑"
                    self.lastSuccess = true
                    KeepAliveEngine.appendLog("移动云电脑 closed cleanly")
                }
            }
        }
    }

    func openAccessibilitySettings() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - SwiftUI View

struct ContentView: View {
    @ObservedObject var store: KeepAliveStore

    var body: some View {
        VStack(spacing: 14) {
            // Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(store.isEnabled ? Color.green.opacity(0.15) : Color.secondary.opacity(0.12))
                        .frame(width: 40, height: 40)
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(store.isEnabled ? .green : .secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("移动云电脑保活")
                        .font(.system(size: 15, weight: .semibold))
                    Text("后台静默保活 · 防 30 分钟无操作断开")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            // Main On/Off Switch Card
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.isEnabled ? Color.green : Color.gray.opacity(0.5))
                            .frame(width: 8, height: 8)
                        Text(store.isEnabled ? "监控已开启" : "监控已关闭")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    Text(store.isEnabled ? "仅在移动云电脑运行时自动保活" : "已暂停定时检测，不会发送任何事件")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: $store.isEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )

            // Live Status Card
            VStack(spacing: 9) {
                HStack {
                    Text("云电脑进程")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(store.viewerRunning ? Color.green : (store.launcherRunning ? Color.orange : Color.gray.opacity(0.45)))
                            .frame(width: 7, height: 7)
                        if let pid = store.viewerPID, store.viewerRunning {
                            Text("运行中 (PID \(String(pid)))")
                                .font(.system(size: 12, weight: .medium))
                        } else if store.launcherRunning {
                            Text("启动器运行中（未连桌面）")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        } else {
                            Text("未启动（自动跳过）")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Divider()

                HStack {
                    Text("辅助功能权限")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    if store.hasPermission {
                        Label("已授权", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.green)
                    } else {
                        HStack(spacing: 6) {
                            Label("需重新勾选", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.orange)
                            Button("去设置") {
                                store.openAccessibilitySettings()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Divider()

                HStack {
                    Text("检测间隔")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    Picker("", selection: $store.intervalMinutes) {
                        Text("5 分钟").tag(5)
                        Text("10 分钟").tag(10)
                        Text("15 分钟").tag(15)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 84)
                    .controlSize(.small)

                    Text("· 下次 \(store.countdownText)")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundColor(.secondary)
                }

                Divider()

                HStack {
                    Text("打开后自动连接")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    Toggle("", isOn: $store.autoConnectOnOpen)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                }

                Divider()

                HStack {
                    Text("最近状态")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(store.lastStatusText)
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundColor(
                            store.lastSuccess == true ? .primary :
                            (store.lastSuccess == false ? .orange : .secondary)
                        )
                        .lineLimit(1)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )

            // Keep-alive manual trigger button
            Button(action: { store.triggerNow(force: true) }) {
                if store.isBusy {
                    ProgressView()
                        .scaleEffect(0.6)
                        .frame(maxWidth: .infinity, minHeight: 16)
                } else {
                    Label("立即保活一次", systemImage: "bolt.fill")
                        .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.regular)
            .disabled(!store.viewerRunning || store.isBusy)

            // Bottom Cloud PC Open / Close buttons
            HStack(spacing: 10) {
                Button(action: { store.openCloudComputerApp() }) {
                    if store.isConnectingCloudApp {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.55)
                            Text("正在连接…")
                        }
                        .frame(maxWidth: .infinity, minHeight: 16)
                    } else {
                        Label(
                            store.viewerRunning ? "切到移动云电脑" : (store.autoConnectOnOpen ? "打开并连接云电脑" : "打开移动云电脑"),
                            systemImage: "play.circle"
                        )
                        .frame(maxWidth: .infinity)
                    }
                }
                .controlSize(.regular)
                .disabled(store.isConnectingCloudApp || store.isClosingCloudApp)

                Button(role: .destructive, action: { store.closeCloudComputerApp() }) {
                    if store.isClosingCloudApp {
                        ProgressView()
                            .scaleEffect(0.6)
                            .frame(maxWidth: .infinity, minHeight: 16)
                    } else {
                        Label("关闭移动云电脑", systemImage: "power")
                            .frame(maxWidth: .infinity)
                    }
                }
                .controlSize(.regular)
                .disabled(!store.anyCloudAppRunning || store.isClosingCloudApp)
            }

            // Footer
            Text("关闭本窗口即完全停止监控")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(16)
        .frame(width: 370)
    }
}

// MARK: - AppDelegate & Entry Point

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    let store = KeepAliveStore()

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu (enables ⌘H and ⌘Q)
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        let appName = "移动云电脑保活"
        appMenu.addItem(withTitle: "隐藏 \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出 \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // Window menu (enables ⌘W and ⌘M)
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        let contentView = ContentView(store: store)
        let hosting = NSHostingView(rootView: contentView)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let fitSize = hosting.fittingSize
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: max(370, fitSize.width), height: max(300, fitSize.height)),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "移动云电脑保活"
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.stopAll()
    }
}

// Optional headless CLI flags for scripting / diagnostics
let cliArgs = Set(CommandLine.arguments.dropFirst())
if cliArgs.contains("--check-perms") {
    let postPerm = CGPreflightPostEventAccess()
    let axPerm = AXIsProcessTrusted()
    print("[\(KeepAliveEngine.timestamp())] check-perms postPerm=\(postPerm) axPerm=\(axPerm)")
    exit(postPerm ? 0 : 3)
} else if cliArgs.contains("--once") {
    let outcome = KeepAliveEngine.performKeepAlive(force: cliArgs.contains("--force"))
    print("outcome=\(outcome)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
