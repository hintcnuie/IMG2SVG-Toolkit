// IMG2SVG Toolkit — macOS 菜单栏外壳
// 双击启动 → 已有实例就唤醒它，没有才冷启动（拉起 llama-server + 网页）
// 点托盘图标弹出原生窗口（内嵌 WKWebView）；关窗 = 只隐藏；右键托盘 → 退出（卸载模型）
import AppKit
import WebKit
import UniformTypeIdentifiers

let webPort = 8000
let pageURL = URL(string: "http://127.0.0.1:\(webPort)/")!
let activateNote = Notification.Name("com.hintcnuie.img2svg.activate")   // 单例：唤醒已有实例
let bundleID = "com.hintcnuie.img2svg"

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

/// 项目根目录：home.txt（打包时写入）→ bundle 上溯 → 常见安装位置
func projectRoot() -> String {
    var candidates: [String] = []
    if let p = Bundle.main.path(forResource: "home", ofType: "txt"),
       let s = try? String(contentsOfFile: p, encoding: .utf8) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { candidates.append(t) }
    }
    candidates.append(((Bundle.main.bundlePath as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent)
    candidates.append(NSHomeDirectory() + "/Documents/dev/IMG2SVG-Toolkit")
    candidates.append(NSHomeDirectory() + "/IMG2SVG-Toolkit")
    for c in candidates where FileManager.default.fileExists(atPath: c + "/run.sh") {
        return c
    }
    return candidates[0]
}

/// 单例锁：flock 独占，进程退出（含崩溃）自动释放，不会留下死锁
private var lockFD: Int32 = -1

func acquireSingletonLock() -> Bool {
    let dir = NSHomeDirectory() + "/Library/Application Support/IMG2SVG"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/instance.lock"
    lockFD = open(path, O_CREAT | O_RDWR, 0o644)
    if lockFD < 0 { return true }                     // 打不开锁文件时不要挡住启动
    if flock(lockFD, LOCK_EX | LOCK_NB) == 0 {
        ftruncate(lockFD, 0)
        let s = "\(getpid())\n"
        _ = s.withCString { write(lockFD, $0, strlen($0)) }
        return true
    }
    return false                                      // 已持有 → 本进程是第二个实例
}

/// 唤醒已在运行的实例：先发通知让它弹窗，再让系统把它切到前台
func activateRunningInstance() {
    DistributedNotificationCenter.default().postNotificationName(
        activateNote, object: nil, userInfo: nil, deliverImmediately: true)
    let me = ProcessInfo.processInfo.processIdentifier
    if let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .first(where: { $0.processIdentifier != me }) {
        other.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        logLine("已有实例 pid=\(other.processIdentifier)，已请求它弹窗，本进程退出")
    } else {
        logLine("已有实例持有锁但未找到进程，本进程退出")
    }
    usleep(200_000)                                   // 给通知一点送达时间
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
    private var didStartBackend = false              // 后端是本进程拉起的才由本进程负责关掉
    private var quitItem: NSMenuItem!
    private var openPanelBusy = false                // 文件选择面板防重入

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)          // 不占 Dock
        logLine("launch  pid=\(ProcessInfo.processInfo.processIdentifier)  root=\(root)  bundle=\(Bundle.main.bundlePath)")
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(onActivateNote), name: activateNote, object: nil)
        buildMenu()
        buildStatusItem()
        logLine("statusItem built: \(statusItem != nil), button=\(statusItem?.button != nil)")
        // 先把窗口亮出来：一是让用户看到「正在启动」，二是系统若弹「访问文稿文件夹」授权框，得有前台窗口才看得见
        buildWindow()
        showSplash()
        showWindow()
        boot()
    }

    /// 启动中的占位页（后端还没起来，不能直接 load 网页）
    private func showSplash() {
        let splash = """
        <!doctype html><meta charset="utf-8">
        <style>
          html,body{height:100%;margin:0}
          body{display:flex;align-items:center;justify-content:center;flex-direction:column;gap:14px;
               background:#0f131b;color:#c7d2e5;font:14px -apple-system,"PingFang SC",sans-serif}
          .bar{width:220px;height:3px;border-radius:2px;background:#222b3a;overflow:hidden}
          .bar i{display:block;width:40%;height:100%;background:linear-gradient(90deg,#5b9cff,#8f6bff);
                 animation:go 1.1s ease-in-out infinite}
          @keyframes go{0%{transform:translateX(-100%)}100%{transform:translateX(250%)}}
          .t{font-size:12px;color:#7d879b}
        </style>
        <div>正在启动本地推理服务…</div>
        <div class="bar"><i></i></div>
        <div class="t">首次加载模型约 10~15 秒，之后都很快</div>
        """
        webView?.loadHTMLString(splash, baseURL: nil)
    }

    /// 另一个实例启动时发来的「把窗口亮出来」
    @objc private func onActivateNote(_ note: Notification) {
        logLine("收到唤醒通知 → 显示窗口")
        showWindow()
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
        let vShort = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let vBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let verLine = NSMenuItem(title: "版本 v\(vShort)（构建 \(vBuild)）", action: nil, keyEquivalent: "")
        verLine.isEnabled = false
        menu.addItem(verLine)
        menu.addItem(.separator())
        quitItem = menu.addItem(withTitle: "退出（卸载模型）", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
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
        let ucc = WKUserContentController()
        ucc.add(SaveSVGBridge(target: self), name: "saveSVG")   // 页面点「下载 SVG」→ 原生保存面板
        cfg.userContentController = ucc
        let web = WKWebView(frame: rect, configuration: cfg)
        web.autoresizingMask = [.width, .height]
        web.setValue(false, forKey: "drawsBackground")
        web.uiDelegate = self                            // 没有它，页面里的「选择图片」点击无反应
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
        // 绕过缓存：WKWebView 的默认策略会把旧 index.html 一直留在内存/磁盘缓存里
        let req = URLRequest(url: pageURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        webView?.load(req)
    }

    // MARK: - 后端

    private func boot() {
        setStatus("后端：检查中…")
        checkHealth { [weak self] alive in
            guard let self else { return }
            if alive {
                // 复用已经在跑的后端（例如终端里 ./run.sh 起的，或上一轮没被关掉的）
                logLine("检测到已有后端在跑 → 复用，不重复加载模型")
                self.setStatus("后端：复用已有实例")
                self.quitItem.title = "退出（保留已在运行的后端）"
                self.loadPage()
                self.showWindow()
                self.maybeAutotest()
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
        // 直接跑脚本：不要用 -lc 走登录 shell（会 source 用户 profile，一旦里面有慢命令就卡死在这里）
        p.arguments = [script]
        p.currentDirectoryURL = URL(fileURLWithPath: root)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        p.environment = env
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
            didStartBackend = true
            quitItem.title = "退出（卸载模型）"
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
                    self.callJS("""
                    document.body.insertAdjacentHTML('beforeend',
                      `<div style="margin-top:18px;max-width:520px;text-align:center;font-size:12px;line-height:1.7;color:#ffb454">
                         启动超时。常见原因：<br>
                         ① 系统未允许访问「文稿」文件夹 —— 到 系统设置 → 隐私与安全性 → 完全磁盘访问权限 里加上 IMG2SVG.app；<br>
                         ② 引擎/模型未安装 —— 在项目目录执行 bash scripts/setup.sh；<br>
                         ③ 端口被占 —— lsof -iTCP:8000 -iTCP:8081
                       </div>`);
                    """)
                }
            }
        }
    }

    // MARK: - 自检（IMG2SVG_AUTOTEST=1 时启动后自动跑一遍开关窗与退出清理）

    private var autotestDone = false

    private func maybeAutotest() {
        guard !autotestDone, let mode = ProcessInfo.processInfo.environment["IMG2SVG_AUTOTEST"] else { return }
        autotestDone = true

        if mode == "save" {                              // 只验「下载 SVG」这条链：页面 → 桥 → 落盘
            logLine("autotest(save): 3 秒后从页面调用 saveSvg()")
            let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'>"
                    + "<rect width='10' height='10' fill='red'/></svg>"
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                self.webView?.evaluateJavaScript("saveSvg(\"\(svg)\")") { result, err in
                    logLine("autotest(save): js -> \(result ?? "nil") err=\(err?.localizedDescription ?? "none")")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.quitAction() }
            }
            return
        }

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

    // MARK: - 保存 SVG（页面通过 messageHandlers.saveSVG 调过来）

    func saveSVG(named name: String, content: String) {
        // 自动化/自检用：指定目录时跳过面板直接落盘
        if let dir = ProcessInfo.processInfo.environment["IMG2SVG_SAVE_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
                logLine("保存 SVG（无面板）-> \(url.path)（\(content.count) 字符）")
                callJS("window.__svgSaved && window.__svgSaved('\(escape(url.path))')")
            } catch {
                logLine("保存 SVG 失败：\(error.localizedDescription)")
            }
            return
        }

        let panel = NSSavePanel()
        panel.title = "保存 SVG"
        panel.prompt = "保存"
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [.svg]
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] resp in
            guard let self else { return }
            if resp == .OK, let url = panel.url {
                do {
                    try content.write(to: url, atomically: true, encoding: .utf8)
                    logLine("保存 SVG -> \(url.path)（\(content.count) 字符）")
                    self.callJS("window.__svgSaved && window.__svgSaved('\(self.escape(url.path))')")
                } catch {
                    logLine("保存 SVG 失败：\(error.localizedDescription)")
                    self.alert("保存失败：\(error.localizedDescription)")
                }
            } else {
                logLine("保存 SVG：取消")
                self.callJS("window.__svgCanceled && window.__svgCanceled()")
            }
            self.showWindow()
        }
    }

    private func callJS(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "'", with: "\\'")
    }

    private func loadPage() {
        if window == nil { buildWindow() }
        let req = URLRequest(url: pageURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        webView?.load(req)
    }

    private func stopBackend() {
        pollTimer?.invalidate()
        guard didStartBackend else {
            logLine("后端不是本进程拉起的 → 退出时保留它（模型继续驻留）")
            return
        }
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
        setStatus(didStartBackend ? "正在退出，卸载模型…" : "正在退出（后端保留）…")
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

// MARK: - 保存 SVG：WKWebView 不处理 blob + a[download]，改走原生面板
final class SaveSVGBridge: NSObject, WKScriptMessageHandler {
    weak var target: AppDelegate?
    init(target: AppDelegate) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let data = body["data"] as? String else { return }
        let name = (body["name"] as? String) ?? "unlimited-svg.svg"
        target?.saveSVG(named: name, content: data)
    }
}

// MARK: - 文件选择：WKWebView 里 <input type="file"> 必须由 WKUIDelegate 弹原生面板
extension AppDelegate: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        guard !openPanelBusy else { return }               // 连点两下只开一个面板
        openPanelBusy = true
        logLine("runOpenPanel: 打开图片选择面板")

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .jpeg, .png, .gif, .heic, .webP, .tiff, .bmp]
        panel.allowsOtherFileTypes = true                  // svg/pdf 等也放行，由页面自己判断类型
        panel.title = "选择一张图片"
        panel.prompt = "选择"
        panel.message = "选好的图会在右侧实时转成 SVG"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] resp in
            guard let self else { return }
            defer { self.openPanelBusy = false }
            if resp == .OK {
                logLine("runOpenPanel: 选中 \(panel.url?.lastPathComponent ?? "?")")
                completionHandler(panel.urls)
            } else {
                logLine("runOpenPanel: 取消")
                completionHandler(nil)
            }
            self.showWindow()                               // 选完把窗口顶回最前
        }
    }
}

// MARK: - 入口：单例判定再做别的
let app = NSApplication.shared
if !acquireSingletonLock() {
    activateRunningInstance()
    exit(0)                                  // 第二个实例立刻退场，不加载模型、不起服务
}
let delegate = AppDelegate()
app.delegate = delegate
app.run()