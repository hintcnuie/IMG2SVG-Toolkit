// IMG2SVG Toolkit — macOS 菜单栏外壳
// 双击启动 → 后台拉起 llama-server + 网页 → 点托盘图标弹出原生窗口（内嵌 WKWebView）
// 关窗 = 只隐藏；右键托盘 → 退出（卸载模型）
import AppKit
import WebKit

let webPort = 8000
let pageURL = URL(string: "http://127.0.0.1:\(webPort)/")!

/// 简单文件日志（双击启动时 stdout 不可见，排查问题看 logs/app.log）
func logLine(_ s: String) {
    let root = projectRoot()
    let dir = root + "/logs"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/app.log"
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    let line = "[\(f.string(from: Date()))] \(s)\n"
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

/// 项目根目录：优先读 Bundle 里的 home.txt（构建时写入），否则按 bundle 位置推断
func projectRoot() -> String {
    if let p = Bundle.main.path(forResource: "home", ofType: "txt"),
       let s = try? String(contentsOfFile: p, encoding: .utf8) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
    }
    let macapp = (Bundle.main.bundlePath as NSString).deletingLastPathComponent
    return (macapp as NSString).deletingLastPathComponent
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private var webView: WKWebView?
    private var menu: NSMenu!
    private var statusLine: NSMenuItem!
    private var server: Process?
    private let root = projectRoot()
    private var pollTimer: Timer?
    private var ticks = 0

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)          // 不占 Dock
        logLine("launch  root=\(root)  bundle=\(Bundle.main.bundlePath)")
        buildMenu()
        buildStatusItem()
        logLine("statusItem built: \(statusItem != nil), button=\(statusItem?.button != nil)")
        boot()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopBackend()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)                            // 关窗只是隐藏，不退出
        return false
    }

    // MARK: - 托盘

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        let img = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: "IMG2SVG")
        img?.isTemplate = true
        button.image = img
        button.title = img == nil ? "SVG" : ""
        button.toolTip = "IMG2SVG Toolkit（左键打开界面，右键菜单）"
        button.target = self
        button.action = #selector(statusClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func statusClicked(_ sender: Any?) {
        let isRight = NSApp.currentEvent?.type == .rightMouseUp
        let isCtrl = NSApp.currentEvent?.modifierFlags.contains(.control) ?? false
        if isRight || isCtrl {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil                       // 交还给左键点击
        } else {
            toggleWindow()
        }
    }

    private func buildMenu() {
        menu = NSMenu()
        menu.addItem(withTitle: "打开界面", action: #selector(showWindowAction), keyEquivalent: "o").target = self
        menu.addItem(withTitle: "在浏览器中打开", action: #selector(openInBrowser), keyEquivalent: "").target = self
        menu.addItem(withTitle: "重新加载页面", action: #selector(reloadPage), keyEquivalent: "r").target = self
        menu.addItem(.separator())
        statusLine = NSMenuItem(title: "后端：启动中…", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出（卸载模型）", action: #selector(quitAction), keyEquivalent: "q").target = self
    }

    // MARK: - 窗口

    private func buildWindow() {
        let rect = NSRect(x: 0, y: 0, width: 1280, height: 860)
        let w = NSWindow(contentRect: rect,
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "IMG2SVG Toolkit · 图片 → 可编辑 SVG"
        w.titlebarAppearsTransparent = false
        w.minSize = NSSize(width: 960, height: 640)
        w.delegate = self
        w.center()
        w.setFrameAutosaveName("IMG2SVGMainWindow")

        let cfg = WKWebViewConfiguration()
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let web = WKWebView(frame: rect, configuration: cfg)
        web.autoresizingMask = [.width, .height]
        web.setValue(false, forKey: "drawsBackground")
        w.contentView = web

        window = w
        webView = web
    }

    private func toggleWindow() {
        guard let w = window else { return }
        if w.isVisible && w.isKeyWindow {
            w.orderOut(nil)
        } else {
            showWindow()
        }
    }

    private func showWindow() {
        if window == nil { buildWindow() }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()                   // 即使当前是别的 App 在前台也弹到最上层
        logLine("showWindow called, visible=\(window?.isVisible ?? false), active=\(NSApp.isActive), frame=\(window?.frame ?? .zero)")
    }

    @objc private func showWindowAction() { showWindow() }

    @objc private func openInBrowser() {
        NSWorkspace.shared.open(pageURL)
    }

    @objc private func reloadPage() {
        webView?.load(URLRequest(url: pageURL))
    }

    // MARK: - 后端

    private func boot() {
        setStatus("后端：检查中…")
        checkHealth { [weak self] alive in
            guard let self else { return }
            if alive {
                self.setStatus("后端：运行中")
                self.loadPage()
                self.showWindow()
            } else {
                self.startBackend()
            }
        }
    }

    private func checkHealth(_ done: @escaping (Bool) -> Void) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(webPort)/api/health")!)
        req.timeoutInterval = 2
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            logLine("health -> \(code)")
            DispatchQueue.main.async { done(code == 200) }
        }.resume()
    }

    private func startBackend() {
        let script = root + "/run.sh"
        guard FileManager.default.isExecutableFile(atPath: script) else {
            alert("找不到启动脚本：\n\(script)\n\n请确认 IMG2SVG.app 放在项目目录的 macapp/ 下。")
            setStatus("后端：启动失败（缺 run.sh）")
            return
        }
        setStatus("后端：启动中（首次加载模型约 15 秒）…")

        let logDir = root + "/logs"
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logPath = logDir + "/tray.log"
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let handle = FileHandle(forWritingAtPath: logPath)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-lc", "exec \"\(script)\""]
        p.currentDirectoryURL = URL(fileURLWithPath: root)
        if let h = handle { p.standardOutput = h; p.standardError = h }
        p.terminationHandler = { proc in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.server === proc else { return }
                self.server = nil
                self.setStatus("后端：已停止")
            }
        }
        do {
            try p.run()
            server = p
        } catch {
            alert("启动后端失败：\(error.localizedDescription)")
            setStatus("后端：启动失败")
            return
        }

        ticks = 0
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.ticks += 1
            self.checkHealth { alive in
                if alive {
                    timer.invalidate()
                    self.setStatus("后端：运行中")
                    self.loadPage()
                    if self.window?.isVisible != true { self.showWindow() }
                    self.maybeAutotest()
                } else if self.ticks > 120 {            // 约 3 分钟还没起来就放弃
                    timer.invalidate()
                    self.setStatus("后端：启动超时（见 logs/tray.log）")
                }
            }
        }
    }

    // MARK: - 自检（IMG2SVG_AUTOTEST=1 时启动后自动跑一遍开关窗与退出清理）

    private var autotestDone = false

    private func maybeAutotest() {
        guard !autotestDone,
              ProcessInfo.processInfo.environment["IMG2SVG_AUTOTEST"] == "1" else { return }
        autotestDone = true
        logLine("autotest: 窗口已显示，2 秒后模拟关闭")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.webView?.evaluateJavaScript("document.title + ' | 元素数=' + document.querySelectorAll('*').length") { result, err in
                logLine("autotest: 页面探测 -> \(result ?? "nil") err=\(err?.localizedDescription ?? "none")")
            }
            self.window?.performClose(nil)                   // 走 windowShouldClose
            logLine("autotest: 关窗后 visible=\(self.window?.isVisible ?? false) 进程存活=\(self.server?.isRunning ?? false)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                logLine("autotest: 触发退出（卸载模型）")
                self.quitAction()
            }
        }
    }

    private func loadPage() {
        if window == nil { buildWindow() }
        webView?.load(URLRequest(url: pageURL))
    }

    private func stopBackend() {
        pollTimer?.invalidate()
        // 先礼后兵：SIGTERM 给 run.sh，它的 trap 会顺带杀掉两个子进程
        if let p = server, p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(2.0)
            while p.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        // 兜底：按 pid 文件 + 精确路径清理，确保显存/端口释放
        for f in ["\(root)/logs/llama.pid", "\(root)/logs/web.pid"] {
            if let s = try? String(contentsOfFile: f, encoding: .utf8),
               let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
                kill(pid, SIGTERM)
            }
        }
        shell("pkill -f '\(root)/llama.cpp/build/bin/llama-server' >/dev/null 2>&1; true")
        shell("pkill -f 'uvicorn app:app' >/dev/null 2>&1; true")
        Thread.sleep(forTimeInterval: 0.4)
    }

    private func shell(_ cmd: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", cmd]
        try? p.run()
    }

    @objc private func quitAction() {
        setStatus("正在退出，卸载模型…")
        stopBackend()
        NSApp.terminate(nil)
    }

    // MARK: - 小工具

    private func setStatus(_ text: String) {
        statusLine?.title = text
    }

    private func alert(_ msg: String) {
        let a = NSAlert()
        a.messageText = "IMG2SVG Toolkit"
        a.informativeText = msg
        a.alertStyle = .warning
        a.addButton(withTitle: "好")
        a.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()