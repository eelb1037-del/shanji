// EditorStyle.swift — 编辑器的纯逻辑(无视图):Markdown 行/行内解析、状态文案分类、主题与外观设置。
// test.swift 直接编译本文件做回归;NoteEditor.swift / main.swift 只负责把这里的解析结果画出来。
// 偏移约定:一行的解析结果里,所有 range 都相对行首;使用时加上行首在全文中的位置。

import Foundation
import AppKit

// MARK: - 块级:一行

struct LineStyle: Equatable {
    enum Kind: Equatable {
        case title                       // 首个非空行(不超过 titleMaxLength)
        case heading(Int)                // # ~ ######
        case bullet                      // - * +
        case numbered(Int)               // 1. 1)
        case checklist(checked: Bool)    // - [ ] / - [x]
        case quote                       // >
        case rule                        // --- *** ___
        case codeFence                   // ``` ~~~
        case code                        // 围栏之间的行
        case image(alt: String, path: String) // 独立图片行 ![alt](path)
        case plain
    }

    var range: NSRange                  // 整行(不含换行)
    var kind: Kind = .plain
    var dimMarks: [NSRange] = []        // 默认弱化显示的标记
    var hiddenMarks: [NSRange] = []     // 默认隐藏的标记;光标贴近时才显示
    var checkbox: NSRange?              // "- [ ]" 里的 "[ ]"
    var hangIndentAt: Int?              // 悬挂缩进位置(前缀结束处)
    var prefix: String?                 // 回车续行用的原始前缀(不含行首缩进)
    var leading = ""                    // 行首缩进原文(空格/制表)

    var isList: Bool {
        switch kind {
        case .bullet, .numbered, .checklist: return true
        default: return false
        }
    }
}

// MARK: - 行内

/// 系统链接识别器在一行里找到的一处裸链接(网址、邮箱);偏移相对行首
struct LinkHit: Equatable {
    var range: NSRange
    var url: String
}

/// 从 NSString 转来的字符串拷成 Swift 自己的字符串。不拷的话,每次比较都要绕回 NSString 再做一遍
/// Unicode 规范化检查;上样式时合并相邻的同样式字符,一行里要比较几千次
private func ownString(_ s: String) -> String { String(decoding: s.utf8, as: UTF8.self) }

struct InlineStyle: Equatable {
    enum Kind: Equatable {
        case code
        case bold
        case italic
        case strike
        case link(String)
        case tag(String)
    }

    var kind: Kind
    var range: NSRange                  // 整个语法范围,含标记
    var textRange: NSRange              // 去掉标记后的正文范围
    var dimMarks: [NSRange] = []        // 弱化显示的标记
    var hiddenMarks: [NSRange] = []     // 默认隐藏的标记(光标移入该行内语法时才显示)
}

// MARK: - 解析

enum MarkdownParser {
    /// 标题最长字符数(UTF-16 单位);更长的首行按正文处理,免得一整段都变成大字
    static let titleMaxLength = 60

    private static let spaces = try! NSRegularExpression(pattern: #"^[ \t]+"#)
    private static let rule = try! NSRegularExpression(pattern: #"^([-*_])[ \t]*(?:\1[ \t]*){2,}$"#)
    private static let heading = try! NSRegularExpression(pattern: #"^(#{1,6})(?:[ \t]+|$)"#)
    private static let checklist = try! NSRegularExpression(pattern: #"^[-*+][ \t]+\[([ xX])\](?:[ \t]+|$)"#)
    private static let bullet = try! NSRegularExpression(pattern: #"^[-*+][ \t]+"#)
    private static let numbered = try! NSRegularExpression(pattern: #"^(\d{1,3})([.)])[ \t]+"#)
    private static let quote = try! NSRegularExpression(pattern: #"^>[ \t]?"#)
    private static let imageLine = try! NSRegularExpression(pattern: #"^!\[([^\[\]\n]*)\]\(([^()\s]+)(?:[ \t]+"[^"\n]*")?\)[ \t]*$"#)

    private static let codeSpan = try! NSRegularExpression(pattern: #"(?<!`)`[^`\n]+`(?!`)"#)
    private static let link = try! NSRegularExpression(pattern: #"(?<!\\)\[([^\[\]\n]*)\]\(([^()\s]+)(?:[ \t]+""[^""\n]*"")?\)"#)
    // 边界只排除 ASCII 字母数字:「中文**加粗**中文」是合法写法(汉字之间没有空格),
    // 而 a*b*c、2*3*4、snake_case 这类拉丁/数字内部的星号下划线不算强调
    private static let bold = try! NSRegularExpression(pattern: #"(?<![*A-Za-z0-9_])(\*\*|__)(?=\S)[^\n]+?(?<=\S)\1(?![*A-Za-z0-9_])"#)
    private static let italic = try! NSRegularExpression(pattern: #"(?<![*A-Za-z0-9_])(\*|_)(?=[^\s*_])[^\n]+?(?<=\S)\1(?![*A-Za-z0-9_])"#)
    private static let strike = try! NSRegularExpression(pattern: #"(?<!~)(~~)(?=\S)[^\n]+?(?<=\S)\1(?!~)"#)

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let inlineTag = try! NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_#&])#([\\p{L}\\p{N}_-]{1,32})")

    private static func looksLikeHexColor(_ tag: String) -> Bool {
        tag.range(of: "^[0-9a-fA-F]{3}([0-9a-fA-F]{3})?$", options: .regularExpression) != nil
    }

    static func isFence(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
    }

    /// 全文的行范围(不含换行符);空文本返回空数组
    static func lineRanges(in s: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var start = 0
        while start < s.length {
            let full = s.lineRange(for: NSRange(location: start, length: 0))
            ranges.append(contentRange(s, full))
            start = NSMaxRange(full)
        }
        return ranges
    }

    /// 行范围去掉结尾的换行符
    static func contentRange(_ s: NSString, _ line: NSRange) -> NSRange {
        var start = line.location, end = NSMaxRange(line)
        while end > start, s.character(at: end - 1) == 10 || s.character(at: end - 1) == 13 { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    /// 标题行:首个非空行,且不超过 titleMaxLength、不是围栏。找不到返回 nil
    static func titleRange(in s: NSString) -> NSRange? {
        for r in lineRanges(in: s) {
            let t = s.substring(with: r).trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if r.length > titleMaxLength || isFence(t) { return nil }
            return r
        }
        return nil
    }

    /// 围栏代码块内部的行(不含围栏行本身),连续的行合并成一个范围
    static func codeBlocks(in s: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var open: Int?
        var start = 0
        while start < s.length {
            let full = s.lineRange(for: NSRange(location: start, length: 0))
            start = NSMaxRange(full)
            let r = contentRange(s, full)
            let t = s.substring(with: r).trimmingCharacters(in: .whitespaces)
            guard isFence(t) else { continue }
            if let o = open {
                var end = r.location
                while end > o, s.character(at: end - 1) == 10 || s.character(at: end - 1) == 13 { end -= 1 }
                if end > o { result.append(NSRange(location: o, length: end - o)) }
                open = nil
            } else {
                open = start
            }
        }
        if let o = open {
            var end = s.length
            while end > o, s.character(at: end - 1) == 10 || s.character(at: end - 1) == 13 { end -= 1 }
            if end > o { result.append(NSRange(location: o, length: end - o)) }
        }
        return result
    }

    /// 解析一行;返回值里的偏移都相对行首
    static func line(_ text: String, isTitle: Bool) -> LineStyle {
        let s = text as NSString
        var style = LineStyle(range: NSRange(location: 0, length: s.length))
        let indent = spaces.firstMatch(in: text, range: style.range)?.range.length ?? 0
        let body = s.substring(from: indent)
        if isFence(body.trimmingCharacters(in: .whitespaces)) {
            // 整行是可隐藏的标记:光标不在这个代码块里就收起,进入代码块才显示
            style.kind = .codeFence
            style.hiddenMarks = [style.range]
            return style
        }

        let b = body as NSString
        let full = NSRange(location: 0, length: b.length)
        func abs(_ r: NSRange) -> NSRange { NSRange(location: r.location + indent, length: r.length) }
        func prefix(of m: NSTextCheckingResult) -> String { b.substring(with: m.range) }

        style.leading = s.substring(to: indent)
        // 从行首到前缀结束(含缩进)整体隐藏,由布局管理器在原位画圆点/勾选框/序号/引用竖线
        func wholePrefix(_ m: NSTextCheckingResult) -> NSRange { NSRange(location: 0, length: indent + m.range.length) }
        if rule.firstMatch(in: body, range: full) != nil {
            style.kind = .rule
            style.hiddenMarks = [style.range]
        } else if let m = heading.firstMatch(in: body, range: full) {
            style.kind = isTitle ? .title : .heading(m.range(at: 1).length)
            style.dimMarks = [abs(m.range(at: 1))]
        } else if let m = checklist.firstMatch(in: body, range: full) {
            let c = b.character(at: m.range(at: 1).location)
            style.kind = .checklist(checked: c == 120 || c == 88)   // x / X
            style.hiddenMarks = [wholePrefix(m)]
            style.checkbox = abs(NSRange(location: m.range(at: 1).location - 1, length: 3))
            style.hangIndentAt = NSMaxRange(wholePrefix(m))
            style.prefix = prefix(of: m)
        } else if let m = bullet.firstMatch(in: body, range: full) {
            style.kind = .bullet
            style.hiddenMarks = [wholePrefix(m)]
            style.hangIndentAt = NSMaxRange(wholePrefix(m))
            style.prefix = prefix(of: m)
        } else if let m = numbered.firstMatch(in: body, range: full) {
            style.kind = .numbered(Int(b.substring(with: m.range(at: 1))) ?? 0)
            style.hiddenMarks = [wholePrefix(m)]
            style.hangIndentAt = NSMaxRange(wholePrefix(m))
            style.prefix = prefix(of: m)
        } else if let m = quote.firstMatch(in: body, range: full) {
            // 引用不升格成标题:和列表一样保留自己的结构
            style.kind = .quote
            style.hiddenMarks = [wholePrefix(m)]
            style.hangIndentAt = NSMaxRange(wholePrefix(m))
            style.prefix = prefix(of: m)
        } else if let m = imageLine.firstMatch(in: body, range: full) {
            let alt = b.substring(with: m.range(at: 1))
            let path = b.substring(with: m.range(at: 2))
            style.kind = .image(alt: alt, path: path)
            style.hiddenMarks = [style.range]
        } else {
            style.kind = isTitle ? .title : .plain
        }
        return style
    }

    /// 系统链接识别器(网址、邮箱)在一行里找到的裸链接,偏移相对行首。
    /// 识别器要先把整行做一遍分词,一行里链接一多就很慢(6000 字、125 个链接的一行要 30 毫秒)
    static func detectLinks(in text: String) -> [LinkHit] {
        guard text.contains(".") || text.contains("://"), let detector = linkDetector else { return [] }
        let full = NSRange(location: 0, length: (text as NSString).length)
        return detector.matches(in: text, options: [], range: full).compactMap { m in
            m.url.map { LinkHit(range: m.range, url: ownString($0.absoluteString)) }
        }
    }

    /// 解析一行里的行内样式;偏移相对行首。优先级:代码 > 链接 > 标签 > 加粗/斜体/删除线,
    /// 与已有范围重叠的丢弃(不处理嵌套)。
    /// detected 是 detectLinks(in:) 的结果;调用方手里已有(或暂时沿用的是旧的)就不必再识别一遍
    static func inline(_ text: String, detected: [LinkHit]? = nil) -> [InlineStyle] {
        let needsEmphasis = text.contains { "*_`[~#".contains($0) }
        let needsLink = text.contains(".") || text.contains("://")
        guard needsEmphasis || needsLink else { return [] }

        let s = text as NSString
        let full = NSRange(location: 0, length: s.length)
        var result: [InlineStyle] = []
        var taken: [NSRange] = []
        func free(_ r: NSRange) -> Bool { !taken.contains { NSIntersectionRange($0, r).length > 0 } }

        for m in codeSpan.matches(in: text, range: full) where free(m.range) {
            let inner = NSRange(location: m.range.location + 1, length: max(0, m.range.length - 2))
            result.append(InlineStyle(kind: .code, range: m.range, textRange: inner,
                                      hiddenMarks: [NSRange(location: m.range.location, length: 1),
                                                    NSRange(location: NSMaxRange(m.range) - 1, length: 1)]))
            taken.append(m.range)
        }
        for m in link.matches(in: text, range: full) where free(m.range) {
            let textRange = m.range(at: 1)
            let textEnd = NSMaxRange(textRange)
            result.append(InlineStyle(kind: .link(ownString(s.substring(with: m.range(at: 2)))), range: m.range, textRange: textRange,
                                      hiddenMarks: [NSRange(location: m.range.location, length: 1),
                                                    NSRange(location: textEnd, length: NSMaxRange(m.range) - textEnd)]))
            taken.append(m.range)
        }
        for hit in detected ?? detectLinks(in: text) where free(hit.range) {
            result.append(InlineStyle(kind: .link(hit.url), range: hit.range, textRange: hit.range))
            taken.append(hit.range)
        }
        if text.contains("#") {
            for m in inlineTag.matches(in: text, range: full) where free(m.range) {
                let tag = ownString(s.substring(with: m.range(at: 1)))
                if looksLikeHexColor(tag) { continue }
                result.append(InlineStyle(kind: .tag(tag), range: m.range, textRange: m.range))
                taken.append(m.range)
            }
        }
        for (regex, kind) in [(bold, InlineStyle.Kind.bold), (italic, .italic), (strike, .strike)] {
            for m in regex.matches(in: text, range: full) where free(m.range) {
                let n = m.range(at: 1).length
                let inner = NSRange(location: m.range.location + n, length: max(0, m.range.length - 2 * n))
                result.append(InlineStyle(kind: kind, range: m.range, textRange: inner,
                                          hiddenMarks: [NSRange(location: m.range.location, length: n),
                                                        NSRange(location: NSMaxRange(m.range) - n, length: n)]))
                taken.append(m.range)
            }
        }
        return result
    }
}

// MARK: - 状态文案分类(底栏改造用)

/// 数据层的状态是一段自由文本。界面据此决定:不显示 / 短暂显示后淡出 / 常驻提醒。
/// 规则保守:认不出来的只在「不显示」和「短暂显示」之间二选一时选后者——不会把提示藏起来。
enum StatusTone { case silent, brief, alert }

func statusTone(_ status: String) -> StatusTone {
    let s = status.trimmingCharacters(in: .whitespaces)
    if s.isEmpty { return .silent }
    if ["失败", "未能", "无法", "仍保留"].contains(where: { s.contains($0) }) { return .alert }
    if s.hasPrefix("已打开") { return .silent }
    return .brief
}

// MARK: - 主题

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}

struct Palette {
    var background: NSColor     // 纸面(编辑区)
    var sidebar: NSColor        // 侧栏整列的底色
    var surface: NSColor        // 侧栏里的输入框、标签胶囊
    var text: NSColor           // 正文
    var secondary: NSColor      // 次要信息、标记
    var accent: NSColor         // 强调色(光标、圆点、勾选、链接按钮)
    var link: NSColor
    var codeBackground: NSColor
    var rule: NSColor
    var warning: NSColor
}

/// 一套主题 = 亮色 + 深色两套色板,跟随系统外观切换。
/// 四套主题的纸面、墨色、强调色整套一起变,换主题时整个窗口的气质都不同。
struct EditorTheme: Identifiable {
    let id: String
    let name: String
    let light: Palette
    let dark: Palette

    private func pick(_ kp: KeyPath<Palette, NSColor>, _ appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return (dark ? self.dark : self.light)[keyPath: kp]
    }

    private func named(_ name: String, _ kp: KeyPath<Palette, NSColor>, alpha: CGFloat? = nil) -> NSColor {
        NSColor(name: "shanji.theme.\(id).\(name)") { appearance in
            let c = self.pick(kp, appearance)
            return alpha.map { c.withAlphaComponent($0) } ?? c
        }
    }

    // 以下都是随系统外观自动解析的颜色
    var background: NSColor { named("background", \.background) }
    var sidebar: NSColor { named("sidebar", \.sidebar) }
    var surface: NSColor { named("surface", \.surface) }
    var text: NSColor { named("text", \.text) }
    var secondary: NSColor { named("secondary", \.secondary) }
    var accent: NSColor { named("accent", \.accent) }
    var link: NSColor { named("link", \.link) }
    var codeBackground: NSColor { named("codeBackground", \.codeBackground) }
    var rule: NSColor { named("rule", \.rule) }
    var warning: NSColor { named("warning", \.warning) }
    /// 弱化的标记(井号、星号)
    var dim: NSColor { named("dim", \.secondary, alpha: 0.55) }
    var selection: NSColor { named("selection", \.accent, alpha: 0.28) }
    var selectionInactive: NSColor { named("selectionInactive", \.accent, alpha: 0.14) }
    var linkUnderline: NSColor { named("linkUnderline", \.link, alpha: 0.35) }
    var quoteBar: NSColor { named("quoteBar", \.accent, alpha: 0.5) }
}

extension EditorTheme {
    /// 约束(有测试守着):正文与纸面对比度 ≥ 7,次要文字和强调色 ≥ 4.5(它们会用在 10~12pt 的小字上)
    static let all: [EditorTheme] = [
        // 暖纸:米色纸面 + 沙色侧栏 + 褐墨 + 琥珀强调,像牛皮纸文具
        EditorTheme(id: "paper", name: "暖纸",
                    light: Palette(background: NSColor(hex: 0xFBF2E0), sidebar: NSColor(hex: 0xF0E2C8),
                                   surface: NSColor(hex: 0xFFFDF7), text: NSColor(hex: 0x2F2318),
                                   secondary: NSColor(hex: 0x77654F), accent: NSColor(hex: 0x9A5B0C),
                                   link: NSColor(hex: 0x2F6E9E), codeBackground: NSColor(hex: 0x9A5B0C, alpha: 0.12),
                                   rule: NSColor(hex: 0x2F2318, alpha: 0.14), warning: NSColor(hex: 0xB3402E)),
                    dark: Palette(background: NSColor(hex: 0x211C16), sidebar: NSColor(hex: 0x17130E),
                                  surface: NSColor(hex: 0x2B251E), text: NSColor(hex: 0xF0E6D6),
                                  secondary: NSColor(hex: 0xA89984), accent: NSColor(hex: 0xE8B04B),
                                  link: NSColor(hex: 0x8FC1E3), codeBackground: NSColor(hex: 0xE8B04B, alpha: 0.13),
                                  rule: NSColor(hex: 0xF0E6D6, alpha: 0.16), warning: NSColor(hex: 0xF0907E))),
        // 纯净:纯白纸面 + 冷灰侧栏 + 黑墨 + 宝蓝强调,最接近系统原生
        EditorTheme(id: "clean", name: "纯净",
                    light: Palette(background: NSColor(hex: 0xFFFFFF), sidebar: NSColor(hex: 0xF1F2F4),
                                   surface: NSColor(hex: 0xFFFFFF), text: NSColor(hex: 0x1D1D1F),
                                   secondary: NSColor(hex: 0x6E6E73), accent: NSColor(hex: 0x0071E3),
                                   link: NSColor(hex: 0x0071E3), codeBackground: NSColor(hex: 0x000000, alpha: 0.055),
                                   rule: NSColor(hex: 0x000000, alpha: 0.12), warning: NSColor(hex: 0xD70015)),
                    dark: Palette(background: NSColor(hex: 0x1C1C1E), sidebar: NSColor(hex: 0x131315),
                                  surface: NSColor(hex: 0x242426), text: NSColor(hex: 0xF5F5F7),
                                  secondary: NSColor(hex: 0xA1A1A6), accent: NSColor(hex: 0x409CFF),
                                  link: NSColor(hex: 0x6FB8FF), codeBackground: NSColor(hex: 0xFFFFFF, alpha: 0.08),
                                  rule: NSColor(hex: 0xFFFFFF, alpha: 0.14), warning: NSColor(hex: 0xFF6961))),
        // 青竹:青瓷色纸面 + 深艾灰侧栏 + 墨绿正文 + 翡翠强调
        EditorTheme(id: "sage", name: "青竹",
                    light: Palette(background: NSColor(hex: 0xEAF2E9), sidebar: NSColor(hex: 0xD9E7D8),
                                   surface: NSColor(hex: 0xF6FAF5), text: NSColor(hex: 0x1F2E24),
                                   secondary: NSColor(hex: 0x58695E), accent: NSColor(hex: 0x17754C),
                                   link: NSColor(hex: 0x2D6F9E), codeBackground: NSColor(hex: 0x17754C, alpha: 0.12),
                                   rule: NSColor(hex: 0x1F2E24, alpha: 0.13), warning: NSColor(hex: 0xB5472F)),
                    dark: Palette(background: NSColor(hex: 0x141F18), sidebar: NSColor(hex: 0x0E1611),
                                  surface: NSColor(hex: 0x1C2921), text: NSColor(hex: 0xE4EFE6),
                                  secondary: NSColor(hex: 0x93A79A), accent: NSColor(hex: 0x6FD0A0),
                                  link: NSColor(hex: 0x8CC9E8), codeBackground: NSColor(hex: 0x6FD0A0, alpha: 0.13),
                                  rule: NSColor(hex: 0xE4EFE6, alpha: 0.14), warning: NSColor(hex: 0xF39C84))),
        // 黑白:纯黑纯白 + 一点朱砂红,链接也不上色
        EditorTheme(id: "mono", name: "黑白",
                    light: Palette(background: NSColor(hex: 0xFFFFFF), sidebar: NSColor(hex: 0xE9E9E9),
                                   surface: NSColor(hex: 0xFFFFFF), text: NSColor(hex: 0x111111),
                                   secondary: NSColor(hex: 0x6B6B6B), accent: NSColor(hex: 0xD93A2B),
                                   link: NSColor(hex: 0x111111), codeBackground: NSColor(hex: 0x000000, alpha: 0.06),
                                   rule: NSColor(hex: 0x000000, alpha: 0.14), warning: NSColor(hex: 0xC23B2E)),
                    dark: Palette(background: NSColor(hex: 0x000000), sidebar: NSColor(hex: 0x0C0C0C),
                                  surface: NSColor(hex: 0x161616), text: NSColor(hex: 0xEDEDED),
                                  secondary: NSColor(hex: 0x9A9A9A), accent: NSColor(hex: 0xFF6A57),
                                  link: NSColor(hex: 0xEDEDED), codeBackground: NSColor(hex: 0xFFFFFF, alpha: 0.09),
                                  rule: NSColor(hex: 0xFFFFFF, alpha: 0.18), warning: NSColor(hex: 0xFF6A57))),
    ]
}

// MARK: - 字体与外观设置

enum NoteFont: String, CaseIterable, Identifiable {
    case system, rounded, serif, mono

    var id: String { rawValue }
    var name: String {
        switch self {
        case .system: return "系统"
        case .rounded: return "圆润"
        case .serif: return "衬线"
        case .mono: return "等宽"
        }
    }
}

/// 外观设置:主题、字体、字号、行距。改动即存 UserDefaults,不依赖数据层。
final class EditorSettings: ObservableObject {
    static let themeKey = "shanji.appearance.theme"
    static let fontKey = "shanji.appearance.font"
    static let sizeKey = "shanji.appearance.fontSize"
    static let spacingKey = "shanji.appearance.lineSpacing"

    static let sizeRange: ClosedRange<Double> = 13...22
    static let spacingRange: ClosedRange<Double> = 0...14

    @Published var themeID: String { didSet { defaults.set(themeID, forKey: Self.themeKey) } }
    @Published var fontID: String { didSet { defaults.set(fontID, forKey: Self.fontKey) } }
    @Published var fontSize: Double { didSet { defaults.set(fontSize, forKey: Self.sizeKey) } }
    @Published var lineSpacing: Double { didSet { defaults.set(lineSpacing, forKey: Self.spacingKey) } }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let theme = defaults.string(forKey: Self.themeKey) ?? ""
        themeID = EditorTheme.all.contains { $0.id == theme } ? theme : EditorTheme.all[0].id
        let font = defaults.string(forKey: Self.fontKey) ?? ""
        fontID = NoteFont.allCases.contains { $0.rawValue == font } ? font : NoteFont.rounded.rawValue
        let size = defaults.object(forKey: Self.sizeKey) as? Double ?? 16
        fontSize = Self.sizeRange.contains(size) ? size : 16
        let spacing = defaults.object(forKey: Self.spacingKey) as? Double ?? 7
        lineSpacing = Self.spacingRange.contains(spacing) ? spacing : 7
    }

    var theme: EditorTheme { EditorTheme.all.first { $0.id == themeID } ?? EditorTheme.all[0] }
    var family: NoteFont { NoteFont(rawValue: fontID) ?? .rounded }

    /// 编辑器只要换了主题/字体/字号/行距,这个值就变;用来判断要不要整体重排
    var styleKey: String { "\(themeID)|\(fontID)|\(fontSize)|\(lineSpacing)" }

    func font(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        switch family {
        case .system:
            return base
        case .rounded:
            return base.fontDescriptor.withDesign(.rounded).map { NSFont(descriptor: $0, size: size) ?? base } ?? base
        case .serif:
            // 中文衬线用宋体(有独立粗体);系统没有时退回系统的衬线设计体
            let heavy = weight.rawValue >= NSFont.Weight.medium.rawValue
            if let songti = NSFontManager.shared.font(withFamily: "Songti SC", traits: heavy ? [.boldFontMask] : [],
                                                      weight: 5, size: size) { return songti }
            return base.fontDescriptor.withDesign(.serif).map { NSFont(descriptor: $0, size: size) ?? base } ?? base
        case .mono:
            return NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight)
        }
    }
}
