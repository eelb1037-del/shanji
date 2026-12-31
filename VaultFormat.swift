// Shanji Vault v0/v1 的最小清单模型。只处理元数据，不写正文、不批量迁移文件。
import Foundation

enum VaultFormatError: LocalizedError {
    case invalid(String)
    case unsupportedVersion(Int)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .unsupportedVersion(let version): return "清单版本 v\(version) 较新，请升级闪记；未按 v0 覆盖"
        }
    }
}

struct VaultManifest {
    private(set) var formatVersion: Int
    private(set) var needsWrite: Bool
    private var root: [String: Any]
    private(set) var records: [String: [String: Any]] = [:]

    init(data: Data?) throws {
        guard let data else {
            formatVersion = 0
            needsWrite = true
            root = ["schemaVersion": 1, "notes": [:] as [String: Any]]
            return
        }
        let object = try JSONSerialization.jsonObject(with: data)
        guard let dictionary = object as? [String: Any],
              let rawVersion = Self.strictInteger(dictionary["schemaVersion"]), rawVersion <= Int64(Int.max) else {
            throw VaultFormatError.invalid("清单根节点或 schemaVersion 无效，未按 v0 覆盖")
        }
        let version = Int(rawVersion)
        guard version == 1 else {
            if version > 1 { throw VaultFormatError.unsupportedVersion(version) }
            throw VaultFormatError.invalid("不支持的清单版本，未按 v0 覆盖")
        }
        guard dictionary["notes"] is [String: Any] else {
            throw VaultFormatError.invalid("清单 notes 无效，未按 v0 覆盖")
        }
        formatVersion = 1
        needsWrite = false
        root = dictionary
    }

    static func validId(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.count <= 128 && id != "." && id != ".."
            && id.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\\0")) == nil
    }

    static func validFile(_ file: String) -> Bool {
        file.unicodeScalars.count >= 4 && file.unicodeScalars.count <= 255 && file != "." && file != ".."
            && file.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\\0")) == nil
            && (file.hasSuffix(".md") || file.hasSuffix(".txt"))
    }

    private static func stem(of file: String) -> String {
        URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
    }

    /// JSONSerialization 的 NSNumber 可按 Swift 桥接同时转成 Int/Bool，不能只用 is Bool 排除布尔值。
    /// JSON 布尔值的 objCType 为 c/B；JSON 整数在 supported SDK 上为其他数值类型。
    private static func strictInteger(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber else { return nil }
        let objcType = String(cString: number.objCType)
        guard objcType != "c" && objcType != "B" else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double, double >= -9_007_199_254_740_991,
              double <= 9_007_199_254_740_991 else { return nil }
        return number.int64Value
    }

    private static func normalizedCreatedAt(_ value: Any?) -> Any {
        guard let integer = strictInteger(value), integer >= 0 else { return NSNull() }
        return NSNumber(value: integer)
    }

    static func allocateId(used: Set<String>, generator: () -> String = { makeNoteId() }) throws -> String {
        for _ in 0..<128 {
            let id = generator()
            if validId(id), !used.contains(id) { return id }
        }
        throw VaultFormatError.invalid("无法分配不冲突的 noteId")
    }

    /// 建立当前目录视图。已经登记的 .txt 即使在 macOS 不加载也会在写回时保留。
    mutating func locate(files: [URL], generator: () -> String = { makeNoteId() }) throws -> [String: URL] {
        records = [:]
        var result: [String: URL] = [:]
        var byFile: [String: URL] = [:]
        for url in files { byFile[url.lastPathComponent] = url }
        var claimed: Set<String> = []

        if formatVersion == 1, let rawNotes = root["notes"] as? [String: Any] {
            for id in rawNotes.keys.sorted() {
                guard Self.validId(id), let candidate = rawNotes[id] as? [String: Any],
                      let file = candidate["file"] as? String, Self.validFile(file), !claimed.contains(file) else { continue }
                var record = candidate
                record["file"] = file
                record["createdAt"] = Self.normalizedCreatedAt(candidate["createdAt"])
                records[id] = record
                claimed.insert(file)
                if let url = byFile[file], url.pathExtension == "md" { result[id] = url }
            }
        }

        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let file = url.lastPathComponent
            guard !claimed.contains(file) else { continue }
            let legacy = Self.stem(of: file)
            let id: String
            if Self.validId(legacy), records[legacy] == nil {
                id = legacy
            } else {
                id = try Self.allocateId(used: Set(records.keys), generator: generator)
            }
            records[id] = ["file": file, "createdAt": NSNull()]
            claimed.insert(file)
            result[id] = url
            needsWrite = true
        }
        return result
    }

    mutating func register(id: String, file: String, createdAt: Int64?) throws {
        guard Self.validId(id) else { throw VaultFormatError.invalid("noteId 无效") }
        guard Self.validFile(file) else { throw VaultFormatError.invalid("笔记文件名无效") }
        if let old = records[id], old["file"] as? String != file {
            throw VaultFormatError.invalid("noteId 已用于另一篇笔记")
        }
        if records.contains(where: { $0.key != id && $0.value["file"] as? String == file }) {
            throw VaultFormatError.invalid("文件名已用于另一篇笔记")
        }
        let created: Any
        if let createdAt { created = NSNumber(value: createdAt) } else { created = NSNull() }
        records[id] = ["file": file, "createdAt": created]
        needsWrite = true
    }

    mutating func setFile(id: String, file: String) throws {
        guard var record = records[id], Self.validFile(file) else { throw VaultFormatError.invalid("笔记或目标文件名无效") }
        if records.contains(where: { $0.key != id && $0.value["file"] as? String == file }) {
            throw VaultFormatError.invalid("目标文件已属于另一篇笔记")
        }
        record["file"] = file
        records[id] = record
        needsWrite = true
    }

    mutating func remove(id: String) {
        if records.removeValue(forKey: id) != nil { needsWrite = true }
    }

    func serialized() throws -> Data {
        var notes: [String: Any] = [:]
        for id in records.keys.sorted() {
            guard Self.validId(id), var record = records[id], let file = record["file"] as? String, Self.validFile(file) else {
                throw VaultFormatError.invalid("内存中的清单记录无效，拒绝写盘")
            }
            record["createdAt"] = Self.normalizedCreatedAt(record["createdAt"])
            notes[id] = record
        }
        var output = root
        output["schemaVersion"] = 1
        output["notes"] = notes
        var data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        return data
    }

    mutating func markSaved() {
        formatVersion = 1
        needsWrite = false
        root["schemaVersion"] = 1
        root["notes"] = records
    }

    static func makeNoteId(now: Date = Date(), random: () -> UInt32 = { UInt32.random(in: 0...UInt32.max) }) -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var time = UInt64(max(0, min(281_474_976_710_655, floor(now.timeIntervalSince1970 * 1000))))
        var stamp = [Character](repeating: "0", count: 10)
        for index in stride(from: 9, through: 0, by: -1) {
            stamp[index] = alphabet[Int(time % 32)]
            time /= 32
        }
        return String(stamp) + String((0..<16).map { _ in alphabet[Int(random() % 32)] })
    }
}
