// 闪记 — 原生界面(SwiftUI)
// 设计原则(来自竞品调研):打开即写、零配置、搜索优先、标签扁平、数据可迁出。

import SwiftUI
import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import UniformTypeIdentifiers

extension Notification.Name {
    static let shanjiToggleWindow = Notification.Name("shanji.toggleWindow")
    static let shanjiFocusEditor = Notification.Name("shanji.focusEditor")
    static let shanjiOpenAppearance = Notification.Name("shanji.openAppearance")
    static let shanjiFindInEditor = Notification.Name("shanji.findInEditor")
    static let shanjiToggleSidebar = Notification.Name("shanji.toggleSidebar")
    static let shanjiQuickSwitch = Notification.Name("shanji.quickSwitch")
}

@main
struct ShanjiApp: App {
    // 运行时设置程序坞图标(与 md-reader 的 app.dock.setIcon 同机制):
    // 旧式 icns 在 macOS 26+ 会被系统管线加玻璃底板,只有运行时设置的
    // NSApplication.applicationIconImage 能按原始图稿渲染细边框八角。
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var settings = EditorSettings()

    var body: some Scene {
        Window("闪记", id: "main") {
            ContentView()
                .environmentObject(settings)
        }
        .defaultSize(width: 1060, height: 680)
        // 与 md-reader 一致:无系统标题栏(等效 Electron 的 titleBarStyle: 'hiddenInset'),
        // 红绿灯悬浮在侧栏顶部拖动条上,窗口整体观感变薄
        .windowStyle(.hiddenTitleBar)
        .commands {
            // 系统默认的「格式」子菜单是富文本的加粗/斜体/下划线,这里是纯 Markdown,换成自己的
            CommandGroup(replacing: .textFormatting) {
                Button("加粗") { NoteEditorController.format("**") }.keyboardShortcut("b")
                Button("斜体") { NoteEditorController.format("*") }.keyboardShortcut("i")
                Button("行内代码") { NoteEditorController.format("`") }.keyboardShortcut("e")
                Divider()
                Button("删除线") { NoteEditorController.format("~~") }.keyboardShortcut("x", modifiers: [.command, .shift])
                Button("待办勾选框") { NoteEditorController.toggleChecklist() }.keyboardShortcut("l", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .sidebar) {
                Button("专注模式（切换侧栏）") {
                    NotificationCenter.default.post(name: .shanjiToggleSidebar, object: nil)
                }.keyboardShortcut("\\", modifiers: .command)
                Button("快速跳转…") {
                    NotificationCenter.default.post(name: .shanjiQuickSwitch, object: nil)
                }.keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(replacing: .appSettings) {
                Button("外观与字体…") { NotificationCenter.default.post(name: .shanjiOpenAppearance, object: nil) }
                    .keyboardShortcut(",")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?
    // 强引用:关窗后 SwiftUI 可能释放窗口场景里的 @StateObject,weak 会让防抖保存中的草稿
    // 随 store 一起消失,退出时也因 store == nil 直接放行;持有它保证关窗后保存与退出 flush 都有效
    var store: NoteStore?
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
        Snapshot.scheduleIfNeeded()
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
    var onHover: (Bool) -> Void = { _ in }
    var onPress: (Bool) -> Void = { _ in }
    var action: () -> Void

    func makeNSView(context: Context) -> NSView { Catcher() }
    func updateNSView(_ v: NSView, context: Context) {
        guard let c = v as? Catcher else { return }
        c.action = action
        c.toolTip = toolTip
        c.isEnabled = isEnabled
        c.onHover = onHover
        c.onPress = onPress
    }

    final class Catcher: NSView {
        var action: () -> Void = {}
        var onHover: (Bool) -> Void = { _ in }
        var onPress: (Bool) -> Void = { _ in }
        var isEnabled = true
        private var pressing = false
        private var tracking: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }
        override func mouseEntered(with event: NSEvent) { onHover(isEnabled) }
        override func mouseExited(with event: NSEvent) { onHover(false) }

        // mouseUp 才触发且拖出取消,贴近平台按钮惯例
        override func hitTest(_ point: NSPoint) -> NSView? {
            (isEnabled && bounds.contains(point)) ? self : nil
        }
        override func mouseDown(with event: NSEvent) {
            pressing = true
            onPress(true)
        }
        override func mouseDragged(with event: NSEvent) {
            let inside = bounds.contains(convert(event.locationInWindow, from: nil))
            onPress(pressing && inside)
        }
        override func mouseUp(with event: NSEvent) {
            let inside = bounds.contains(convert(event.locationInWindow, from: nil))
            if pressing && inside { action() }
            pressing = false
            onPress(false)
        }
    }
}

/// 顶栏按钮:热区里靠 AppKit 捕获层响应点击,同时带回悬停/按下的底色反馈
struct ToolbarButton<Label: View>: View {
    let toolTip: String
    var isEnabled = true
    var minWidth: CGFloat = 28
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovering = false
    @State private var pressing = false

    private var highlighted: Bool { isEnabled && (hovering || pressing) }

    var body: some View {
        label()
            .frame(minWidth: minWidth)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(pressing ? 0.18 : 0.08))
                    .opacity(highlighted ? 1 : 0)
            )
            .opacity(isEnabled ? 1 : 0.35)
            .overlay {
                TopBandClickCatcher(
                    toolTip: toolTip, isEnabled: isEnabled,
                    onHover: { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } },
                    onPress: { down in withAnimation(.easeOut(duration: 0.08)) { pressing = down } },
                    action: action
                )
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

// MARK: - 根布局

struct ContentView: View {
    // NoteStore 和 SyncController 要共享同一个 store；@StateObject 的 autoclosure 里拿不到另一个的值，
    // 所以在 init 里建一次再分别交给两者。SwiftUI 保证 init 只在视图身份建立时跑
    @StateObject private var store: NoteStore
    @StateObject private var sync: SyncController
    @EnvironmentObject private var settings: EditorSettings
    @Environment(\.scenePhase) private var scenePhase
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showQuickSwitcher = false

    init() {
        let store = NoteStore()
        _store = StateObject(wrappedValue: store)
        _sync = StateObject(wrappedValue: SyncController(store: store, defaults: .standard))
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(store: store)
                // ignoresSafeArea 必须加在各列内容上:加在 NavigationSplitView 外面会被吞掉,
                // 内容会被隐藏标题栏的 ~36pt 安全区压下,红绿灯和「闪记」条之间留出空带
                .ignoresSafeArea(edges: .top)
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 220, ideal: 264, max: 360)
        } detail: {
            EditorView(store: store,
                       sync: sync,
                       draftState: store.draftState,
                       isFocusMode: columnVisibility == .detailOnly,
                       onToggleSidebar: toggleSidebar)
                .ignoresSafeArea(edges: .top)
        }
        .frame(minWidth: 880, minHeight: 580)
        .tint(Color(nsColor: settings.theme.accent))
        .background(WindowChrome(store: store))
        .overlay {
            if showQuickSwitcher {
                QuickSwitcherOverlay(store: store, isPresented: $showQuickSwitcher)
                    .environmentObject(settings)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: showQuickSwitcher)
        .onAppear {
            // 保存失败改用编辑区顶部的常驻横幅提醒(带「重试」「另存草稿」),不再弹挡住编辑器的模态框
            store.showsSaveFailureAlert = false
            sync.reconfigure()
        }
        .onReceive(NotificationCenter.default.publisher(for: .shanjiToggleSidebar)) { _ in
            toggleSidebar()
        }
        .onReceive(NotificationCenter.default.publisher(for: .shanjiQuickSwitch)) { _ in
            showQuickSwitcher.toggle()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // 切回前台:吸收外部编辑器对当前笔记的修改
                store.syncExternalEdits()
                store.startChangePolling()
                // 后台时 stop() 把轮询也停了，这里要重新起来
                sync.start()
                Task { await sync.syncNow(force: true) }
            } else {
                store.stopChangePolling()
                store.flushPendingSave()
                sync.stop()
            }
        }
        // 本地保存/删除/置顶后防抖推一次
        .onReceive(store.$saveStatus) { _ in sync.scheduleSync() }
        .onReceive(store.$notes) { _ in sync.scheduleSync() }
        .onAppear {
            // 启动时场景本来就是 active 的话,上面那个 onChange 不会触发
            if scenePhase == .active { store.startChangePolling() }
        }
    }

    private func toggleSidebar() {
        withAnimation(.easeInOut(duration: 0.18)) {
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
        }
    }
}

// MARK: - 侧栏(搜索 / 标签 / 笔记列表)

struct SidebarView: View {
    @ObservedObject var store: NoteStore
    @EnvironmentObject private var settings: EditorSettings
    @FocusState private var searchFocused: Bool
    @State private var notePendingDelete: Note?
    private var theme: EditorTheme { settings.theme }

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
                    .onSubmit {
                        guard !visible.isEmpty else { return }
                        if store.selectedId == nil || !visible.contains(where: { $0.id == store.selectedId }) {
                            _ = store.select(visible[0].id)
                        }
                        let q = store.query.trimmingCharacters(in: .whitespacesAndNewlines)
                        NotificationCenter.default.post(name: .shanjiFocusEditor, object: nil)
                        if !q.isEmpty {
                            NotificationCenter.default.post(name: .shanjiFindInEditor, object: q)
                        }
                    }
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
            .background(Color(nsColor: theme.surface))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color(nsColor: theme.rule), lineWidth: 1)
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
                                                       ? Color(nsColor: settings.theme.accent).opacity(0.17)
                                                       : Color(nsColor: theme.surface))
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(store.tagFilter == item.tag
                                                               ? Color(nsColor: settings.theme.accent).opacity(0.70)
                                                               : Color(nsColor: theme.rule),
                                                               lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 20)
                }
                .mask(
                    HStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 20)
                    }
                )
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
            .scrollContentBackground(.hidden)      // 列表自己不画系统底色,露出主题的侧栏色
            .overlay {
                // 列表里还有(读不了目录之前留下的)笔记时不盖住它:那种情况下原因和「重新读取」在编辑区顶部的横幅里
                if visible.isEmpty, store.folderError != nil {
                    // 断行写死:让系统自己折的话,「顶部」会被拆到两行(「…编辑区顶」/「部点…」)
                    Text("无法读取笔记目录\n切回本应用时会自动重试\n也可以在编辑区顶部点「重新读取」")
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                        .lineSpacing(4)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 12)
                } else if visible.isEmpty {
                    Text(store.query.isEmpty && store.tagFilter == nil ? "还没有笔记\n按 ⌘N 开始记录" : "没有匹配的笔记")
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                        .lineSpacing(4)
                        .foregroundColor(.secondary)
                }
            }
        }
        // 主题铺满整列(连标题条一起),不然顶部 38pt 还是系统材质,侧栏会分成两截颜色
        .background(Color(nsColor: theme.sidebar).ignoresSafeArea())
        .confirmationDialog(
            "删除「\(notePendingDelete?.title ?? "")」?",
            isPresented: Binding(get: { notePendingDelete != nil }, set: { if !$0 { notePendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("移到废纸篓", role: .destructive) {
                // 按对话框上写的那条删。不先选中再删选中项:选中项在保存的过程中可能变掉
                if let target = notePendingDelete { store.delete(id: target.id) }
                notePendingDelete = nil
            }
        } message: {
            Text("可以在废纸篓里找回。")
        }
    }

    private func rowMenu(_ note: Note, pinned: Bool) -> some View {
        Group {
            Button(pinned ? "取消置顶" : "置顶") { store.togglePin(note.id) }
            Divider()
            Button("移到废纸篓", role: .destructive) {
                notePendingDelete = note
            }
        }
    }
}

struct NoteRow: View {
    @EnvironmentObject private var settings: EditorSettings
    let note: Note
    var pinned: Bool = false

    var body: some View {
        // 左边固定一列时间,右边「标题 / 摘要 / 标签」逐行铺满,行内不留空洞
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(relativeDate(note.updatedAt))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 50, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(Color(nsColor: settings.theme.accent))
                    }
                    Text(displayTitle(note.title, hasTags: !note.tags.isEmpty))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }
                if !note.preview.isEmpty {
                    Text(note.preview)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                if !note.tags.isEmpty {
                    Text(note.tags.prefix(4).map { "#\($0)" }.joined(separator: "  "))
                        .font(.system(size: 10))
                        .foregroundColor(Color(nsColor: settings.theme.accent))
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 5)
    }
}

/// 列表时间:今天给时刻,昨天/一周内给相对,更久给日期(同年不带年份,跨年用紧凑写法)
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
    // 列表左侧只有 50pt 宽,跨年用紧凑写法
    let f = DateFormatter()
    f.dateFormat = "yyyy/M/d"
    return f
}()

func relativeDate(_ date: Date) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(date) { return timeFormatter.string(from: date) }
    if cal.isDateInYesterday(date) { return "昨天" }
    let days = (cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: Date())).day ?? 0)
    if days > 0 && days < 7 { return "\(days)天前" }
    if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
        return shortDateFormatter.string(from: date)
    }
    return fullDateFormatter.string(from: date)
}

// MARK: - 编辑区

struct EditorView: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var sync: SyncController
    @ObservedObject var draftState: DraftState
    var isFocusMode: Bool = false
    var onToggleSidebar: () -> Void = {}
    @EnvironmentObject private var settings: EditorSettings
    // 编辑器的焦点直接交给 AppKit 编辑器管(Binding),不走 SwiftUI 的 FocusState
    @State private var editorFocused = false
    @State private var showHistory = false
    /// 「移到废纸篓」确认对话框问的是哪一条:打开菜单时就定下来,对话框上写的和最后删的才是同一条
    @State private var notePendingDelete: Note?
    @State private var showAppearance = false
    /// 顶栏里短暂显示的状态(保存中、已保存、已导出…);出错的走常驻横幅
    @State private var briefStatus = ""
    @State private var briefStatusToken = 0

    private var theme: EditorTheme { settings.theme }
    private var secondaryColor: Color { Color(nsColor: theme.secondary) }

    /// 常驻在编辑区顶部。保存失败最要紧:它有独立状态(saveFailure),导出/备份等普通状态
    /// 改写 saveStatus 不会把它顶掉;其次是目录读不了;最后是别的出错提示
    private var alertStatus: String? {
        if let failure = store.saveFailure { return failure }
        return store.folderError ?? (statusTone(store.saveStatus) == .alert ? store.saveStatus : nil)
    }
    /// 已有保存失败或目录报错占着主横幅时,若用户执行其它操作(另存草稿、导出 TXT、备份、切换目录)也失败,
    /// 不吞掉新报错,在横幅内附带展示并允许单独关闭
    private var secondaryAlertStatus: String? {
        guard statusTone(store.saveStatus) == .alert,
              let primary = alertStatus,
              store.saveStatus != primary else { return nil }
        return store.saveStatus
    }
    /// 横幅上给哪些按钮、能不能关:只看有没有没存上的草稿,不看文案(见 statusBannerActions)
    private var bannerActions: StatusBannerActions { statusBannerActions(unsavedDraft: store.canSaveDraftCopy) }
    private var showsFolderError: Bool { alertStatus != nil && alertStatus == store.folderError }
    private var alertIsDismissible: Bool { !showsFolderError && bannerActions.isDismissible }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if let alertStatus {
                statusBanner(alertStatus)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            editorArea
        }
        .background(Color(nsColor: theme.background))
        .animation(.easeInOut(duration: 0.18), value: alertStatus)
        // 无标题栏(navigationTitle 会生成隐式窗口工具栏,把内容压下 ~52pt,故去掉)
        .sheet(isPresented: $showHistory) {
            HistorySheet(store: store)
        }
        .sheet(isPresented: Snapshot.inlineSheet ? .constant(false) : $showAppearance) {
            AppearanceSheet(store: store, sync: sync)
                .environmentObject(settings)
        }
        .overlay {
            // 独立的面板窗口离屏画不出 SwiftUI 控件;验证面板布局时把它铺进主窗口再截
            if showAppearance, Snapshot.inlineSheet {
                AppearanceSheet(store: store, sync: sync)
                    .fixedSize()
                    .environmentObject(settings)
                    .padding(28)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .confirmationDialog(
            "删除「\(notePendingDelete?.title ?? "")」?",
            isPresented: Binding(get: { notePendingDelete != nil }, set: { if !$0 { notePendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("移到废纸篓", role: .destructive) {
                if let target = notePendingDelete { store.delete(id: target.id) }
                notePendingDelete = nil
            }
        } message: {
            Text("可以在废纸篓里找回。")
        }
        .onChange(of: draftState.text) { _, _ in store.scheduleSave() }
        .onChange(of: store.saveStatus) { _, status in
            // 正常流程的提示只在顶栏停留两秒多;「已打开」不打扰;出错的由横幅常驻
            switch statusTone(status) {
            case .alert, .silent:
                withAnimation { briefStatus = "" }
            case .brief:
                briefStatus = status
                briefStatusToken += 1
                let token = briefStatusToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                    if token == briefStatusToken { withAnimation { briefStatus = "" } }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .shanjiOpenAppearance)) { _ in showAppearance = true }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            ToolbarButton(toolTip: isFocusMode ? "显示侧栏 (⌘\\)" : "专注模式 (⌘\\)") { onToggleSidebar() } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isFocusMode ? Color(nsColor: theme.accent) : secondaryColor)
            }
            if let tags = store.currentNote?.tags, !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tags, id: \.self) { t in
                            let active = store.tagFilter == t
                            Text("#\(t)")
                                .font(.system(size: 11, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? Color(nsColor: theme.accent) : secondaryColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color(nsColor: theme.accent).opacity(active ? 0.14 : 0))
                                )
                                .overlay(
                                    TopBandClickCatcher(toolTip: active ? "取消 #\(t) 筛选" : "按 #\(t) 筛选") {
                                        store.tagFilter = active ? nil : t
                                    }
                                )
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if store.isCurrentNoteEditable {
                Text("\(draftState.text.count) 字")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(secondaryColor)
            }
            if !briefStatus.isEmpty {
                Text(briefStatus)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(secondaryColor)
                    .lineLimit(1)
                    .transition(.opacity)
            }
            ToolbarButton(toolTip: "新建笔记 (⌘N)", minWidth: 50) { createNote() } label: {
                Label("新建", systemImage: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: theme.accent))
            }
            ToolbarButton(toolTip: "历史版本", isEnabled: store.isCurrentNoteEditable) { showHistory = true } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(secondaryColor)
            }
            ToolbarButton(toolTip: "更多") { presentMoreMenu() } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(secondaryColor)
            }
        }
        .padding(.leading, isFocusMode ? 84 : 14)
        .padding(.trailing, 18)
        .padding(.top, 8)
        .frame(height: 46)
    }

    /// 出错或需要用户处理的状态:常驻横幅。有没存上的草稿给「另存草稿」「重试」;目录读不了给「重新读取」
    private func statusBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(message)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if showsFolderError {
                    Button("重新读取") { store.reloadNotes() }
                        .buttonStyle(.link)
                        // 横幅顶部在系统标题栏热区里:叠一层捕获器才点得动
                        .overlay(TopBandClickCatcher(toolTip: "重新读取笔记目录") { store.reloadNotes() })
                }
                if bannerActions.canSaveDraftCopy {
                    Button("另存草稿") { store.saveDraftCopy() }
                        .buttonStyle(.link)
                        .help("把当前草稿另存为新笔记,原笔记保持不变")
                        .overlay(TopBandClickCatcher(toolTip: "把当前草稿另存为新笔记,原笔记保持不变") { store.saveDraftCopy() })
                }
                if bannerActions.canRetrySave {
                    Button("重试") { store.flushPendingSave() }
                        .buttonStyle(.link)
                        .overlay(TopBandClickCatcher(toolTip: "再试一次保存") { store.flushPendingSave() })
                }
                if alertIsDismissible {
                    Button { store.dismissStatusAlert() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(secondaryColor)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("知道了")
                    .overlay(TopBandClickCatcher(toolTip: "知道了") { store.dismissStatusAlert() })
                }
            }
            if let extra = secondaryAlertStatus {
                HStack(spacing: 8) {
                    Text(extra)
                        .font(.system(size: 11, weight: .regular))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button { store.saveStatus = "" } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(secondaryColor)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("关闭此提示")
                    .overlay(TopBandClickCatcher(toolTip: "关闭此提示") { store.saveStatus = "" })
                }
                .padding(.leading, 22)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Color(nsColor: theme.warning))
        .padding(.leading, 22)
        .padding(.trailing, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: theme.warning).opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(nsColor: theme.warning).opacity(0.18)).frame(height: 0.5)
        }
        .accessibilityIdentifier("statusBanner")
    }

    private func createNote() {
        guard store.createNote() else { return }
        DispatchQueue.main.async { editorFocused = true }
    }

    private var editorArea: some View {
        ZStack(alignment: .topLeading) {
            if store.currentNote != nil {
                NoteEditor(
                    text: $draftState.text,
                    isFocused: $editorFocused,
                    settings: settings,
                    isEnabled: store.isCurrentNoteEditable,
                    placeholder: store.isCurrentNoteEditable ? "开始输入…\n第一行会作为标题,正文里写 #标签 可以归类" : "",
                    onTagClick: { tag in
                        store.tagFilter = store.tagFilter == tag ? nil : tag
                    },
                    onPasteImage: { data in
                        store.saveImageAsset(data)
                    },
                    resolveAssetURL: { path in
                        store.resolveAssetURL(path)
                    }
                )
                // 真正切换笔记时重建编辑器(清空撤销栈、回到顶部);首次自动保存把「未命名」改名时不重建
                .id(store.editorSessionID)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 30))
                        .foregroundColor(secondaryColor)
                    Text("选择左侧笔记,或新建一条")
                        .font(.system(size: 13))
                        .foregroundColor(secondaryColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: 720, maxHeight: .infinity)
        .padding(.horizontal, 36)
        .padding(.top, 6)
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
        .onReceive(NotificationCenter.default.publisher(for: .shanjiFindInEditor)) { note in
            guard let q = note.object as? String else { return }
            // 等切换笔记后的编辑器重建完成再定位匹配项
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                editorFocused = true
                _ = NoteEditorController.findNext(q, fromStart: true)
            }
        }
        .background {
            // 快捷键入口:顶栏按钮在系统热区里收不到 SwiftUI 的按键等价,这里统一挂
            Group {
                Button("保存") { store.flushPendingSave() }.keyboardShortcut("s", modifiers: .command)
                Button("新建") { createNote() }.keyboardShortcut("n", modifiers: .command)
                Button("随机回顾") { store.reviewRandom() }.keyboardShortcut("r", modifiers: [.command, .option])
                Button("查找下一个") {
                    _ = NoteEditorController.findNext(store.query)
                }.keyboardShortcut("g", modifiers: .command)
                Button("上一条笔记") { selectAdjacentNote(offset: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("下一条笔记") { selectAdjacentNote(offset: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
            .opacity(0)
            .frame(width: 0, height: 0)
        }
    }

    private func selectAdjacentNote(offset: Int) {
        let list = store.visibleNotes
        guard !list.isEmpty else { return }
        guard let current = store.selectedId, let idx = list.firstIndex(where: { $0.id == current }) else {
            _ = store.select(list[0].id)
            return
        }
        let next = idx + offset
        guard list.indices.contains(next) else { return }
        _ = store.select(list[next].id)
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
        // 面板弹起期间可能外部同步切换选中项:文件名和正文都在面板前快照,不读模态后的实时状态
        let content = store.draft
        let panel = NSSavePanel()
        panel.nameFieldStringValue = slug(note.title) + ".txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
                store.saveStatus = "已导出 \(clockString(Date()))"
            } catch {
                store.saveStatus = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private var moreCommands: [(title: String, key: String, role: ButtonRole?, action: () -> Void)] {
        var commands: [(String, String, ButtonRole?, () -> Void)] = []
        commands.append(("快速跳转…", "k", nil, { NotificationCenter.default.post(name: .shanjiQuickSwitch, object: nil) }))
        commands.append((isFocusMode ? "显示侧栏" : "专注模式", "\\", nil, { onToggleSidebar() }))
        commands.append(("外观与设置…", ",", nil, { showAppearance = true }))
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
            commands.append(("移到废纸篓…", "", .destructive, { notePendingDelete = store.currentNote }))
        }
        return commands
    }

    @State private var backupSeq = 0

    private func exportBackup() {
        let panel = NSSavePanel()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        panel.nameFieldStringValue = "闪记备份-\(f.string(from: Date())).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            guard store.flushPendingSave() else { return }
            // 后台打包,完成后回主线程更新状态。带任务序号与源目录:较新的备份或切换目录之后,
            // 迟到的回调不再覆盖当前状态(比如刚发生的保存失败)
            backupSeq += 1
            let seq = backupSeq
            let sourceFolder = store.folder
            store.exportBackup(to: url) { ok in
                guard seq == backupSeq, store.folder == sourceFolder else { return }
                store.saveStatus = ok ? "已备份 \(clockString(Date()))" : "备份失败"
            }
        }
    }
}

// MARK: - 快速跳转 (⌘K)

struct QuickSwitcherOverlay: View {
    @ObservedObject var store: NoteStore
    @EnvironmentObject private var settings: EditorSettings
    @Binding var isPresented: Bool
    @State private var keyword = ""
    @State private var selectedIndex = 0
    @FocusState private var fieldFocused: Bool

    private var trimmed: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var matches: [Note] {
        // 匹配与判重都在数据层用同一套 folded/search 语义;精确同名会被提到候选最前
        store.quickMatches(trimmed)
    }

    /// 关键词已经是某条笔记的标题就不再提供「新建」,免得建出「标题-2」。要在全部笔记里找:
    /// 同名笔记排在候选的 12 条之外时,只看候选就会漏掉
    private var canCreateNew: Bool {
        !trimmed.isEmpty && !store.hasNote(titled: trimmed)
    }

    private var totalItems: Int { matches.count + (canCreateNew ? 1 : 0) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.24)
                .ignoresSafeArea()
                .onTapGesture { isPresented = false }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(nsColor: settings.theme.secondary))
                    TextField("快速跳转笔记，或输入标题新建…", text: $keyword)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .focused($fieldFocused)
                        .onExitCommand { isPresented = false }
                        .onSubmit { confirmSelection() }
                    Text("ESC")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(nsColor: settings.theme.secondary))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).strokeBorder(Color(nsColor: settings.theme.rule), lineWidth: 1))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)

                Divider()

                if totalItems == 0 {
                    Text("没有匹配的笔记")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: settings.theme.secondary))
                        .padding(.vertical, 24)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(Array(matches.enumerated()), id: \.element.id) { idx, note in
                                quickRow(selected: idx == selectedIndex) {
                                    HStack(spacing: 8) {
                                        Text(displayTitle(note.title, hasTags: !note.tags.isEmpty))
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(Color(nsColor: settings.theme.text))
                                            .lineLimit(1)
                                        if !note.tags.isEmpty {
                                            Text(note.tags.prefix(3).map { "#\($0)" }.joined(separator: " "))
                                                .font(.system(size: 11))
                                                .foregroundStyle(Color(nsColor: settings.theme.accent))
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(relativeDate(note.updatedAt))
                                            .font(.system(size: 11))
                                            .monospacedDigit()
                                            .foregroundStyle(Color(nsColor: settings.theme.secondary))
                                    }
                                } action: {
                                    jumpTo(note)
                                }
                            }
                            if canCreateNew {
                                quickRow(selected: selectedIndex == matches.count) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "plus.circle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color(nsColor: settings.theme.accent))
                                        Text("新建「\(trimmed)」")
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(Color(nsColor: settings.theme.text))
                                        Spacer()
                                        Text("回车创建")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Color(nsColor: settings.theme.secondary))
                                    }
                                } action: {
                                    createAndClose()
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 300)
                }
            }
            .frame(width: 520)
            .background(Color(nsColor: settings.theme.surface))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color(nsColor: settings.theme.rule), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.22), radius: 24, y: 12)
            .padding(.top, 84)
            .onKeyPress(.upArrow) {
                if totalItems > 0 { selectedIndex = (selectedIndex - 1 + totalItems) % totalItems }
                return .handled
            }
            .onKeyPress(.downArrow) {
                if totalItems > 0 { selectedIndex = (selectedIndex + 1) % totalItems }
                return .handled
            }
            .onKeyPress(.escape) {
                isPresented = false
                return .handled
            }
        }
        .onAppear {
            selectedIndex = 0
            DispatchQueue.main.async { fieldFocused = true }
        }
        .onChange(of: keyword) { _, _ in selectedIndex = 0 }
        // 自动保存/外部同步会让候选变少:收紧索引,避免没有高亮行、回车落到错误动作上
        .onChange(of: totalItems) { _, n in
            if selectedIndex >= n { selectedIndex = max(0, n - 1) }
        }
    }

    private func quickRow<Content: View>(selected: Bool, @ViewBuilder content: () -> Content, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(selected ? Color(nsColor: settings.theme.accent).opacity(0.14) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func confirmSelection() {
        if matches.indices.contains(selectedIndex) {
            jumpTo(matches[selectedIndex])
        } else if canCreateNew, selectedIndex == matches.count {
            // 只有「新建」行确实是当前高亮行才创建
            createAndClose()
        }
    }

    private func jumpTo(_ note: Note) {
        if store.select(note.id) {
            isPresented = false
            NotificationCenter.default.post(name: .shanjiFocusEditor, object: nil)
        }
    }

    private func createAndClose() {
        if store.createNote(titled: trimmed) {
            isPresented = false
            NotificationCenter.default.post(name: .shanjiFocusEditor, object: nil)
        }
    }
}

// MARK: - 外观与设置

struct AppearanceSheet: View {
    @ObservedObject var store: NoteStore
    @ObservedObject var sync: SyncController
    @EnvironmentObject private var settings: EditorSettings
    @Environment(\.dismiss) private var dismiss
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginItemNote = ""

    /// 预览用的示例:把标题、清单、强调、代码、引用都带上
    private static let sample = """
    周会记录 #工作

    今天把**发布流程**过了一遍,`灰度`先上。
    - [x] 整理需求
    - [ ] 约运维确认时间
    > 上线前记得通知客服。
    """

    private var displayFolderPath: String {
        let path = store.folder.path
        let home = NSHomeDirectory()
        // 必须按路径组件边界替换:/Users/ab/Notes 不是 /Users/a 的子目录,不能显示成 ~b/Notes
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("外观与设置")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }
            }
            // 预览用的就是编辑器本体,所见即所得
            NoteEditor(text: .constant(Self.sample), isFocused: .constant(false), settings: settings, isEnabled: false)
                .frame(height: 190)
                .background(Color(nsColor: settings.theme.background))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )
            Picker("主题", selection: $settings.themeID) {
                ForEach(EditorTheme.all) { theme in Text(theme.name).tag(theme.id) }
            }
            .pickerStyle(.segmented)
            Picker("字体", selection: $settings.fontID) {
                ForEach(NoteFont.allCases) { font in Text(font.name).tag(font.id) }
            }
            .pickerStyle(.segmented)
            sliderRow("字号", value: $settings.fontSize, range: EditorSettings.sizeRange)
            sliderRow("行距", value: $settings.lineSpacing, range: EditorSettings.spacingRange)

            Divider()

            HStack(spacing: 8) {
                Text("笔记目录")
                    .font(.system(size: 12))
                    .frame(width: 56, alignment: .leading)
                Text(displayFolderPath)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("访达") {
                    NSWorkspace.shared.open(store.folder)
                }
                .controlSize(.small)
                Button("更改…") { pickFolder() }
                    .controlSize(.small)
            }
            HStack {
                Toggle("登录时自动启动闪记", isOn: Binding(
                    get: { launchAtLogin },
                    set: { toggleLaunchAtLogin($0) }
                ))
                .font(.system(size: 12))
                Spacer()
                if !loginItemNote.isEmpty {
                    Text(loginItemNote)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Text("可将笔记目录选到 iCloud Drive 实现多台 Mac 自动同步；改动即时生效。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            Divider()

            SyncSettingsSection(controller: sync)
        }
        .padding(20)
        .frame(width: 520)
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = store.folder
        panel.prompt = "选择目录"
        if panel.runModal() == .OK, let url = panel.url, store.switchFolder(to: url) {
            // 协调器抱着的是旧目录的状态文件：不重建的话，旧目录的笔记会被当成「本地删除」推成墓碑
            sync.reconfigure()
        }
    }

    private func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginItemNote = ""
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginItemNote = "需移入「应用程序」后开启"
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12))
                .frame(width: 32, alignment: .leading)
            Slider(value: value, in: range, step: 1)
            Text("\(Int(value.wrappedValue))")
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 22)
        }
    }
}

// MARK: - 历史版本(双栏预览)

struct HistorySheet: View {
    @ObservedObject var store: NoteStore
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [HistoryEntry] = []
    @State private var selectedEntryId: String?
    @State private var pendingRestore: HistoryEntry?
    @State private var noteId: String?
    @State private var restoreError: String?
    @State private var showRestoreDialog = false
    @State private var copiedFeedback = false

    private var selectedEntry: HistoryEntry? {
        entries.first { $0.id == selectedEntryId } ?? entries.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("历史版本")
                    .font(.system(size: 14, weight: .semibold))
                if !entries.isEmpty {
                    Text("共 \(entries.count) 份")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }
            }
            .padding(14)
            if let restoreError {
                Text(restoreError)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
            Divider()
            if entries.isEmpty {
                Spacer()
                Text("还没有快照。编辑内容时会自动保留,每条笔记最多 20 份。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                HStack(spacing: 0) {
                    List(entries, selection: $selectedEntryId) { e in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(formatFullDate(e.date))
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                            HStack(spacing: 6) {
                                Text("\(e.content.count) 字")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Text(firstNonEmptyLine(e.content).isEmpty ? "(空)" : firstNonEmptyLine(e.content))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(e.id)
                    }
                    .frame(width: 220)

                    Divider()

                    if let entry = selectedEntry {
                        VStack(spacing: 0) {
                            HStack(spacing: 10) {
                                let delta = entry.content.count - store.draft.count
                                let deltaText = delta == 0 ? "字数与当前一致" : (delta > 0 ? "比当前多 \(delta) 字" : "比当前少 \(-delta) 字")
                                Text(deltaText)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button(copiedFeedback ? "已复制" : "复制内容") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(entry.content, forType: .string)
                                    copiedFeedback = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedFeedback = false }
                                }
                                .font(.system(size: 11))
                                Button("恢复此版本") {
                                    pendingRestore = entry
                                    showRestoreDialog = true
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .font(.system(size: 11))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            Divider()
                            ScrollView {
                                Text(entry.content.isEmpty ? "(空白)" : entry.content)
                                    .font(.system(size: 13))
                                    .lineSpacing(5)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            }
                        }
                    }
                }
            }
        }
        .frame(width: 680, height: 480)
        .onAppear {
            // 先把防抖中的保存落盘:这次保存可能刚好产生新快照,列表要包含它
            store.flushPendingSave()
            if let id = store.selectedId {
                noteId = id
                entries = store.historyEntries(id: id)
                selectedEntryId = entries.first?.id
            }
        }
        // 打开期间选中笔记被外部删除/同步切换:旧快照与另一篇草稿的对比没有意义,直接关掉
        .onChange(of: store.selectedId) { _, newId in
            if newId != noteId { dismiss() }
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
