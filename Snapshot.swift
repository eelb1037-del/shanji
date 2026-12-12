// Snapshot.swift — 自动化验证用的截图入口,平时不触发。
// 本机没有「屏幕录制 / 辅助功能」授权时,从外部截不到闪记的窗口,也没法替用户点按。
// 应用自己捕获自己的窗口不需要任何授权:启动时带环境变量 SHANJI_SNAPSHOT=/path/out.png,
// 窗口就绪后存图并退出。配合启动参数可以摆出各种状态再截:
//   -NSRequiresAquaSystemAppearance          浅色外观
//   -shanji.appearance.theme clean           指定主题(paper / clean / sage / mono)
//   SHANJI_SNAPSHOT_SHEET=1                  打开「外观与字体」面板(配 INLINE_SHEET=1 铺进主窗口才截得到)
//   SHANJI_SNAPSHOT_STATUS="保存失败：…"     伪造一条状态(看出错横幅)
//   SHANJI_SNAPSHOT_DARK=1                   深色外观
//   SHANJI_SNAPSHOT_PLAINLIST=1              侧栏不画选中高亮(离屏画出来是黑的)
//   SHANJI_SNAPSHOT_INLINE_SHEET=1           面板铺进主窗口
//   SHANJI_SNAPSHOT_HOVER=更多               让某个顶栏按钮进入悬停态(按提示文字找)
//   SHANJI_SNAPSHOT_CARET=18                 把光标放到指定位置(看标记显形)
//   SHANJI_SNAPSHOT_SCROLL=bottom             编辑区滚到底部

import AppKit

@MainActor
enum Snapshot {
    private static var isRunning = false
    /// 面板铺进主窗口(独立面板窗口离屏画不出 SwiftUI 控件)
    static let inlineSheet = ProcessInfo.processInfo.environment["SHANJI_SNAPSHOT_INLINE_SHEET"] == "1"

    static func scheduleIfNeeded() {
        guard !isRunning, let output = ProcessInfo.processInfo.environment["SHANJI_SNAPSHOT"] else { return }
        isRunning = true
        let env = ProcessInfo.processInfo.environment
        // 系统的启动参数强制不了深色,直接给应用设外观
        if env["SHANJI_SNAPSHOT_DARK"] == "1" { NSApp.appearance = NSAppearance(named: .darkAqua) }
        // 等主窗口建好
        var attempts = 0
        func wait() {
            if AppDelegate.shared?.mainWindow == nil, attempts < 50 {
                attempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { wait() }
                return
            }
            guard let window = AppDelegate.shared?.mainWindow else { print("snapshot: no window"); exit(2) }
            if env["SHANJI_SNAPSHOT_SHEET"] == "1" {
                NotificationCenter.default.post(name: .shanjiOpenAppearance, object: nil)
            }
            if let status = env["SHANJI_SNAPSHOT_STATUS"] { AppDelegate.shared?.store?.saveStatus = status }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                stage(window, env: env)
                // 被别的窗口挡住时系统不渲染内容,截出来是空白:先提到前台
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    capture(window, to: output)
                    // 直接退出进程:如果截的是带模态面板的状态,NSApp.terminate 会被系统拦截导致进程永久挂起
                    exit(0)
                }
            }
        }
        wait()
    }

    /// 截图前摆状态:悬停反馈、光标位置
    private static func stage(_ window: NSWindow, env: [String: String]) {
        guard let root = window.contentView else { return }
        // 侧栏选中高亮是毛玻璃材质,离屏画出来是黑的:要看清各行的样子就先取消列表选中
        if env["SHANJI_SNAPSHOT_PLAINLIST"] == "1", let table = find(in: root, where: { $0 is NSTableView }) as? NSTableView {
            table.selectionHighlightStyle = .none      // 只是不画高亮,选中状态不变
        }
        if let tip = env["SHANJI_SNAPSHOT_HOVER"], let button = find(in: root, where: { $0.toolTip == tip }) {
            button.mouseEntered(with: NSEvent())
        }
        if env["SHANJI_SNAPSHOT_SCROLL"] == "bottom",
           let tv = find(in: root, where: { $0 is NoteTextView }) as? NoteTextView {
            tv.scrollToEndOfDocument(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        }
        if let caret = env["SHANJI_SNAPSHOT_CARET"].flatMap(Int.init),
           let tv = find(in: root, where: { $0 is NoteTextView }) as? NoteTextView {
            tv.setSelectedRange(NSRange(location: caret, length: 0))
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        }
    }

    private static func find(in view: NSView, where predicate: (NSView) -> Bool) -> NSView? {
        if predicate(view) { return view }
        for sub in view.subviews {
            if let hit = find(in: sub, where: predicate) { return hit }
        }
        return nil
    }

    /// 整张图是不是一个颜色(抽几个点比一下)
    private static func isBlank(_ image: CGImage) -> Bool {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return true }
        let bpp = image.bitsPerPixel / 8, bpr = image.bytesPerRow
        let points = [(0, 0), (image.width / 2, image.height / 2), (image.width - 1, image.height - 1),
                      (image.width / 4, image.height / 3), (image.width * 3 / 4, image.height * 2 / 3)]
        let first = (0..<bpp).map { bytes[$0] }
        return points.allSatisfy { x, y in
            let row = (image.height - 1 - y) * bpr + x * bpp
            return (0..<bpp).allSatisfy { bytes[row + $0] == first[$0] }
        }
    }

    private static func capture(_ window: NSWindow, to path: String) {
        // 应用捕获自己的窗口不需要「屏幕录制」授权
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                  [.boundsIgnoreFraming, .bestResolution]) else {
            print("snapshot: capture failed")
            exit(3)
        }
        var rep = NSBitmapImageRep(cgImage: image)
        // 某些会话里窗口服务器不让截(整张空白):退回让视图层次自己画
        if isBlank(image), let view = window.contentView {
            view.layoutSubtreeIfNeeded()
            view.display()
            if let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: drawn)
                rep = drawn
            }
        }
        do {
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
            print("snapshot: wrote \(path) \(image.width)x\(image.height)")
        } catch {
            print("snapshot: write failed \(error)")
            exit(4)
        }
    }
}
