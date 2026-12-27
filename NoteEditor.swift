// NoteEditor.swift — 编辑区本体(AppKit TextKit):NSTextView + 自绘布局管理器。
//
// 文本里永远是原始 Markdown,存盘内容与用户敲的逐字一致。列表前缀、链接地址、分隔线、
// 围栏这类「标记」在光标不在时换成 0.1pt 字体(宽度≈0,不占位),由布局管理器在原位画
// 圆点/勾选框/序号/横线;光标一进入标记范围就恢复成淡色原文。全程只改属性,不动字符。
//
// 坐标约定:NSTextView 为翻转坐标(isFlipped == true, y 向下),所有行矩形都是「文字容器坐标」,画的时候加上 origin。

import AppKit
import SwiftUI

extension NSAttributedString.Key {
    /// 行内链接,值是 URL 字符串(⌘ 点击打开)
    static let noteLink = NSAttributedString.Key("shanji.link")
    /// 行内代码(背景由布局管理器画)
    static let noteCode = NSAttributedString.Key("shanji.code")
    /// 行内标签,值是标签名(⌘ 点击筛选)
    static let noteTag = NSAttributedString.Key("shanji.tag")
}

/// 隐藏标记用的字体:0.1pt。实测 6 个字符只占 0.2pt,且不影响行高
private let hiddenFont = NSFont.systemFont(ofSize: 0.1)
/// 隐藏标记用的透明色。Run 之间按对象身份比较颜色,所以固定用这一个对象
private let hiddenColor = NSColor.clear
/// 上样式时归本文件管的属性键;其余键(输入法组词标注等)不碰
private let managedKeys: [NSAttributedString.Key] = [
    .font, .foregroundColor, .underlineStyle, .underlineColor, .strikethroughStyle, .paragraphStyle, .noteLink, .noteCode, .noteTag,
]

/// 汉字、假名、全角标点:系统字体(SF)里没有这些字形。返回占用的 UTF-16 单元数,0 表示不是
private func cjkUnits(_ units: [UInt16], at i: Int) -> Int {
    let u = units[i]
    if (0xD800...0xDBFF).contains(u), i + 1 < units.count, (0xDC00...0xDFFF).contains(units[i + 1]) {
        let point = 0x10000 + (Int(u) - 0xD800) * 0x400 + (Int(units[i + 1]) - 0xDC00)
        return (0x20000...0x323AF).contains(point) ? 2 : 0      // 扩展 B 区及以后的罕见汉字
    }
    let cjk = (0x2E80...0x9FFF).contains(u) || (0xF900...0xFAFF).contains(u)
        || (0xFE30...0xFE4F).contains(u) || (0xFF00...0xFFEF).contains(u)
    return cjk ? 1 : 0
}

/// 一套主题在某一外观(亮/暗)下的具体颜色
struct ResolvedColors {
    let background: NSColor
    let text: NSColor
    let secondary: NSColor
    let accent: NSColor
    let link: NSColor
    let codeBackground: NSColor
    let rule: NSColor
    let warning: NSColor
    /// 弱化的标记(井号、星号)
    let dim: NSColor
    let linkUnderline: NSColor
    let quoteBar: NSColor
    let selection: NSColor
    let selectionInactive: NSColor

    init(_ p: Palette) {
        background = p.background; text = p.text; secondary = p.secondary; accent = p.accent
        link = p.link; codeBackground = p.codeBackground; rule = p.rule; warning = p.warning
        dim = p.secondary.withAlphaComponent(0.55)
        linkUnderline = p.link.withAlphaComponent(0.35)
        quoteBar = p.accent.withAlphaComponent(0.5)
        selection = p.accent.withAlphaComponent(0.28)
        selectionInactive = p.accent.withAlphaComponent(0.14)
    }
}

/// 只圆上下两端的圆角矩形(翻转坐标,y 向下:minY 为顶,maxY 为底)
private func roundedPath(_ rect: NSRect, radius: CGFloat, top: Bool, bottom: Bool) -> CGPath {
    let path = CGMutablePath()
    let rt = top ? radius : 0, rb = bottom ? radius : 0
    func turn(_ corner: CGPoint, _ next: CGPoint, _ r: CGFloat) {
        if r > 0 { path.addArc(tangent1End: corner, tangent2End: next, radius: r) } else { path.addLine(to: corner) }
    }
    path.move(to: NSPoint(x: rect.minX + rt, y: rect.minY))
    turn(NSPoint(x: rect.maxX, y: rect.minY), NSPoint(x: rect.maxX, y: rect.minY + rt), rt)
    path.addLine(to: NSPoint(x: rect.maxX, y: rect.maxY - rb))
    turn(NSPoint(x: rect.maxX, y: rect.maxY), NSPoint(x: rect.maxX - rb, y: rect.maxY), rb)
    path.addLine(to: NSPoint(x: rect.minX + rb, y: rect.maxY))
    turn(NSPoint(x: rect.minX, y: rect.maxY), NSPoint(x: rect.minX, y: rect.maxY - rb), rb)
    path.addLine(to: NSPoint(x: rect.minX, y: rect.minY + rt))
    turn(NSPoint(x: rect.minX, y: rect.minY), NSPoint(x: rect.minX + rt, y: rect.minY), rt)
    path.closeSubpath()
    return path
}

// MARK: - 上样式:解析结果 → 文本属性

@MainActor
final class NoteStyler: NSObject, NSTextStorageDelegate {
    struct Line {
        var range: NSRange              // 绝对偏移,不含换行
        var style = LineStyle(range: NSRange(location: 0, length: 0))
        var inlines: [InlineStyle] = []
        var inCodeAfter = false         // 过了这一行之后是否在围栏代码块里
        /// 过了这一行之后开着的围栏(字符+长度);nil = 不在代码块里。关闭判定要看开围栏,不能只记 Bool
        var fenceAfter: (char: Character, count: Int)? = nil
        var revealed = false            // 块级隐藏标记当前是否显示着(光标在里面)
        var revealedInlines: [Bool] = [] // 各行内隐藏标记当前是否显示着(按行内元素独立显隐)
        var hasHidden = false
        var indent: CGFloat = 0         // 标记槽的起点(嵌套缩进)
        var slot: CGFloat = 0           // 标记槽宽;正文从 indent + slot 开始
        var links: [LinkHit] = []       // 行内的裸链接(系统识别器的结果)
        var linksPending = false        // 这一行很长:links 沿用旧行的,后台重新识别后补上或更正
        fileprivate var written: [Segment] = [] // 上次写进文本存储的样式段(相对行首)
        var text: String? = nil          // 这一行上次解析时的文字(只给够长的行留,见 textKeptAbove)
    }

    /// 超过这个长度(UTF-16 单元)的行留一份文字,用来算出改动到底动了哪几个字(见 exactEdit)。
    /// 更短的行按保守范围重写也快,不值得多占内存
    static let textKeptAbove = 150

    /// 上次写进文本存储的一段样式。位置和样式都没变的段,存储里已经是它,不必再读出来逐键比较
    fileprivate struct Segment: Equatable {
        var range: NSRange
        var run: Run
        var para: NSParagraphStyle

        static func == (a: Segment, b: Segment) -> Bool { a.range == b.range && a.run == b.run && a.para === b.para }
    }

    let settings: EditorSettings
    weak var storage: NSTextStorage?
    /// 字符被改动后回调(交给 SwiftUI 绑定去存盘)
    var onTextChange: ((String) -> Void)?
    /// 输入法是否正在组词(组词期间不回写草稿,避免未确认的拼音触发自动保存和改名)
    var isComposing: (() -> Bool)?
    /// 当前的光标/选区(重排时用它判断标记显隐)
    var currentSelection: (() -> NSRange)?
    /// 外观或主题色板变化后回调(用于刷新光标色、选区色、默认输入色)
    var onPaletteChange: (() -> Void)?
    /// 解析相对附件路径(由 NoteStore 注入,限定在笔记目录内)
    var resolveAssetURL: ((String) -> URL?)?
    private let imageCache = NSCache<NSString, NSImage>()

    private(set) var lines: [Line] = []
    private var restyling = false
    private var titleEnd = 0            // 标题行的末尾偏移
    private var lastSelection = NSRange(location: 0, length: 0)
    /// 上一次 restyle / selectionChanged / finishLinkScan 实际往文本存储里写了几段(排查和测试用)
    private(set) var writes = 0
    private(set) var styleKey = ""
    private var paletteKey = ""
    /// 当前外观下的具体颜色。文本属性里不能放随系统切换的动态颜色:
    /// 那样 TextKit 会把汉字排成零宽(实测),英文却正常,很隐蔽
    private(set) var colors = ResolvedColors(Palette(background: .black, sidebar: .black, surface: .black, text: .black,
                                                      secondary: .black, accent: .black, link: .black, codeBackground: .black,
                                                      rule: .black, warning: .black))
    private var fontCache: [String: NSFont] = [:]
    private var paraCache: [String: NSParagraphStyle] = [:]

    init(settings: EditorSettings) {
        self.settings = settings
        super.init()
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange, changeInLength delta: Int) {
        MainActor.assumeIsolated {
            guard editedMask.contains(.editedCharacters), !restyling else { return }
            let text = textStorage.string
            restyle(around: editedRange, delta: delta)
            if isComposing?() != true {
                onTextChange?(text)
            }
        }
    }

    // MARK: 字体与尺寸(随外观设置变化,按需缓存)

    private var S: CGFloat { settings.fontSize }
    private func cached(_ key: String, _ make: () -> NSFont) -> NSFont {
        if let f = fontCache[key] { return f }
        let f = make()
        fontCache[key] = f
        return f
    }
    var bodyFont: NSFont { cached("body") { settings.font(S) } }
    var monoFont: NSFont { cached("mono") { NSFont.monospacedSystemFont(ofSize: max(10, S - 2), weight: .regular) } }
    var markerFont: NSFont { cached("marker") { settings.font((S * 0.86).rounded()) } }
    var titleFont: NSFont { cached("title") { settings.font(S * 1.6, weight: .semibold) } }
    private var boldFont: NSFont { cached("bold") { NSFontManager.shared.convert(settings.font(S), toHaveTrait: .boldFontMask) } }
    private var italicFont: NSFont { cached("italic") { NSFontManager.shared.convert(settings.font(S), toHaveTrait: .italicFontMask) } }
    func heading(_ level: Int) -> NSFont {
        let scale: [CGFloat] = [1.42, 1.24, 1.1, 1, 1, 0.96]
        let weights: [NSFont.Weight] = [.semibold, .semibold, .semibold, .semibold, .medium, .regular]
        let i = min(5, max(0, level - 1))
        return cached("h\(i)") { settings.font(S * scale[i], weight: weights[i]) }
    }
    /// 勾选框边长
    var markerSide: CGFloat { min(18, max(13, (S * 0.82).rounded())) }
    /// 列表标记槽:勾选框宽 + 9pt 间距。圆点、序号共用同一槽宽,不同列表的正文左对齐
    var markerSlot: CGFloat { markerSide + 9 }

    // MARK: 重排

    /// 整篇重新上样式(切换笔记、换主题字体之后)
    func restyleAll() {
        lines = []
        restyle(around: NSRange(location: 0, length: storage?.length ?? 0), delta: 0)
    }

    /// 系统外观(亮/暗)或主题变了:换一套具体颜色,整篇重排
    func updateAppearance(_ appearance: NSAppearance) {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let key = "\(settings.themeID)|\(dark)"
        guard key != paletteKey else { return }
        paletteKey = key
        colors = ResolvedColors(dark ? settings.theme.dark : settings.theme.light)
        restyleAll()
        onPaletteChange?()
    }

    /// 只重排改动涉及的行。行与行之间只有两种依赖:首个非空行是标题、围栏之后的行算代码。
    /// 从改动处往后逐行比较,遇到与旧行类型一致(且围栏状态也一致)的一行就停,后面照搬旧行
    private func restyle(around edited: NSRange, delta: Int) {
        guard let storage else { return }
        restyling = true
        defer { restyling = false }
        // 整次重排包成一个编辑事务：排版器只在最后收到一次通知。不包的话每写一行属性都会
        // 通知一次，排版器每次回头把前面的属性重新修正一遍，打开长笔记的耗时随行数平方增长
        // （2400 行实测 8 秒，包起来 0.45 秒）
        storage.beginEditing()
        defer { storage.endEditing() }
        let fontsChanged = styleKey != settings.styleKey
        if fontsChanged {
            fontCache.removeAll()
            paraCache.removeAll()
            styleKey = settings.styleKey
        }
        let s = storage.string as NSString
        let ranges = MarkdownParser.lineRanges(in: s)
        var old = lines
        lines = []
        lines.reserveCapacity(ranges.count)
        guard !ranges.isEmpty else { titleEnd = 0; return }
        if fontsChanged { for k in old.indices { old[k].written = [] } }   // 字体变了:之前写的样式段作废

        let title = MarkdownParser.titleRange(in: s)
        var start = lineIndex(containing: edited.location, in: ranges)
        var forcedEnd = lineIndex(containing: max(0, NSMaxRange(edited) - 1), in: ranges)
        if let t = title { forcedEnd = max(forcedEnd, lineIndex(containing: t.location, in: ranges)) }
        if edited.location <= titleEnd {      // 改动落在旧标题上或之前:标题可能换行、被降级
            start = 0
            forcedEnd = max(forcedEnd, lineIndex(containing: min(s.length, titleEnd + delta), in: ranges))
        }
        if start > 0 { lines.append(contentsOf: old.prefix(start)) }

        var fence = start > 0 ? old[start - 1].fenceAfter : nil
        // 这次改动之前对应的旧行:
        // - 编辑区间之后的行按 loc - delta 找回原行(不能先查 loc,否则可能撞上别的旧行)
        // - 编辑起点之前或起点上的行按 loc 找回原行
        // - 落在编辑区间内部的新增/替换行没有对应旧行,返回 nil
        func previousLine(_ i: Int) -> Line? {
            let loc = ranges[i].location
            if loc >= NSMaxRange(edited) {
                return index(atLocation: loc - delta, in: old).map { old[$0] }
            }
            if loc <= edited.location {
                return index(atLocation: loc, in: old).map { old[$0] }
            }
            return nil
        }
        var i = start
        while i < ranges.count {
            var line = makeLine(ranges[i], in: s, fence: &fence, isTitle: title?.location == ranges[i].location,
                                previous: previousLine(i), edited: edited, delta: delta)
            if i > forcedEnd {
                let oldLoc = ranges[i].location - delta
                if let j = index(atLocation: oldLoc, in: old), old[j].style.kind == line.style.kind,
                   old[j].inCodeAfter == (fence != nil), old[j].fenceAfter?.char == fence?.char,
                   old[j].fenceAfter?.count == fence?.count, old[j].range.length == line.range.length {
                    for k in j..<old.count {
                        var carried = old[k]
                        carried.range.location += delta
                        lines.append(carried)
                    }
                    break
                }
            }
            // 刚改过的行沿用不了旧行的显隐状态(光标还在标记里就继续显示着)
            if i <= forcedEnd, let j = index(containing: edited.location, in: old), j < old.count {
                line.revealed = old[j].revealed
            }
            apply(&line, in: s, storage: storage)
            lines.append(line)
            i += 1
        }
        // 重排过的行按当前光标再判一次显隐(例如换行后光标落到了别的行)
        let sel = currentSelection?() ?? lastSelection
        for k in start..<min(i, lines.count) where lines[k].hasHidden {
            let revealed = isRevealed(lines[k], sel)
            let inlineMask = inlineRevealMask(lines[k], sel)
            if revealed != lines[k].revealed || inlineMask != lines[k].revealedInlines {
                lines[k].revealed = revealed
                lines[k].revealedInlines = inlineMask
                apply(&lines[k], in: s, storage: storage)
            }
        }
        titleEnd = title.map(NSMaxRange) ?? 0
    }

    /// 旧行里记的范围(相对行首)对应到改动之后:整个在改动之前的原样保留,整个在改动之后的平移 delta,
    /// 压着改动的作废。editStart / editEnd 是被替换掉的旧范围(相对行首)
    static func shifted(_ r: NSRange, editStart: Int, editEnd: Int, delta: Int) -> NSRange? {
        if NSMaxRange(r) <= editStart { return r }
        if r.location >= editEnd { return NSRange(location: r.location + delta, length: r.length) }
        return nil
    }

    private func lineIndex(containing loc: Int, in ranges: [NSRange]) -> Int {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ranges[mid].location <= loc { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }

    /// 旧表里包含某个位置的行(位置正好是行尾时取后一行)
    private func index(containing loc: Int, in table: [Line]) -> Int? {
        var lo = 0, hi = table.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(table[mid].range) <= loc { lo = mid + 1 } else { hi = mid }
        }
        return lo < table.count ? lo : nil
    }

    private func index(atLocation loc: Int, in table: [Line]) -> Int? {
        var lo = 0, hi = table.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if table[mid].range.location < loc { lo = mid + 1 } else { hi = mid }
        }
        return lo < table.count && table[lo].range.location == loc ? lo : nil
    }

    /// 行表里按位置查行(空行长度为 0,靠位置区分)
    func lineIndex(atLocation loc: Int) -> Int? { index(atLocation: loc, in: lines) }

    /// 软折行的某个视觉 fragment 属于哪条逻辑行:fragment 起点可以在行中间,按行首查会查不到,
    /// 折行后的代码底色、引用竖线会整段漏画
    func lineIndex(forFragment loc: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].range.location <= loc { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? lo - 1 : nil
    }

    /// 光标所在的行。落在行尾时算作刚结束的那一行(回车续行要看它);
    /// 位置正好是某行行首时就是那一行——空行长度为 0 也一样,否则空白行上的 ⇧⌘L / 回车会作用到上一行
    func lineIndex(forCaret loc: Int) -> Int? {
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].range.location < loc { lo = mid + 1 } else { hi = mid }
        }
        if lo < lines.count, lines[lo].range.location == loc { return lo }
        return lo > 0 ? lo - 1 : nil
    }

    /// 这一行里真正被替换掉的旧范围(相对行首)和这一行自己的长度变化。
    /// NSTextStorage 报给代理的改动范围会一直伸到段落末尾:在行中间打一个字,报来的是「从光标到行尾都变了」,
    /// 照它算,后面的样式段和裸链接全得作废重写、重新识别。把旧行的文字(见 Line.text)和现在的逐字对一下
    /// (共同的前缀、共同的后缀),就知道其实只动了一个字。对不上(旧行没留文字)返回 nil,按报来的范围保守处理
    private func exactEdit(previous: Line, newRange r: NSRange, in s: NSString, reported: NSRange) -> (start: Int, end: Int, delta: Int)? {
        guard let oldLine = previous.text else { return nil }
        let old = oldLine as NSString
        var a = [UInt16](repeating: 0, count: old.length)
        var b = [UInt16](repeating: 0, count: r.length)
        old.getCharacters(&a)
        s.getCharacters(&b, range: r)
        // 改动范围只往后伸,起点是真的:起点之前两段必须逐字相同,否则不认
        let start = reported.location - r.location
        let prefixSame = start > 0 && a.withUnsafeBytes { pa in b.withUnsafeBytes { pb in memcmp(pa.baseAddress, pb.baseAddress, start * 2) == 0 } }
        guard start >= 0, start <= min(a.count, b.count), start == 0 || prefixSame else { return nil }
        var common = 0
        while common < a.count - start, common < b.count - start, a[a.count - 1 - common] == b[b.count - 1 - common] { common += 1 }
        return (start, a.count - common, b.count - a.count)
    }

    private func makeLine(_ r: NSRange, in s: NSString, fence: inout (char: Character, count: Int)?, isTitle: Bool,
                          previous: Line?, edited: NSRange, delta: Int) -> Line {
        var line = Line(range: r)
        let text = s.substring(with: r)
        line.text = r.length > Self.textKeptAbove ? text : nil
        // 被这次改动替换掉的旧范围(相对行首);上一行记的样式段和裸链接按它对到改动之后。
        // 1) 完全在编辑区间之后的行:正文没变,旧样式段相对行首的偏移原样有效(不能套全局 delta)
        // 2) 编辑完全落在本行内(edited 可能顺带包含本行末尾的 \n,且未增删换行):
        //    优先用 exactEdit,否则旧终点 = NSMaxRange(edited) - delta(edited 是编辑后的新范围)
        // 3) 跨行编辑压到本行:行内相对偏移不可靠,放弃旧缓存
        let untouchedAfterEdit = r.location >= NSMaxRange(edited)
        let lineFullEnd = NSMaxRange(s.lineRange(for: NSRange(location: r.location, length: 0)))
        let singleLineEdit: Bool
        if let previous, !untouchedAfterEdit {
            singleLineEdit = edited.location >= r.location && NSMaxRange(edited) <= lineFullEnd
                && (r.length - previous.range.length == delta)
        } else {
            singleLineEdit = false
        }
        let editStart: Int, editEnd: Int, editDelta: Int
        let linkPrevious: Line?
        if let previous, untouchedAfterEdit {
            line.written = previous.written
            (editStart, editEnd, editDelta) = (0, 0, 0)
            linkPrevious = nil
        } else if let previous, singleLineEdit {
            if let e = exactEdit(previous: previous, newRange: r, in: s, reported: edited) {
                (editStart, editEnd, editDelta) = (e.start, e.end, e.delta)
            } else {
                editStart = edited.location - r.location
                editEnd = max(editStart, NSMaxRange(edited) - delta - r.location)
                editDelta = delta
            }
            line.written = previous.written.compactMap { seg in
                Self.shifted(seg.range, editStart: editStart, editEnd: editEnd, delta: editDelta).map { Segment(range: $0, run: seg.run, para: seg.para) }
            }
            linkPrevious = previous
        } else {
            (editStart, editEnd, editDelta) = (0, 0, 0)
            linkPrevious = nil
        }
        let wasInCode = fence != nil
        var style = MarkdownParser.line(text, isTitle: isTitle)
        style.range = NSRange(location: 0, length: r.length)
        if let open = fence {
            // 关闭行要同字符、长度够、只跟空白:``` 块里的 ~~~ 不会把代码提前关掉
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if style.kind == .codeFence, MarkdownParser.isFenceClose(trimmed, of: open) {
                fence = nil
            } else {
                style.kind = .code
                style.hiddenMarks = []
            }
        } else if style.kind == .codeFence {
            fence = MarkdownParser.fenceRun(text.trimmingCharacters(in: .whitespaces))
        }
        line.style = style
        line.inCodeAfter = fence != nil
        line.fenceAfter = fence
        line.hasHidden = !style.hiddenMarks.isEmpty
        if !wasInCode, style.kind != .codeFence {
            (line.links, line.linksPending) = resolveLinks(for: text, at: r, previous: linkPrevious, editStart: editStart, editEnd: editEnd, delta: editDelta)
            setInlines(&line, text: text)
        }
        switch style.kind {
        case .bullet, .checklist, .numbered:
            line.indent = indentWidth(style.leading)
            if case .numbered(let n) = style.kind {
                let delim = style.prefix.flatMap { $0.dropLast().last }.map(String.init) ?? "."
                // 最多按两位数留槽(三位数及以上按实际位宽),同列表各项正文对齐
                let ref = String(repeating: "8", count: max(2, String(n).count)) + delim
                line.slot = (ref as NSString).size(withAttributes: [.font: markerFont]).width + 9
            } else {
                line.slot = markerSlot
            }
        case .quote:
            line.indent = indentWidth(style.leading)
        default:
            break
        }
        return line
    }

    /// 解析行内样式,并记下这一行有哪些标记要跟着光标显隐
    private func setInlines(_ line: inout Line, text: String) {
        line.inlines = MarkdownParser.inline(text, detected: line.links)
        line.revealedInlines = Array(repeating: false, count: line.inlines.count)
        for inl in line.inlines where !inl.hiddenMarks.isEmpty { line.hasHidden = true }
    }

    /// 行内的裸链接。一般的行当场识别。很长的行(识别器对它很慢,一行 6000 字要 30 毫秒)击键时不动识别器:
    /// 先沿用旧行里离改动较远的链接,等手停下来由 scanPendingLinks() 在后台把整行重新识别一遍,回来再补上或更正。
    /// 紧贴改动的链接可能被改动拉长或截短,先不显示
    private func resolveLinks(for text: String, at range: NSRange, previous: Line?, editStart: Int, editEnd: Int, delta: Int) -> (hits: [LinkHit], pending: Bool) {
        guard text.contains(".") || text.contains("://") else { return ([], false) }
        guard (text as NSString).length > Self.linkSyncLimit, let previous, previous.range.location == range.location,
              editStart > 0 || editEnd < previous.range.length else {   // 旧行至少留下一部分才是「接着改」,整行换掉的老实识别
            return (MarkdownParser.detectLinks(in: text), false)
        }
        scheduleLinkScan()
        return (previous.links.compactMap { hit in
            if NSMaxRange(hit.range) < editStart { return hit }
            guard hit.range.location > editEnd else { return nil }
            return LinkHit(range: NSRange(location: hit.range.location + delta, length: hit.range.length), url: hit.url)
        }, true)
    }

    // MARK: 长行里的裸链接

    /// 超过这个长度(UTF-16 单元)的行,裸链接的识别放到后台去(见 resolveLinks)
    static let linkSyncLimit = 2000
    private let linkQueue = DispatchQueue(label: "shanji.link-scan", qos: .utility)
    private var linkScanScheduled = false

    /// 手停下来一小会儿再扫描:连着打字时不白跑
    private func scheduleLinkScan() {
        guard !linkScanScheduled else { return }
        linkScanScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.linkScanScheduled = false
            self.scanPendingLinks()
        }
    }

    /// 把等着核对的行整行交给系统识别器(后台线程),结果回到主线程后补上样式。
    /// 核对期间又被改过的行不算数,那一次改动已经重新排了一次扫描
    func scanPendingLinks() {
        guard let storage else { return }
        let s = storage.string as NSString
        let texts = lines.indices.filter { lines[$0].linksPending }.map { s.substring(with: lines[$0].range) }
        guard !texts.isEmpty else { return }
        linkQueue.async { [weak self] in
            let found = texts.map { MarkdownParser.detectLinks(in: $0) }
            guard let self else { return }
            DispatchQueue.main.async { self.finishLinkScan(texts, found) }
        }
    }

    private func finishLinkScan(_ texts: [String], _ found: [[LinkHit]]) {
        guard let storage, restyling == false else { return }
        let s = storage.string as NSString
        let sel = currentSelection?() ?? lastSelection
        restyling = true
        defer { restyling = false }
        storage.beginEditing()
        defer { storage.endEditing() }
        for (text, links) in zip(texts, found) {
            guard let k = lines.firstIndex(where: { $0.linksPending && s.substring(with: $0.range) == text }) else { continue }
            lines[k].linksPending = false
            lines[k].links = links
            setInlines(&lines[k], text: text)
            lines[k].revealed = isRevealed(lines[k], sel)
            lines[k].revealedInlines = inlineRevealMask(lines[k], sel)
            apply(&lines[k], in: s, storage: storage)
        }
    }

    /// 某个字体的苹方搭档:同字号,中粗及以上的字重配苹方 Semibold,斜体用字体矩阵做 11° 倾斜(苹方没有斜体)
    private func cjkFont(for font: NSFont) -> NSFont? {
        guard font.pointSize > 5 else { return nil }          // 隐藏标记的极小字体不动
        let name = font.fontName
        if name.contains("PingFang") || name.contains("Songti") || name.contains("STSong") { return nil }
        let traits = NSFontManager.shared.traits(of: font)
        let weight = (font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat ?? 0
        let heavy = traits.contains(.boldFontMask) || weight >= 0.2
        let italic = traits.contains(.italicFontMask)
        return cached("cjk|\(name)|\(font.pointSize)|\(heavy)|\(italic)") {
            guard let face = NSFont(name: heavy ? "PingFangSC-Semibold" : "PingFangSC-Regular", size: font.pointSize) else { return font }
            guard italic else { return face }
            // x' = x + 0.2y:y 向上,顶部件右移
            let skew = NSAffineTransform()
            skew.transformStruct = NSAffineTransformStruct(m11: 1, m12: 0, m21: 0.2, m22: 1, tX: 0, tY: 0)
            return NSFont(descriptor: face.fontDescriptor.withMatrix(skew as AffineTransform), size: font.pointSize) ?? face
        }
    }

    /// 嵌套缩进:每个空格 0.42 字号,制表符算 4 个,最多 12 个单位
    private func indentWidth(_ leading: String) -> CGFloat {
        var units: CGFloat = 0
        for ch in leading { units += ch == "\t" ? 4 : 1 }
        return min(units, 12) * (S * 0.42)
    }

    /// 一段文字的外观(合并成文本属性之前的样子)
    fileprivate struct Run: Equatable {
        var font: NSFont
        var color: NSColor
        var underline = false
        var strike = false
        var code = false
        var link: String? = nil
        var tag: String? = nil

        /// 同一种样式的字体、颜色都取自同一个缓存对象,比对象身份就够了。
        /// 合并相邻的同样式字符时一行要比较几千次,逐个走 isEqual 不划算
        static func == (a: Run, b: Run) -> Bool {
            a.font === b.font && a.color === b.color && a.underline == b.underline && a.strike == b.strike
                && a.code == b.code && a.link == b.link && a.tag == b.tag
        }
    }

    private func apply(_ line: inout Line, in s: NSString, storage: NSTextStorage) {
        let n = line.range.length
        guard n > 0 else { return }
        let theme = colors
        let kind = line.style.kind
        var base = Run(font: bodyFont, color: theme.text)
        var before: CGFloat = 0, after: CGFloat = 0, indent: CGFloat = 0, tailIndent: CGFloat = 0, minHeight: CGFloat = 0
        switch kind {
        case .title:
            base.font = titleFont
            after = 8
        case .heading(let level):
            base.font = heading(level)
            before = [16, 13, 10, 8, 6, 6][min(5, max(0, level - 1))]
        case .quote:
            indent = line.indent + 16
        case .bullet, .checklist, .numbered:
            indent = line.indent + line.slot
        case .rule:
            before = 8; after = 8; minHeight = 1
            base.color = theme.dim
        case .codeFence:
            before = 3; after = 3; indent = 14; tailIndent = -14; minHeight = 1
            base.color = theme.dim
        case .code:
            indent = 14; tailIndent = -14
            base.font = monoFont
        case .image(_, let path):
            before = 6; after = 6
            base.color = theme.dim
            if !line.revealed, let img = cachedImage(for: path) {
                minHeight = imageDisplaySize(for: img).height
            }
        case .plain:
            break
        }
        var runs = [Run](repeating: base, count: n)
        func dim(_ r: NSRange) {
            guard r.location >= 0, NSMaxRange(r) <= n else { return }
            for i in r.location..<NSMaxRange(r) { runs[i].color = theme.dim }
        }
        if kind != .code {
            for r in line.style.dimMarks { dim(r) }
            for (idx, inl) in line.inlines.enumerated() {
                let textRange = inl.textRange
                switch inl.kind {
                case .code:
                    guard NSMaxRange(textRange) <= n else { continue }
                    for i in textRange.location..<NSMaxRange(textRange) { runs[i].font = monoFont; runs[i].code = true }
                case .link(let url):
                    guard NSMaxRange(inl.range) <= n else { continue }
                    for i in inl.range.location..<NSMaxRange(inl.range) { runs[i].link = url }
                    for i in textRange.location..<NSMaxRange(textRange) { runs[i].color = theme.link; runs[i].underline = true }
                case .tag(let name):
                    guard NSMaxRange(inl.range) <= n else { continue }
                    for i in inl.range.location..<NSMaxRange(inl.range) {
                        runs[i].color = theme.accent
                        runs[i].tag = name
                    }
                case .bold:
                    guard NSMaxRange(textRange) <= n else { continue }
                    for i in textRange.location..<NSMaxRange(textRange) { runs[i].font = boldFont }
                case .italic:
                    guard NSMaxRange(textRange) <= n else { continue }
                    for i in textRange.location..<NSMaxRange(textRange) { runs[i].font = italicFont }
                case .strike:
                    guard NSMaxRange(textRange) <= n else { continue }
                    for i in textRange.location..<NSMaxRange(textRange) { runs[i].strike = true }
                }
                for r in inl.dimMarks { dim(r) }
                let inlRevealed = idx < line.revealedInlines.count && line.revealedInlines[idx]
                for r in inl.hiddenMarks where r.location >= 0 && NSMaxRange(r) <= n {
                    for i in r.location..<NSMaxRange(r) {
                        if inlRevealed {
                            runs[i].color = theme.dim
                        } else {
                            runs[i].font = hiddenFont
                            runs[i].color = hiddenColor
                            runs[i].underline = false
                            runs[i].code = false
                        }
                    }
                }
            }
            // 已勾选待办项:正文柔和淡化并加删除线,与未完成项一眼分层
            if case .checklist(checked: true) = kind, let prefixEnd = line.style.hangIndentAt, prefixEnd < n {
                for i in prefixEnd..<n where runs[i].font.pointSize > 5 {
                    runs[i].color = theme.secondary
                    runs[i].strike = true
                }
            }
        }
        // 块级隐藏标记(列表/引用前缀、分隔线、代码围栏):光标不在就缩成 0.1pt;光标进来了显示成淡色原文
        for r in line.style.hiddenMarks where r.location >= 0 && NSMaxRange(r) <= n {
            for i in r.location..<NSMaxRange(r) {
                if line.revealed {
                    runs[i].color = theme.dim
                } else {
                    runs[i].font = hiddenFont
                    runs[i].color = hiddenColor
                    runs[i].underline = false
                    runs[i].code = false
                }
            }
        }

        // 中日文字符显式换成苹方(字重配对)。交给 TextKit 自动回退的话:字重会丢(中文加粗看不出来),
        // 而且实测某些状态下回退出来的汉字宽度是 0,深浅色下表现还不一致,不可靠
        var units = [UInt16](repeating: 0, count: n)
        s.getCharacters(&units, range: line.range)
        // 同一种字体在一行里会出现成百上千次：苹方搭档按字体对象在这一行里记一下，
        // 不必每个字都去拼缓存键、再问一遍 NSFontManager（原先一个 6000 字的段落，光这一步每键就要 5 毫秒左右）
        var partners: [ObjectIdentifier: NSFont] = [:]
        var native = Set<ObjectIdentifier>() // 本身就是苹方/宋体，不用换
        func partner(_ font: NSFont) -> NSFont? {
            let key = ObjectIdentifier(font)
            if let f = partners[key] { return f }
            if native.contains(key) { return nil }
            guard let f = cjkFont(for: font) else { native.insert(key); return nil }
            partners[key] = f
            return f
        }
        var i = 0
        while i < n {
            let width = cjkUnits(units, at: i)
            if width > 0, runs[i].font.pointSize > 5, let f = partner(runs[i].font) {
                for k in 0..<width where i + k < n { runs[i + k].font = f }
            }
            i += max(width, 1)
        }

        let para = paragraphStyle(before: before, after: after, indent: indent, tailIndent: tailIndent, minHeight: minHeight)
        // 和上次写进去的样式段逐段对:位置、样式都没变的那一段,存储里的属性就是它,跳过。
        // 不然每敲一个键都要把整行几千段各读一遍属性再逐键比较(6000 字、125 个链接的一行,每键 5 毫秒)
        let previous = line.written
        var written: [Segment] = []
        var k = 0
        i = 0
        while i < n {
            var j = i + 1
            while j < n, runs[j] == runs[i] { j += 1 }
            let segment = Segment(range: NSRange(location: i, length: j - i), run: runs[i], para: para)
            while k < previous.count, previous[k].range.location < i { k += 1 }
            if k < previous.count, previous[k] == segment {
                k += 1
            } else {
                write(NSRange(location: line.range.location + i, length: j - i), runs[i], para, into: storage)
            }
            written.append(segment)
            i = j
        }
        line.written = written
    }

    private func paragraphStyle(before: CGFloat, after: CGFloat, indent: CGFloat, tailIndent: CGFloat, minHeight: CGFloat) -> NSParagraphStyle {
        let key = "\(settings.lineSpacing)|\(before)|\(after)|\(indent)|\(tailIndent)|\(minHeight)"
        if let p = paraCache[key] { return p }
        let p = NSMutableParagraphStyle()
        p.lineSpacing = settings.lineSpacing
        p.paragraphSpacingBefore = before
        p.paragraphSpacing = after
        p.headIndent = indent
        p.firstLineHeadIndent = indent
        if tailIndent != 0 { p.tailIndent = tailIndent }
        if minHeight > 0 { p.minimumLineHeight = minHeight }
        let frozen = p.copy() as! NSParagraphStyle
        paraCache[key] = frozen
        return frozen
    }

    /// 与现有属性逐键比较,没变就不写(免得每次击键都让整行重新布局)
    private func write(_ range: NSRange, _ run: Run, _ para: NSParagraphStyle, into storage: NSTextStorage) {
        writes += 1
        var attrs: [NSAttributedString.Key: Any] = [.font: run.font, .foregroundColor: run.color, .paragraphStyle: para]
        if run.underline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            attrs[.underlineColor] = colors.linkUnderline
        }
        if run.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if run.code { attrs[.noteCode] = true }
        if let link = run.link { attrs[.noteLink] = link }
        if let tag = run.tag { attrs[.noteTag] = tag }

        var effective = NSRange()
        let existing = storage.attributes(at: range.location, longestEffectiveRange: &effective, in: range)
        var same = effective.length == range.length
        if same {
            for key in managedKeys {
                if let want = attrs[key] {
                    if (existing[key] as AnyObject?)?.isEqual(want) != true { same = false; break }
                } else if existing[key] != nil { same = false; break }
            }
        }
        if same { return }
        // 这一段自己不带的键(删除线、下划线、链接、代码、标签)整段清掉。只清段首一个字上有的键不够:
        // 标记被改掉之后,合并成一段的文字中间会残留原来的样式——去掉闭合的 ~~ 之后「del」还带删除线,
        // # 和标签之间插个空格之后「工作」还能被 ⌘ 点击当成标签,连整篇重排都清不掉
        for key in managedKeys where attrs[key] == nil { storage.removeAttribute(key, range: range) }
        storage.addAttributes(attrs, range: range)
    }

    // MARK: 光标与隐藏标记

    func selectionChanged(_ sel: NSRange) {
        guard !lines.isEmpty, let storage else { return }
        let a = touchedLines(lastSelection), b = touchedLines(sel)
        let candidates = min(a.lowerBound, b.lowerBound)...max(a.upperBound, b.upperBound)
        lastSelection = sel
        guard !restyling else { return }
        restyling = true
        defer { restyling = false }
        storage.beginEditing() // 同 restyle：一次通知
        defer { storage.endEditing() }
        let s = storage.string as NSString
        for i in candidates where lines[i].hasHidden {
            let revealed = isRevealed(lines[i], sel)
            let inlineMask = inlineRevealMask(lines[i], sel)
            if revealed != lines[i].revealed || inlineMask != lines[i].revealedInlines {
                lines[i].revealed = revealed
                lines[i].revealedInlines = inlineMask
                apply(&lines[i], in: s, storage: storage)
            }
        }
    }

    /// 选区碰到的行。围栏行的显隐跟着整个代码块走,所以要把所在代码块的头尾一起带上
    private func touchedLines(_ sel: NSRange) -> ClosedRange<Int> {
        let last = lines.count - 1
        guard last >= 0 else { return 0...0 }
        let a = min(lineIndex(forCaret: min(sel.location, NSMaxRange(lines[last].range))) ?? 0, last)
        let b = min(lineIndex(forCaret: max(0, NSMaxRange(sel) - 1)) ?? last, last)
        var low = min(a, b), high = max(a, b)
        for i in low...high where lines[i].style.kind == .code || lines[i].style.kind == .codeFence {
            low = min(low, codeBlockStart(i))
            high = max(high, codeBlockEnd(i))
        }
        return low...high
    }

    private func blockHiddenRanges(_ line: Line) -> [NSRange] {
        line.style.hiddenMarks.map { NSRange(location: line.range.location + $0.location, length: $0.length) }
    }

    private func inlineRevealMask(_ line: Line, _ sel: NSRange) -> [Bool] {
        line.inlines.map { inl in
            guard !inl.hiddenMarks.isEmpty else { return false }
            let abs = NSRange(location: line.range.location + inl.range.location, length: inl.range.length)
            if sel.length > 0 {
                return NSIntersectionRange(sel, abs).length > 0
            }
            return sel.location >= abs.location && sel.location <= NSMaxRange(abs)
        }
    }

    /// 光标落在块级标记内部或紧贴左边界 → 显示;选区压到 → 显示。
    /// 围栏行跟着整个代码块走:光标在代码块里(含围栏行)就显示
    private func isRevealed(_ line: Line, _ sel: NSRange) -> Bool {
        if line.style.kind == .codeFence, let i = lines.firstIndex(where: { $0.range.location == line.range.location }) {
            let block = NSRange(location: lines[codeBlockStart(i)].range.location,
                                length: NSMaxRange(lines[codeBlockEnd(i)].range) - lines[codeBlockStart(i)].range.location)
            return NSIntersectionRange(sel, block).length > 0
                || (sel.location >= block.location && sel.location <= NSMaxRange(block))
        }
        for r in blockHiddenRanges(line) {
            if sel.length > 0 {
                if NSIntersectionRange(sel, r).length > 0 { return true }
            } else if sel.location >= r.location && sel.location < NSMaxRange(r) {
                return true
            }
        }
        return false
    }

    private func cachedImage(for path: String) -> NSImage? {
        guard let url = resolveAssetURL?(path) else { return nil }
        let key = url.path as NSString
        if let hit = imageCache.object(forKey: key) { return hit }
        guard let img = NSImage(contentsOf: url), img.size.width > 0, img.size.height > 0 else { return nil }
        imageCache.setObject(img, forKey: key)
        return img
    }

    private func imageDisplaySize(for image: NSImage, maxWidth: CGFloat = 560, maxHeight: CGFloat = 260) -> NSSize {
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return NSSize(width: 120, height: 80) }
        let scale = min(1, min(maxWidth / w, maxHeight / h))
        return NSSize(width: max(32, (w * scale).rounded()), height: max(32, (h * scale).rounded()))
    }

    /// 上下移动落进了块级前缀标记里:返回应当落到的位置(前缀之后,正文开头),渲染状态不闪。
    /// 整行都是标记的(分隔线、围栏、图片)不挪,光标进去就显示原文
    func snappedSelection(_ sel: NSRange) -> NSRange? {
        guard sel.length == 0, let i = lineIndex(forCaret: sel.location) else { return nil }
        let line = lines[i]
        switch line.style.kind {
        case .rule, .codeFence, .image: return nil
        default: break
        }
        for r in blockHiddenRanges(line) where sel.location >= r.location && sel.location < NSMaxRange(r) {
            return NSRange(location: NSMaxRange(r), length: 0)
        }
        return nil
    }

    /// ⌘ 点击的位置是不是图片行
    func imageURL(at index: Int) -> URL? {
        guard let i = lineIndex(forCaret: index),
              case .image(_, let path) = lines[i].style.kind else { return nil }
        return resolveAssetURL?(path)
    }

    /// ⌘ 点击的位置是不是链接;给出链接的原始目标。能不能打开由 openableLink 决定
    func linkTarget(at index: Int) -> String? {
        guard let storage, (storage.string as NSString).length > 0 else { return nil }
        return storage.attribute(.noteLink, at: min(index, storage.length - 1), effectiveRange: nil) as? String
    }

    /// ⌘ 点击的位置是不是链接
    func link(at index: Int) -> URL? {
        guard let storage, (storage.string as NSString).length > 0 else { return nil }
        let value = storage.attribute(.noteLink, at: min(index, storage.length - 1), effectiveRange: nil) as? String
        return value.flatMap(URL.init(string:))
    }

    /// ⌘ 点击的位置是不是标签
    func tag(at index: Int) -> String? {
        guard let storage, (storage.string as NSString).length > 0 else { return nil }
        return storage.attribute(.noteTag, at: min(index, storage.length - 1), effectiveRange: nil) as? String
    }

    /// 某行勾选框的矩形(文字容器坐标);不是未显形的清单行返回 nil
    func checkboxRect(forLine i: Int, lm: NSLayoutManager) -> NSRect? {
        guard lines.indices.contains(i), let storage else { return nil }
        let line = lines[i]
        guard case .checklist = line.style.kind, !line.revealed else { return nil }
        let used = usedRect(of: line, lm: lm, in: storage)
        let side = markerSide
        return NSRect(x: line.indent + 1, y: used.midY - side / 2, width: side, height: side)
    }

    // MARK: 画装饰(由布局管理器在画背景时调用)

    func drawBackground(lm: NSLayoutManager, container: NSTextContainer, glyphRange: NSRange, origin: NSPoint) {
        guard let storage = lm.textStorage, !lines.isEmpty else { return }
        let theme = colors
        let width = container.size.width
        var drawnBlocks = Set<Int>()
        lm.enumerateLineFragments(forGlyphRange: glyphRange) { rect, used, _, gRange, _ in
            let chars = lm.characterRange(forGlyphRange: gRange, actualGlyphRange: nil)
            guard let i = self.lineIndex(forFragment: chars.location) else { return }
            let line = self.lines[i]
            let isStart = chars.location == line.range.location
            switch line.style.kind {
            case .code, .codeFence:
                let b0 = self.codeBlockStart(i)
                if drawnBlocks.insert(b0).inserted {     // 一个代码块只画一次,免得半透明底色叠深
                    self.drawCodeBlock(b0...self.codeBlockEnd(i), lm: lm, width: width, origin: origin, color: theme.codeBackground)
                }
            case .rule:
                if !line.revealed {
                    theme.rule.setFill()
                    NSBezierPath.fill(NSRect(x: origin.x, y: origin.y + rect.midY - 0.5, width: width, height: 1))
                }
            case .quote:
                theme.quoteBar.setFill()
                NSBezierPath.fill(NSRect(x: origin.x + line.indent + 1, y: origin.y + rect.minY, width: 2.5, height: rect.height))
            case .bullet:
                if isStart && !line.revealed {
                    self.drawMarker("•", font: self.markerFont, color: theme.secondary, centerX: line.indent + 1 + self.markerSide / 2,
                               centerY: used.midY, origin: origin)
                }
            case .numbered(let number):
                if isStart && !line.revealed {
                    let delim = line.style.prefix.flatMap { $0.dropLast().last }.map(String.init) ?? "."
                    self.drawMarker("\(number)\(delim)", font: self.markerFont, color: theme.secondary,
                               rightEdge: line.indent + line.slot - 9.5, centerY: used.midY, origin: origin)
                }
            case .checklist(let checked):
                if isStart && !line.revealed {
                    self.drawCheckbox(NSRect(x: line.indent + 1, y: used.midY - self.markerSide / 2, width: self.markerSide, height: self.markerSide),
                                 checked: checked, theme: theme, origin: origin)
                }
            case .image(_, let path):
                if isStart && !line.revealed, let img = self.cachedImage(for: path) {
                    let size = self.imageDisplaySize(for: img, maxWidth: width)
                    let box = NSRect(x: origin.x, y: origin.y + rect.minY, width: size.width, height: size.height)
                    NSGraphicsContext.saveGraphicsState()
                    NSBezierPath(cgPath: roundedPath(box, radius: 8, top: true, bottom: true)).addClip()
                    img.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    NSGraphicsContext.restoreGraphicsState()
                    theme.rule.setStroke()
                    let border = NSBezierPath(cgPath: roundedPath(box.insetBy(dx: 0.5, dy: 0.5), radius: 8, top: true, bottom: true))
                    border.lineWidth = 1
                    border.stroke()
                }
            default:
                break
            }
            guard !line.inlines.isEmpty else { return }
            // 行内代码的底色:按视觉行分段,且只包住字形本体高度(不把 lineSpacing 算进去)
            let inLine = NSIntersectionRange(chars, line.range)
            guard inLine.length > 0 else { return }
            let codeColor = theme.codeBackground
            let textHeight = ceil(self.bodyFont.ascender - self.bodyFont.descender + self.bodyFont.leading)
            storage.enumerateAttribute(.noteCode, in: inLine) { value, r, _ in
                guard value != nil else { return }
                let g = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
                lm.enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: g, in: container) { box, _ in
                    let h = min(box.height, textHeight + 2)
                    let y = box.minY + max(0, (min(box.height, textHeight) - h) / 2)
                    let inflated = NSRect(x: box.minX - 3.5, y: y, width: box.width + 7, height: h)
                        .offsetBy(dx: origin.x, dy: origin.y)
                    codeColor.setFill()
                    NSBezierPath(cgPath: roundedPath(inflated, radius: 4, top: true, bottom: true)).fill()
                }
            }
        }
    }

    private func usedRect(of line: Line, lm: NSLayoutManager, in storage: NSTextStorage) -> NSRect {
        guard storage.length > 0 else { return .zero }
        let loc = min(line.range.location, storage.length - 1)
        let glyph = lm.glyphIndexForCharacter(at: loc)
        return lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
    }

    /// 一行最后一个视觉 fragment 的 usedRect:末行折行时只取行首 glyph 的 fragment,底边会算短
    private func lastUsedRect(of line: Line, lm: NSLayoutManager, in storage: NSTextStorage) -> NSRect {
        guard storage.length > 0 else { return .zero }
        let loc = min(line.range.location, storage.length - 1)
        let len = min(line.range.length, storage.length - loc)
        guard len > 0 else { return usedRect(of: line, lm: lm, in: storage) }
        let g = lm.glyphRange(forCharacterRange: NSRange(location: loc, length: len), actualCharacterRange: nil)
        var last = NSRect.zero
        lm.enumerateLineFragments(forGlyphRange: g) { _, used, _, _, _ in last = used }
        return last == .zero ? usedRect(of: line, lm: lm, in: storage) : last
    }

    private func codeBlockStart(_ i: Int) -> Int {
        var k = i
        if lines[k].style.kind == .codeFence, k > 0, lines[k - 1].style.kind == .code { k -= 1 }   // 闭合围栏:先退进代码行
        while k > 0, lines[k - 1].style.kind == .code { k -= 1 }
        if k > 0, lines[k - 1].style.kind == .codeFence { return k - 1 }
        return k
    }

    private func codeBlockEnd(_ i: Int) -> Int {
        var k = i
        if lines[k].style.kind == .codeFence, k + 1 < lines.count, lines[k + 1].style.kind == .code { k += 1 }   // 开启围栏
        while k + 1 < lines.count, lines[k + 1].style.kind == .code { k += 1 }
        if k + 1 < lines.count, lines[k + 1].style.kind == .codeFence { return k + 1 }
        return k
    }

    private func drawCodeBlock(_ block: ClosedRange<Int>, lm: NSLayoutManager, width: CGFloat, origin: NSPoint, color: NSColor) {
        guard let storage else { return }
        let first = lines[block.lowerBound], last = lines[block.upperBound]
        let topRect = usedRect(of: first, lm: lm, in: storage)
        let bottomRect = lastUsedRect(of: last, lm: lm, in: storage)
        // 翻转坐标(y 向下):minY 是顶边,maxY 是底边
        let topY: CGFloat
        if first.style.kind == .codeFence && !first.revealed, block.lowerBound < block.upperBound {
            let firstCode = usedRect(of: lines[block.lowerBound + 1], lm: lm, in: storage)
            topY = firstCode.minY - 8
        } else {
            topY = topRect.minY - 6
        }
        let trailingGap = settings.lineSpacing
        let bottomY: CGFloat
        if last.style.kind == .codeFence && !last.revealed, block.upperBound > block.lowerBound {
            let lastCodeIdx = block.upperBound - 1
            let lastCode = lastUsedRect(of: lines[lastCodeIdx], lm: lm, in: storage)
            let codeBottom = lastCode.maxY - (lastCodeIdx < lines.count - 1 ? trailingGap : 0)
            bottomY = codeBottom + 8
        } else {
            let rawBottom = bottomRect.maxY - (block.upperBound < lines.count - 1 ? trailingGap : 0)
            bottomY = rawBottom + 6
        }
        let height = bottomY - topY
        guard height > 0 else { return }
        // 画在文字容器宽度内(代码块正文左右已缩进 14pt),避免被 drawBackground 裁剪掉圆角
        let rect = NSRect(x: origin.x, y: origin.y + topY, width: width, height: height)
        color.setFill()
        let path = NSBezierPath(cgPath: roundedPath(rect, radius: 8, top: first.style.kind == .codeFence,
                                                    bottom: last.style.kind == .codeFence))
        path.fill()
    }

    private func drawMarker(_ text: String, font: NSFont, color: NSColor, centerX: CGFloat? = nil, rightEdge: CGFloat? = nil,
                            centerY: CGFloat, origin: NSPoint) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attrs)
        let x = centerX.map { $0 - size.width / 2 } ?? (rightEdge ?? 0) - size.width
        (text as NSString).draw(at: NSPoint(x: origin.x + x, y: origin.y + centerY - size.height / 2), withAttributes: attrs)
    }

    private func drawCheckbox(_ box: NSRect, checked: Bool, theme: ResolvedColors, origin: NSPoint) {
        let rect = box.offsetBy(dx: origin.x, dy: origin.y)
        let shape = NSBezierPath(cgPath: roundedPath(rect, radius: markerSide * 0.3, top: true, bottom: true))
        if checked {
            theme.accent.setFill()
            shape.fill()
            // 对勾:翻转坐标(y 向下)下的三个点
            let unit = { (ux: CGFloat, uy: CGFloat) in NSPoint(x: rect.minX + rect.width * ux, y: rect.minY + rect.height * uy) }
            let mark = NSBezierPath()
            mark.move(to: unit(0.26, 0.52))
            mark.line(to: unit(0.43, 0.69))
            mark.line(to: unit(0.75, 0.34))
            mark.lineWidth = 1.9
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            theme.background.setStroke()
            mark.stroke()
        } else {
            theme.secondary.withAlphaComponent(0.8).setStroke()
            shape.lineWidth = 1.25
            shape.stroke()
        }
    }
}

// MARK: - 布局管理器与文本视图

final class NoteLayoutManager: NSLayoutManager {
    weak var styler: NoteStyler?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        // NSLayoutManager 在 SDK 里没标主线程隔离,但绘制只可能在主线程
        MainActor.assumeIsolated {
            guard let styler, let container = textContainers.first, textStorage != nil else { return }
            styler.drawBackground(lm: self, container: container, glyphRange: glyphsToShow, origin: origin)
        }
    }
}

final class NoteTextView: NSTextView {
    weak var styler: NoteStyler?
    var placeholder = ""

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, let styler, let container = textContainer else { return }
        let para = NSMutableParagraphStyle()
        para.lineSpacing = styler.settings.lineSpacing
        let attrs: [NSAttributedString.Key: Any] = [
            .font: styler.bodyFont,
            .foregroundColor: styler.colors.dim.withAlphaComponent(0.8),
            .paragraphStyle: para,
        ]
        let origin = textContainerOrigin
        (placeholder as NSString).draw(with: NSRect(x: origin.x, y: origin.y, width: container.size.width, height: 400),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
    }

    // 勾选框可点(不动光标);⌘ 点击打开链接、图片或按标签筛选
    var onTagClick: ((String) -> Void)?
    /// 粘贴图片回调:把 PNG 数据存到 .assets/ 并返回相对路径
    var onPasteImage: ((Data) -> String?)?
    /// 输入法结束组词后回调(例如按回车直接提交英文时字符没变,不会触发 editedCharacters)
    var onFinishComposition: (() -> Void)?

    override func unmarkText() {
        super.unmarkText()
        onFinishComposition?()
    }

    override func paste(_ sender: Any?) {
        if isEditable, let onPasteImage, let pngData = Self.imageDataFromPasteboard(.general) {
            if let relPath = onPasteImage(pngData) {
                let sel = selectedRange()
                let ns = string as NSString
                let needsLeadingNewline = sel.location > 0 && ns.character(at: sel.location - 1) != 10
                let prefix = needsLeadingNewline ? "\n" : ""
                insertText("\(prefix)![](\(relPath))\n", replacementRange: sel)
                return
            }
        }
        super.paste(sender)
    }

    /// 从剪贴板提取图片 PNG 数据(仅当剪贴板不含纯文本时,避免误截富文本粘贴)
    static func imageDataFromPasteboard(_ pb: NSPasteboard) -> Data? {
        if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 若复制的是本地图片文件 URL,也允许作为图片粘贴;否则按纯文本粘贴
            let hasFileURL = pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            if !hasFileURL { return nil }
        }
        if let png = pb.data(forType: .png), !png.isEmpty { return png }
        if let image = NSImage(pasteboard: pb),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let styler, let container = textContainer, let lm = layoutManager {
            let index = characterIndex(at: event, lm: lm, container: container)
            if let target = styler.linkTarget(at: index), let url = openableLink(target, resolveRelative: { styler.resolveAssetURL?($0) }) {
                NSWorkspace.shared.open(url)
                return
            }
            if let imgURL = styler.imageURL(at: index) {
                NSWorkspace.shared.open(imgURL)
                return
            }
            if let tag = styler.tag(at: index) {
                onTagClick?(tag)
                return
            }
        }
        if isEditable, let styler, let container = textContainer, let lm = layoutManager,
           let box = checkboxHit(event, styler: styler, lm: lm, container: container) {
            let selection = selectedRange()
            let line = styler.lines[box.0]
            // 勾选状态就是「[ ]」中间那个字符;x/X ↔ 空格
            if let checkbox = line.style.checkbox {
                let mark = NSRange(location: line.range.location + checkbox.location + 1, length: 1)
                let c = (string as NSString).character(at: mark.location)
                let checked = c == 120 || c == 88
                insertText(checked ? " " : "x", replacementRange: mark)
                setSelectedRange(selection)
            }
            return
        }
        super.mouseDown(with: event)
    }

    /// 鼠标位置换算到文字容器坐标
    private func containerPoint(_ event: NSEvent) -> NSPoint {
        let p = convert(event.locationInWindow, from: nil)
        return NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
    }

    private func characterIndex(at event: NSEvent, lm: NSLayoutManager, container: NSTextContainer) -> Int {
        var fraction: CGFloat = 0
        return lm.characterIndex(for: containerPoint(event), in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
    }

    private func checkboxHit(_ event: NSEvent, styler: NoteStyler, lm: NSLayoutManager, container: NSTextContainer) -> (Int, NSRect)? {
        let p = containerPoint(event)
        let index = characterIndex(at: event, lm: lm, container: container)
        // 落在勾选框左侧时,字符索引会是正文首字,所以两种查法都试
        guard let i = styler.lineIndex(atLocation: index) ?? styler.lineIndex(forCaret: index),
              let box = styler.checkboxRect(forLine: i, lm: lm), box.insetBy(dx: -3, dy: -3).contains(p) else { return nil }
        return (i, box)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        styler?.updateAppearance(effectiveAppearance)
    }

    // 键码:36 回车,76 数字小键盘回车,125 下箭头,126 上箭头
    override func keyDown(with event: NSEvent) {
        // 输入法正在组词时,回车和方向键先交给输入法
        if !hasMarkedText(), event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            switch event.keyCode {
            case 36, 76:
                if continueList() { return }
            case 125, 126:
                super.keyDown(with: event)
                if let snapped = styler?.snappedSelection(selectedRange()) { setSelectedRange(snapped) }
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.type == .keyDown, flags == .command || flags == [.command, .shift],
           let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1 {
            switch (key, flags.contains(.shift)) {
            case ("b", false): toggleEmphasis("**"); return true
            case ("i", false): toggleEmphasis("*"); return true
            case ("e", false): toggleEmphasis("`"); return true
            case ("x", true): toggleEmphasis("~~"); return true
            case ("l", true): toggleChecklist(); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// 加粗/斜体/删除线/行内代码:有选区就包上或去掉标记;没有选区就插一对,光标留在中间
    func toggleEmphasis(_ mark: String) {
        guard isEditable else { return }
        let m = (mark as NSString).length
        let ns = string as NSString
        let sel = selectedRange()
        if sel.length == 0 {
            insertText(mark + mark, replacementRange: sel)
            setSelectedRange(NSRange(location: sel.location + m, length: 0))
            return
        }
        let selected = ns.substring(with: sel)
        if (selected as NSString).length >= 2 * m, selected.hasPrefix(mark), selected.hasSuffix(mark) {
            // 选区自带标记:去掉
            let inner = (selected as NSString).substring(with: NSRange(location: m, length: (selected as NSString).length - 2 * m))
            insertText(inner, replacementRange: sel)
            setSelectedRange(NSRange(location: sel.location, length: (inner as NSString).length))
            return
        }
        let before = ns.substring(with: NSRange(location: max(0, sel.location - m), length: min(m, sel.location)))
        let after = ns.substring(with: NSRange(location: NSMaxRange(sel), length: min(m, ns.length - NSMaxRange(sel))))
        if before == mark && after == mark {
            // 已经包着:取消
            insertText(selected, replacementRange: NSRange(location: sel.location - m, length: sel.length + 2 * m))
            setSelectedRange(NSRange(location: sel.location - m, length: sel.length))
        } else {
            insertText(mark + selected + mark, replacementRange: sel)
            setSelectedRange(NSRange(location: sel.location + m, length: sel.length))
        }
    }

    /// ⇧⌘L:一键开关当前行的待办勾选框(纯文本 → - [ ] → - [x] → 纯文本,或在列表间切换)
    func toggleChecklist() {
        guard isEditable, let styler else { return }
        let sel = selectedRange()
        guard let i = styler.lineIndex(forCaret: sel.location) else {
            insertText("- [ ] ", replacementRange: sel)
            return
        }
        let line = styler.lines[i]
        let style = line.style
        switch style.kind {
        case .checklist(checked: false):
            if let box = style.checkbox {
                let mark = NSRange(location: line.range.location + box.location + 1, length: 1)
                insertText("x", replacementRange: mark)
                setSelectedRange(sel)
            }
        case .checklist(checked: true):
            if let prefixEnd = style.hangIndentAt {
                let removeRange = NSRange(location: line.range.location + (style.leading as NSString).length,
                                          length: prefixEnd - (style.leading as NSString).length)
                insertText("", replacementRange: removeRange)
                setSelectedRange(NSRange(location: max(line.range.location, sel.location - removeRange.length), length: 0))
            }
        default:
            let leadingLen = (style.leading as NSString).length
            let insertAt = line.range.location + leadingLen
            let prefix = "- [ ] "
            if let prefixEnd = style.hangIndentAt, prefixEnd > leadingLen {
                // 已有列表/引用前缀:换成待办前缀,而不是叠成「- [ ] - 事项」
                let replaceRange = NSRange(location: insertAt, length: prefixEnd - leadingLen)
                insertText(prefix, replacementRange: replaceRange)
                let delta = (prefix as NSString).length - replaceRange.length
                setSelectedRange(NSRange(location: max(insertAt, sel.location + delta), length: sel.length))
            } else {
                insertText(prefix, replacementRange: NSRange(location: insertAt, length: 0))
                setSelectedRange(NSRange(location: sel.location + (prefix as NSString).length, length: sel.length))
            }
        }
    }

    /// 列表/引用里回车:自动续上同样的前缀;空项回车则收掉这一项
    private func continueList() -> Bool {
        guard isEditable, let styler else { return false }
        let sel = selectedRange()
        guard sel.length == 0, let i = styler.lineIndex(forCaret: sel.location) else { return false }
        let line = styler.lines[i]
        let ns = string as NSString
        guard NSMaxRange(line.range) <= ns.length else { return false }
        let caret = sel.location - line.range.location
        let style = line.style
        let body = style.hangIndentAt.map {
            ns.substring(with: NSRange(location: line.range.location + $0, length: line.range.length - $0))
        } ?? ""
        switch style.kind {
        case .bullet, .checklist, .numbered, .quote:
            guard let prefixEnd = style.hangIndentAt, caret >= prefixEnd else { return false }
            // 空项回车:只收掉这一项的标记,光标留在这一行(与 Bear / Typora 一致)
            if body.trimmingCharacters(in: .whitespaces).isEmpty && caret == line.range.length {
                insertText("", replacementRange: line.range)
                return true
            }
            insertText("\n" + style.leading + (nextPrefix(style) ?? ""), replacementRange: sel)
            return true
        default:
            return false
        }
    }

    private func nextPrefix(_ style: LineStyle) -> String? {
        switch style.kind {
        case .bullet, .quote:
            return style.prefix
        case .checklist:
            // 新的一项不勾选;沿用原来的符号
            return "\(style.prefix.map { String($0.prefix(1)) } ?? "-") [ ] "
        case .numbered(let n):
            let delim = style.prefix.flatMap { $0.dropLast().last }.map(String.init) ?? "."
            return "\(n + 1)\(delim) "
        default:
            return nil
        }
    }
}

// MARK: - 控制器 + SwiftUI 桥

@MainActor
final class NoteEditorController: NSObject, NSTextViewDelegate {
    /// 最近一个在编辑的编辑器:菜单里的加粗/斜体命令发给它
    static weak var current: NoteEditorController?

    let settings: EditorSettings
    let textView: NoteTextView
    let scrollView: NSScrollView
    let styler: NoteStyler
    private var textBinding: Binding<String> = .constant("")
    private var focusBinding: Binding<Bool> = .constant(false)
    private var replacingText = false
    private var lastSyncedText = ""
    private var pendingSelection = NSRange(location: 0, length: 0)
    /// 测试要读它:等延后的显隐更新真的做完再比对(见 test.swift 的 settle)
    var revealScheduled = false

    init(settings: EditorSettings) {
        self.settings = settings
        let storage = NSTextStorage()
        let lm = NoteLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        lm.addTextContainer(container)
        storage.addLayoutManager(lm)
        let tv = NoteTextView(frame: .zero, textContainer: container)
        tv.isRichText = false                 // 纯文本:粘贴进来的富文本格式一律丢弃
        tv.importsGraphics = false
        tv.usesFontPanel = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.drawsBackground = false            // 露出 SwiftUI 的主题底色
        tv.focusRingType = .none
        // 自动替换会把直引号变弯引号、把 -- 变破折号,毁掉 Markdown 和代码
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.textContainerInset = NSSize(width: 28, height: 18)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // 关闭自动安全区插值:避免 .hiddenTitleBar + .ignoresSafeArea(.top) 下首次聚焦把首行标题滚出视口
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 10, left: 0, bottom: 80, right: 0)
        textView = tv
        scrollView = scroll
        styler = NoteStyler(settings: settings)
        super.init()
        styler.storage = storage
        styler.currentSelection = { [weak self] in self?.textView.selectedRange() ?? NSRange(location: 0, length: 0) }
        styler.isComposing = { [weak self] in self?.textView.hasMarkedText() ?? false }
        styler.onTextChange = { [weak self] text in
            // 外部整体替换文本时也会走到这里,不回写
            guard let self, !self.replacingText else { return }
            self.lastSyncedText = text
            self.textBinding.wrappedValue = text
        }
        tv.onFinishComposition = { [weak self] in
            guard let self, !self.replacingText, !self.textView.hasMarkedText() else { return }
            let text = self.textView.string
            if text != self.lastSyncedText {
                self.lastSyncedText = text
                self.textBinding.wrappedValue = text
            }
        }
        styler.onPaletteChange = { [weak self] in
            self?.applyThemeColors()
        }
        storage.delegate = styler
        lm.styler = styler
        tv.styler = styler
        tv.delegate = self
        styler.updateAppearance(tv.effectiveAppearance)
        applyThemeColors()
    }

    func update(text: Binding<String>, isFocused: Binding<Bool>, isEnabled: Bool, placeholder: String,
                onTagClick: ((String) -> Void)? = nil,
                onPasteImage: ((Data) -> String?)? = nil,
                resolveAssetURL: ((String) -> URL?)? = nil) {
        textBinding = text
        focusBinding = isFocused
        textView.onTagClick = onTagClick
        textView.onPasteImage = onPasteImage
        styler.resolveAssetURL = resolveAssetURL
        let value = text.wrappedValue
        // 输入法组词期间草稿尚未回写,value 仍等于组词前的基线;此时界面重绘不能把未确认的拼音冲掉
        let composingSameBase = textView.hasMarkedText() && value == lastSyncedText
        if !composingSameBase && textView.string != value {
            // 外部赋值(恢复版本、吸收外部修改、切换笔记):整体替换,撤销栈清空
            let caret = min(textView.selectedRange().location, (value as NSString).length)
            replacingText = true
            textView.string = value // 整体替换本身就会触发一次全文重排（didProcessEditing），不必再排一遍
            replacingText = false
            lastSyncedText = value
            textView.setSelectedRange(NSRange(location: caret, length: 0))
            if caret == 0 {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: -scrollView.contentInsets.top))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            textView.undoManager?.removeAllActions()
        }
        textView.isEditable = isEnabled
        textView.placeholder = placeholder
        styler.updateAppearance(textView.effectiveAppearance)
        if styler.styleKey != settings.styleKey {
            styler.restyleAll()
            applyThemeColors()
        }
        let focused = textView.window?.firstResponder === textView
        if isFocused.wrappedValue != focused, let window = textView.window {
            if isFocused.wrappedValue {
                NoteEditorController.current = self
                window.makeFirstResponder(textView)
            } else {
                window.makeFirstResponder(nil)
            }
        }
    }

    private func applyThemeColors() {
        textView.insertionPointColor = styler.colors.accent
        textView.selectedTextAttributes = [.backgroundColor: styler.colors.selection]
        syncTypingAttributes(for: textView.selectedRange())
    }

    /// 组词(输入法)期间的字样跟随光标处;若落点仍在未展开的隐藏标记里,退回正文样式避免变成 0.1pt 透明字
    private func syncTypingAttributes(for sel: NSRange) {
        guard sel.length == 0, let storage = textView.textStorage, storage.length > 0 else {
            textView.typingAttributes = [.font: styler.bodyFont, .foregroundColor: styler.colors.text]
            return
        }
        let attrs = storage.attributes(at: min(sel.location, storage.length - 1), effectiveRange: nil)
        let font = (attrs[.font] as? NSFont).flatMap { $0.pointSize > 5 ? $0 : nil } ?? styler.bodyFont
        let color = (attrs[.foregroundColor] as? NSColor).flatMap { $0 == .clear ? nil : $0 } ?? styler.colors.text
        textView.typingAttributes = [.font: font, .foregroundColor: color]
    }

    /// 在当前笔记里查找并跳到匹配项(支持循环查找与系统高亮闪烁)
    @discardableResult
    func findNext(_ query: String, fromStart: Bool = false) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return false }
        let ns = textView.string as NSString
        guard ns.length > 0 else { return false }
        let start = fromStart ? 0 : min(NSMaxRange(textView.selectedRange()), ns.length)
        var hit = ns.range(of: q, options: .caseInsensitive, range: NSRange(location: start, length: ns.length - start))
        if hit.location == NSNotFound && start > 0 {
            hit = ns.range(of: q, options: .caseInsensitive, range: NSRange(location: 0, length: start))
        }
        guard hit.location != NSNotFound else { return false }
        textView.setSelectedRange(hit)
        textView.scrollRangeToVisible(hit)
        textView.showFindIndicator(for: hit)
        return true
    }

    @discardableResult
    static func findNext(_ query: String, fromStart: Bool = false) -> Bool {
        guard let current else { return false }
        return current.findNext(query, fromStart: fromStart)
    }

    static func toggleChecklist() {
        guard let current, current.textView.window?.firstResponder === current.textView else { return }
        current.textView.toggleChecklist()
    }

    /// 「加粗/斜体/删除线/行内代码」菜单命令:只在编辑器正被编辑时生效
    static func format(_ mark: String) {
        guard let current, current.textView.window?.firstResponder === current.textView else { return }
        current.textView.toggleEmphasis(mark)
    }

    func textDidBeginEditing(_ notification: Notification) {
        NoteEditorController.current = self
        if !focusBinding.wrappedValue { focusBinding.wrappedValue = true }
    }

    func textDidEndEditing(_ notification: Notification) {
        if focusBinding.wrappedValue { focusBinding.wrappedValue = false }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        let sel = textView.selectedRange()
        // 标记显隐会改变排版。不能在移动光标的命令执行途中改(光标落点会偏一位),
        // 攒到本轮事件处理完再做——仍在同一次刷新之前,看不到中间状态
        pendingSelection = sel
        if !revealScheduled {
            revealScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.revealScheduled = false
                self.styler.selectionChanged(self.pendingSelection)
                self.syncTypingAttributes(for: self.pendingSelection)
            }
        }
        syncTypingAttributes(for: sel)
    }
}

struct NoteEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let settings: EditorSettings
    var isEnabled = true
    var placeholder = ""
    var onTagClick: ((String) -> Void)? = nil
    var onPasteImage: ((Data) -> String?)? = nil
    var resolveAssetURL: ((String) -> URL?)? = nil

    func makeCoordinator() -> NoteEditorController { NoteEditorController(settings: settings) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(text: $text, isFocused: $isFocused, isEnabled: isEnabled, placeholder: placeholder,
                                   onTagClick: onTagClick, onPasteImage: onPasteImage, resolveAssetURL: resolveAssetURL)
    }
}
