// 闪记 — 原生界面(SwiftUI)
// 设计原则(来自竞品调研):打开即写、零配置、搜索优先、标签扁平、数据可迁出。

import SwiftUI
import AppKit
import Carbon.HIToolbox
import Combine
import UniformTypeIdentifiers

extension Notification.Name {
    static let shanjiToggleWindow = Notification.Name("shanji.toggleWindow")
    static let shanjiFocusEditor = Notification.Name("shanji.focusEditor")
}

@main
struct ShanjiApp: App {
    // 运行时设置程序坞图标(与 md-reader 的 app.dock.setIcon 同机制):
    // 旧式 icns 在 macOS 26+ 会被系统管线加玻璃底板,只有运行时设置的
    // NSApplication.applicationIconImage 能按原始图稿渲染细边框八角。
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("闪记", id: "main") {
            ContentView()
        }
        .defaultSize(width: 1060, height: 680)
        // 与 md-reader 一致:无系统标题栏(等效 Electron 的 titleBarStyle: 'hiddenInset'),
        // 红绿灯悬浮在侧栏顶部拖动条上,窗口整体观感变薄
        .windowStyle(.hiddenTitleBar)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?
    weak var store: NoteStore?
    // 强引用:红绿灯「关闭窗口」时 SwiftUI 会释放窗口对象,
    // weak 变 nil 后热键与菜单栏点击会静默失效;持有它以便随时唤回
    var mainWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var hotKeyRef: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        if let url = Bundle.main.url(forResource: "DockIcon-512", withExtension: "png"),
           let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 512, height: 512)
            NSApp.applicationIconImage = icon
        }
        setupStatusBar()
        registerHotKey()
        NotificationCenter.default.addObserver(forName: .shanjiToggleWindow, object: nil, queue: .main) { [weak self] _ in
            self?.toggleMainWindow()
        }
    }

    // 关窗后应用驻留菜单栏(速记入口),不随窗口退出
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        store?.flushPendingSave() == false ? .terminateCancel : .terminateNow
    }

    // Dock 图标点击时恢复窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    // MARK: 菜单栏速记入口(flomo 式随手记)

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "闪记速记")
            button.target = self
            button.action = #selector(statusClicked)
            button.toolTip = "闪记速记 (⌥Space)"
        }
        statusItem = item
    }

    @objc private func statusClicked() { toggleMainWindow() }

    func toggleMainWindow() {
        guard let w = mainWindow else { return }
        if w.isVisible && NSApp.keyWindow === w {
            w.orderOut(nil)          // 已在前台 → 藏起来(速记完即走)
        } else {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .shanjiFocusEditor, object: nil)
        }
    }

    private func showMainWindow() {
        guard let w = mainWindow else { return }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: 全局热键 ⌥Space 呼出/隐藏(被输入法占用时退化为 ⌃⌥Space)

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, _, _ in
            NotificationCenter.default.post(name: .shanjiToggleWindow, object: nil)
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, nil, nil)
        var id = EventHotKeyID(signature: OSType(0x534A484B), id: 1) // 'SJHK'
        var status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            id.id = 2
            status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey | controlKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
        }
    }
}

// 顶部约 52pt 是系统给隐藏工具栏保留的热区:hosting 视图对其中的纯 SwiftUI 控件
// (按钮/菜单)拒绝命中,点击会落空;AppKit 子视图不受影响(搜索框可证)。
// 因此给落在热区里的交互控件叠一层透明 NSView 捕获点击、直接执行动作,
// 视觉仍是 SwiftUI 控件。移出热区的控件不要加这层。
struct TopBandClickCatcher: NSViewRepresentable {
    var toolTip: String = ""
    var isEnabled: Bool = true
    var action: () -> Void

    func makeNSView(context: Context) -> NSView { Catcher() }
    func updateNSView(_ v: NSView, context: Context) {
        guard let c = v as? Catcher else { return }
        c.action = action
        c.toolTip = toolTip
        c.isEnabled = isEnabled
    }

    final class Catcher: NSView {
        var action: () -> Void = {}
        var isEnabled = true
        private var pressing = false

        // mouseUp 才触发且拖出取消,贴近平台按钮惯例
        override func hitTest(_ point: NSPoint) -> NSView? {
            (isEnabled && bounds.contains(point)) ? self : nil
        }
        override func mouseDown(with event: NSEvent) { pressing = true }
        override func mouseDragged(with event: NSEvent) {
            pressing = bounds.contains(convert(event.locationInWindow, from: nil))
        }
        override func mouseUp(with event: NSEvent) {
            let inside = bounds.contains(convert(event.locationInWindow, from: nil))
            if pressing && inside { action() }
            pressing = false
        }
    }
}

// Menu 的程序化弹出(供热区捕获器触发)
final class ClosureMenuTarget: NSObject {
    private let handler: () -> Void
    init(handler: @escaping () -> Void) { self.handler = handler }
    @objc func fire() { handler() }
}

/// 侧栏顶条捕获器:单击拖动窗口,双击切换全屏(macOS 标题栏惯例)。
/// 放在窗口框架层最上(否则标题栏容器会把顶条点击吃掉);
/// 红绿灯区域(x<80)放行给系统标题栏容器;宽度跟随侧栏分栏。
final class TitlebarStripCatcher: NSView {
    weak var widthTracker: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point), point.x >= 80 else { return nil }   // 红绿灯区放行
        return self
    }

    private var pendingDrag = false

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            window?.toggleFullScreen(nil)
            pendingDrag = false
        } else {
            // 不能在 mouseDown 里直接 performDrag:它会进入拖动跟踪循环,
            // 把双击的第二击也吞掉;等第一次 mouseDragged 再开始拖动
            pendingDrag = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if pendingDrag {
            pendingDrag = false
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) { pendingDrag = false }

    override func layout() {
        super.layout()
        if let w = widthTracker?.frame.width, w > 0 { frame.size.width = w }
    }
}

// 隐藏标题栏后系统不再提供拖动条:让空白背景可拖动窗口
// (等效 md-reader 的 -webkit-app-region: drag;可交互区域不受影响)
struct WindowChrome: NSViewRepresentable {
    let store: NoteStore

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            AppDelegate.shared?.mainWindow = w
            AppDelegate.shared?.store = store
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            // macOS 26 会给有标题的无边框窗口在底部渲染浮动标题徽章,清掉
            w.title = ""
            installTitlebarStripCatcher(w)
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// 把顶条捕获器装进窗口框架层(红绿灯容器之下);宽度跟踪侧栏分栏
private func installTitlebarStripCatcher(_ w: NSWindow) {
    guard let frameView = w.contentView?.superview,
          let root = w.contentView else { return }
    let catcher = TitlebarStripCatcher()
    // 找侧栏分栏(NSSplitView 里宽度较小的那个 wrapper)作为宽度基准
    func sidebarWrapper(_ view: NSView) -> NSView? {
        let name = String(describing: type(of: view))
        if name.hasPrefix("NSHostingView") && name.contains("SidebarStyleContext") {
            var cur: NSView? = view
            while let p = cur?.superview, !String(describing: type(of: p)).contains("SplitView") { cur = p }
            return cur
        }
        for s in view.subviews { if let f = sidebarWrapper(s) { return f } }
        return nil
    }
    let wrapper = sidebarWrapper(root)
    catcher.widthTracker = wrapper
    let stripWidth = wrapper?.frame.width ?? 264
    catcher.frame = NSRect(x: 0, y: w.frame.height - 38, width: stripWidth, height: 38)
    catcher.autoresizingMask = [.minYMargin]   // 贴顶;宽度由 layout() 跟随侧栏
    frameView.addSubview(catcher)              // 最上层:标题栏容器会吞顶条点击,必须在它之上
}

// MARK: - 编辑区主题(参考 Bear / Typora 的暖纸排版)
// 亮色=暖纸米白,深色=带温度的深墨;侧栏保持系统材质,形成层次对比
extension Color {
    static let shanjiEditorPaper = Color(nsColor: NSColor(name: "shanjiEditorPaper") { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.106, green: 0.118, blue: 0.133, alpha: 1)   // 深墨 #1B1E22
            : NSColor(srgbRed: 0.996, green: 0.980, blue: 0.945, alpha: 1)   // 暖纸 #FEFAF1
    })

    static let shanjiAccent = Color(nsColor: NSColor(name: "shanjiAccent") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.84, green: 0.73, blue: 0.53, alpha: 1)
            : NSColor(srgbRed: 0.49, green: 0.36, blue: 0.17, alpha: 1)
    })
}

// MARK: - 根布局

struct ContentView: View {
    @StateObject private var store = NoteStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
                // ignoresSafeArea 必须加在各列内容上:加在 NavigationSplitView 外面会被吞掉,
                // 内容会被隐藏标题栏的 ~36pt 安全区压下,红绿灯和「闪记」条之间留出空带
                .ignoresSafeArea(edges: .top)
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 220, ideal: 264, max: 360)
        } detail: {
            EditorView(store: store)
                .ignoresSafeArea(edges: .top)
        }
        .frame(minWidth: 880, minHeight: 580)
        .tint(.shanjiAccent)
        .background(WindowChrome(store: store))
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // 切回前台:吸收外部编辑器对当前笔记的修改
                store.syncExternalEdits()
            } else {
                store.flushPendingSave()
            }
        }
    }
}

// MARK: - 侧栏(搜索 / 标签 / 笔记列表)

struct SidebarView: View {
    @ObservedObject var store: NoteStore
    @FocusState private var searchFocused: Bool

    var body: some View {
        // 一次过滤,置顶/普通/空态共用(N5:避免每帧算三遍)
        let visible = store.visibleNotes
        let pinnedVisible = visible.filter { store.isPinned($0.id) }
        let unpinnedVisible = visible.filter { !store.isPinned($0.id) }
        return VStack(spacing: 0) {
            // 顶部条:红绿灯悬浮于左,标题居中(纯装饰)。
            // 注:此条位于系统标题栏热区内,纯 SwiftUI 控件收不到点击
            // (侧栏玻璃面板尤甚),交互控件一律放编辑区顶栏。
            ZStack {
                Text("闪记")
                    .font(.system(size: 15, weight: .bold))
            }
            .frame(height: 38)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                TextField("搜索笔记", text: $store.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                    .onExitCommand { store.query = "" }
                if !store.query.isEmpty {
                    Button {
                        store.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .overlay(TopBandClickCatcher { store.query = "" })
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 12)

            // 隐藏按钮:⌘F 聚焦搜索
            Button("搜索") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)

            if !store.allTags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.allTags, id: \.tag) { item in
                            Button {
                                store.tagFilter = store.tagFilter == item.tag ? nil : item.tag
                            } label: {
                                Text("#\(item.tag)\(item.count > 1 ? " \(item.count)" : "")")
                                    .font(.system(size: 11))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule().fill(store.tagFilter == item.tag
                                                       ? Color.shanjiAccent.opacity(0.17)
                                                       : Color(nsColor: .controlBackgroundColor))
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(store.tagFilter == item.tag
                                                               ? Color.shanjiAccent.opacity(0.70)
                                                               : Color(nsColor: .separatorColor),
                                                               lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .padding(.vertical, 8)
            }

            List(selection: Binding<String?>(
                get: { store.selectedId },
                set: { _ = store.select($0) }
            )) {
                if !pinnedVisible.isEmpty {
                    Section("置顶") {
                        ForEach(pinnedVisible) { note in
                            NoteRow(note: note, pinned: true)
                                .tag(note.id)
                                .contextMenu { rowMenu(note, pinned: true) }
                        }
                    }
                }
                Section {
                    ForEach(unpinnedVisible) { note in
                        NoteRow(note: note, pinned: false)
                            .tag(note.id)
                            .contextMenu { rowMenu(note, pinned: store.isPinned(note.id)) }
                    }
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if visible.isEmpty {
                    Text(store.query.isEmpty && store.tagFilter == nil ? "还没有笔记\n按 ⌘N 开始记录" : "没有匹配的笔记")
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                        .lineSpacing(4)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func rowMenu(_ note: Note, pinned: Bool) -> some View {
        Group {
            Button(pinned ? "取消置顶" : "置顶") { store.togglePin(note.id) }
            Divider()
            Button("移到废纸篓", role: .destructive) {
                if store.select(note.id) { store.deleteSelected() }
            }
        }
    }
}

struct NoteRow: View {
    let note: Note
    var pinned: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                if pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.shanjiAccent)
                }
                Text(note.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                Text(note.preview)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(relativeDate(note.updatedAt))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 列表时间:今天给时刻,昨天/一周内给相对,更久给日期(同年不带年份,跨年带)
private let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
}()
private let shortDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "M月d日"
    return f
}()
private let fullDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy年M月d日"
    return f
}()

func relativeDate(_ date: Date) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(date) { return timeFormatter.string(from: date) }
    if cal.isDateInYesterday(date) { return "昨天" }
    let days = (cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: Date())).day ?? 0)
    if days < 7 { return "\(days)天前" }
    if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
        return shortDateFormatter.string(from: date)
    }
    return fullDateFormatter.string(from: date)
}

// MARK: - 编辑区

struct EditorView: View {
    @ObservedObject var store: NoteStore
    @FocusState private var editorFocused: Bool
    @State private var showHistory = false
    @State private var confirmDelete = false

    var body: some View {
        VStack(spacing: 0) {
            topBar
            editorArea
            statusBar
        }
        .background(Color.shanjiEditorPaper)
        // 无标题栏(navigationTitle 会生成隐式窗口工具栏,把内容压下 ~52pt,故去掉)
        .sheet(isPresented: $showHistory) {
            HistorySheet(store: store)
        }
        .confirmationDialog(
            "删除「\(store.currentNote?.title ?? "")」?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("移到废纸篓", role: .destructive) { store.deleteSelected() }
        } message: {
            Text("可以在废纸篓里找回。")
        }
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            if let tags = store.currentNote?.tags, !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(tags, id: \.self) { t in
                            Text("#\(t)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            // 保留 AppKit 捕获层，覆盖隐藏标题栏里的点击热区。
            Button {
                createNote()
            } label: {
                Label("新建", systemImage: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.shanjiAccent)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("新建笔记 (⌘N)")
            .keyboardShortcut("n", modifiers: .command)
            .overlay(TopBandClickCatcher(toolTip: "新建笔记 (⌘N)") { createNote() })

            Button {
                showHistory = true
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("历史版本")
            .help("历史版本")
            .overlay(TopBandClickCatcher(toolTip: "历史版本", isEnabled: store.isCurrentNoteEditable) { showHistory = true })
            .disabled(!store.isCurrentNoteEditable)

            let commands = moreCommands
            Menu {
                ForEach(commands.indices, id: \.self) { i in
                    let command = commands[i]
                    if command.key == "r" {
                        Button(command.title, action: command.action)
                            .keyboardShortcut("r", modifiers: [.command, .option])
                    } else {
                        Button(command.title, role: command.role, action: command.action)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多")
            .help("更多")
            .overlay(TopBandClickCatcher(toolTip: "更多") { presentMoreMenu() })
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 22)
        .padding(.top, 8)
        .frame(height: 46)
    }

    private func createNote() {
        guard store.createNote() else { return }
        DispatchQueue.main.async { editorFocused = true }
    }

    private var editorArea: some View {
        ZStack(alignment: .topLeading) {
            if store.currentNote != nil {
                TextEditor(text: $store.draft)
                    .font(.system(size: 16, design: .rounded))   // 拉丁字母圆润体(中文落回苹方)
                    .lineSpacing(7)                              // Bear 式舒适行距
                    .scrollContentBackground(.hidden)            // 露出暖纸主题底色
                    .focused($editorFocused)
                    .disabled(!store.isCurrentNoteEditable)
                    .onChange(of: store.draft) { _, _ in store.scheduleSave() }
                if store.draft.isEmpty && store.isCurrentNoteEditable {
                    Text("开始输入…\n第一行会作为标题,正文里写 #标签 可以归类")
                        .font(.system(size: 16, design: .rounded))
                        .foregroundColor(.secondary.opacity(0.55))
                        .lineSpacing(7)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 30))
                        .foregroundColor(.secondary)
                    Text("选择左侧笔记,或新建一条")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: 720, maxHeight: .infinity)
        .padding(.horizontal, 36)
        .padding(.top, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if store.currentNote != nil {
                DispatchQueue.main.async { editorFocused = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .shanjiFocusEditor)) { _ in
            // ⌥Space / 菜单栏呼出后,光标直接落到编辑区(速记零阻力)
            DispatchQueue.main.async { editorFocused = true }
        }
        .background {
            Button("保存") { store.flushPendingSave() }
                .keyboardShortcut("s", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
        }
    }

    private var statusBar: some View {
        HStack {
            Text(store.saveStatus)
                .lineLimit(1)
                .help(store.saveStatus)
            if store.canSaveDraftCopy {
                Button("另存草稿") { store.saveDraftCopy() }
                    .buttonStyle(.link)
            }
            Spacer()
            if store.isCurrentNoteEditable {
                Text("\(store.draft.count) 字").monospacedDigit()
            }
        }
        .font(.system(size: 11))
        .foregroundColor(.secondary)
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
    }

    private func presentMoreMenu() {
        let menu = NSMenu()
        var targets: [ClosureMenuTarget] = []
        for command in moreCommands {
            if command.role == .destructive { menu.addItem(.separator()) }
            let t = ClosureMenuTarget(handler: command.action)
            targets.append(t)
            let item = NSMenuItem(title: command.title, action: #selector(ClosureMenuTarget.fire), keyEquivalent: command.key)
            if command.key == "r" { item.keyEquivalentModifierMask = [.command, .option] }
            item.target = t
            menu.addItem(item)
        }
        withExtendedLifetime(targets) {
            _ = menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func exportTXT() {
        guard let note = store.currentNote, store.isCurrentNoteEditable else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = slug(note.title) + ".txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try store.draft.write(to: url, atomically: true, encoding: .utf8)
                store.saveStatus = "已导出 \(clockString(Date()))"
            } catch {
                store.saveStatus = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private var moreCommands: [(title: String, key: String, role: ButtonRole?, action: () -> Void)] {
        var commands: [(String, String, ButtonRole?, () -> Void)] = []
        if !store.notes.isEmpty {
            commands.append(("随机回顾", "r", nil, { store.reviewRandom() }))
        }
        if let url = store.currentNote?.url {
            commands.append(("在 Finder 中显示", "", nil, { NSWorkspace.shared.activateFileViewerSelecting([url]) }))
        }
        if store.isCurrentNoteEditable {
            commands.append(("导出 TXT 副本…", "", nil, { exportTXT() }))
        }
        commands.append(("全部备份 (ZIP)…", "", nil, { exportBackup() }))
        if store.currentNote != nil {
            commands.append(("移到废纸篓…", "", .destructive, { confirmDelete = true }))
        }
        return commands
    }

    private func exportBackup() {
        let panel = NSSavePanel()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        panel.nameFieldStringValue = "闪记备份-\(f.string(from: Date())).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            guard store.flushPendingSave() else { return }
            // 后台打包,完成后回主线程更新状态
            store.exportBackup(to: url) { ok in
                store.saveStatus = ok ? "已备份 \(clockString(Date()))" : "备份失败"
            }
        }
    }
}

// MARK: - 历史版本

struct HistorySheet: View {
    @ObservedObject var store: NoteStore
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [HistoryEntry] = []
    @State private var pendingRestore: HistoryEntry?
    @State private var noteId: String?
    @State private var restoreError: String?
    @State private var showRestoreDialog = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("历史版本")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }
            }
            .padding(14)
            if let restoreError {
                Text(restoreError)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(12)
            }
            Divider()
            if entries.isEmpty {
                Spacer()
                Text("还没有快照。编辑内容时会自动保留,每条笔记最多 20 份。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                List(entries, id: \.date) { e in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(formatFullDate(e.date))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.accentColor)
                            Spacer()
                            Button("恢复此版本") {
                                pendingRestore = e
                                showRestoreDialog = true
                            }
                            .font(.system(size: 11))
                        }
                        Text(firstNonEmptyLine(e.content).isEmpty ? "(空)" : firstNonEmptyLine(e.content))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(width: 460, height: 460)
        .onAppear {
            if let id = store.selectedId {
                noteId = id
                entries = store.historyEntries(id: id)
            }
        }
        .confirmationDialog(
            "恢复到此版本?",
            isPresented: $showRestoreDialog,
            titleVisibility: .visible
        ) {
            Button("恢复") { performRestore() }
        } message: {
            Text("当前内容会先自动存为一版。")
        }
    }

    private func performRestore() {
        guard let entry = pendingRestore, let noteId else { return }
        pendingRestore = nil
        if store.restore(entry, noteId: noteId) {
            dismiss()
        } else {
            restoreError = store.selectedId == noteId ? store.saveStatus : "当前笔记已切换，请重新打开历史版本。"
        }
    }
}
