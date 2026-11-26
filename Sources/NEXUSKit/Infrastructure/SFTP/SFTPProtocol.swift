import Foundation

// SFTP версии 3 (draft-ietf-secsh-filexfer-02) — тот же протокол, что у OpenSSH sftp-server.

public enum SFTPType: UInt8 {
    case initialize = 1, version = 2
    case open = 3, close = 4, read = 5, write = 6, lstat = 7, fstat = 8, setstat = 9, fsetstat = 10
    case opendir = 11, readdir = 12, remove = 13, mkdir = 14, rmdir = 15, realpath = 16, stat = 17
    case rename = 18, readlink = 19, symlink = 20
    case status = 101, handle = 102, data = 103, name = 104, attrs = 105
    case extended = 200, extendedReply = 201
}

public enum SFTPStatusCode: UInt32 {
    case ok = 0, eof, noSuchFile, permissionDenied, failure, badMessage, noConnection, connectionLost, opUnsupported
}

public struct SFTPOpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let read = SFTPOpenFlags(rawValue: 1)
    public static let write = SFTPOpenFlags(rawValue: 2)
    public static let append = SFTPOpenFlags(rawValue: 4)
    public static let create = SFTPOpenFlags(rawValue: 8)
    public static let truncate = SFTPOpenFlags(rawValue: 16)
    public static let exclusive = SFTPOpenFlags(rawValue: 32)
}

public enum SFTPError: LocalizedError, Equatable {
    case status(code: UInt32, message: String, path: String?)
    case protocolViolation(String)
    case connectionLost
    case unsupported(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .status(let code, let message, let path):
            let p = path.map { " (\($0))" } ?? ""
            switch SFTPStatusCode(rawValue: code) {
            case .noSuchFile: return L10n.t("sftp.error.noSuchFile") + p
            case .permissionDenied: return L10n.t("sftp.error.permissionDenied") + p
            case .eof: return L10n.t("sftp.error.eof") + p
            case .opUnsupported: return L10n.t("sftp.error.unsupported") + p
            case .noConnection, .connectionLost: return L10n.t("sftp.error.connectionLost")
            default:
                let m = Sanitize.text(message, maxLength: 160)
                return L10n.t("sftp.error.failure", m.isEmpty ? "код \(code)" : m) + p
            }
        case .protocolViolation(let d): return L10n.t("sftp.error.protocol", d)
        case .connectionLost: return L10n.t("sftp.error.connectionLost")
        case .unsupported(let d): return L10n.t("sftp.error.unsupportedOp", d)
        case .cancelled: return L10n.t("sftp.error.cancelled")
        }
    }

    public var isNotFound: Bool {
        if case .status(let c, _, _) = self { return c == SFTPStatusCode.noSuchFile.rawValue }
        return false
    }

    public var isPermissionDenied: Bool {
        if case .status(let c, _, _) = self { return c == SFTPStatusCode.permissionDenied.rawValue }
        return false
    }
}

/// Тип записи по битам режима (S_IFMT).
public enum SFTPFileKind: String, Sendable, Codable {
    case file, directory, symlink, other
}

public struct SFTPAttributes: Equatable, Sendable {
    public var size: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?
    public var permissions: UInt32?
    public var accessTime: Date?
    public var modifyTime: Date?

    public init(size: UInt64? = nil, uid: UInt32? = nil, gid: UInt32? = nil, permissions: UInt32? = nil,
                accessTime: Date? = nil, modifyTime: Date? = nil) {
        self.size = size; self.uid = uid; self.gid = gid; self.permissions = permissions
        self.accessTime = accessTime; self.modifyTime = modifyTime
    }

    public var kind: SFTPFileKind {
        guard let p = permissions else { return .other }
        switch p & 0o170000 {
        case 0o040000: return .directory
        case 0o120000: return .symlink
        case 0o100000: return .file
        default: return .other
        }
    }

    /// Права доступа (без битов типа).
    public var mode: UInt32 { (permissions ?? 0) & 0o7777 }
}

public struct SFTPEntry: Identifiable, Equatable, Sendable {
    public var name: String
    public var path: String
    public var attributes: SFTPAttributes
    /// Для символических ссылок: куда указывает и что там (если удалось узнать).
    public var linkTarget: String?
    public var targetKind: SFTPFileKind?
    public var id: String { path }

    public init(name: String, path: String, attributes: SFTPAttributes, linkTarget: String? = nil, targetKind: SFTPFileKind? = nil) {
        self.name = name; self.path = path; self.attributes = attributes; self.linkTarget = linkTarget; self.targetKind = targetKind
    }

    /// Для интерфейса: ссылка на каталог ведёт себя как каталог.
    public var isDirectory: Bool { attributes.kind == .directory || (attributes.kind == .symlink && targetKind == .directory) }
    public var isHidden: Bool { name.hasPrefix(".") }
}

// MARK: - Кодирование и разбор пакетов

struct SFTPWriter {
    private(set) var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func bytes(_ d: Data) { u32(UInt32(d.count)); data.append(d) }
    mutating func string(_ s: String) { bytes(Data(s.utf8)) }
    mutating func raw(_ d: Data) { data.append(d) }

    mutating func attrs(_ a: SFTPAttributes) {
        var flags: UInt32 = 0
        if a.size != nil { flags |= 0x1 }
        if a.uid != nil && a.gid != nil { flags |= 0x2 }
        if a.permissions != nil { flags |= 0x4 }
        if a.accessTime != nil && a.modifyTime != nil { flags |= 0x8 }
        u32(flags)
        if let s = a.size { u64(s) }
        if let u = a.uid, let g = a.gid { u32(u); u32(g) }
        if let p = a.permissions { u32(p) }
        if let at = a.accessTime, let mt = a.modifyTime { u32(UInt32(clamping: Int(at.timeIntervalSince1970))); u32(UInt32(clamping: Int(mt.timeIntervalSince1970))) }
    }

    /// Готовый пакет: длина + тип + тело.
    static func packet(_ type: SFTPType, _ body: Data) -> Data {
        var w = SFTPWriter()
        w.u32(UInt32(body.count + 1))
        w.u8(type.rawValue)
        w.raw(body)
        return w.data
    }
}

struct SFTPReader {
    let data: Data
    private(set) var offset = 0

    init(_ data: Data) { self.data = data }

    var remaining: Int { data.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw SFTPError.protocolViolation("обрыв пакета") }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw SFTPError.protocolViolation("обрыв пакета") }
        let s = data.startIndex + offset
        offset += 4
        return data[s..<s + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw SFTPError.protocolViolation("обрыв пакета") }
        let s = data.startIndex + offset
        offset += 8
        return data[s..<s + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func bytes() throws -> Data {
        let n = Int(try u32())
        guard n >= 0, remaining >= n else { throw SFTPError.protocolViolation("неверная длина строки") }
        let s = data.startIndex + offset
        offset += n
        return data.subdata(in: s..<s + n)
    }

    mutating func string() throws -> String { String(decoding: try bytes(), as: UTF8.self) }

    mutating func attrs() throws -> SFTPAttributes {
        let flags = try u32()
        var a = SFTPAttributes()
        if flags & 0x1 != 0 { a.size = try u64() }
        if flags & 0x2 != 0 { a.uid = try u32(); a.gid = try u32() }
        if flags & 0x4 != 0 { a.permissions = try u32() }
        if flags & 0x8 != 0 {
            a.accessTime = Date(timeIntervalSince1970: Double(try u32()))
            a.modifyTime = Date(timeIntervalSince1970: Double(try u32()))
        }
        if flags & 0x8000_0000 != 0 {
            let count = try u32()
            guard count < 1000 else { throw SFTPError.protocolViolation("слишком много расширенных атрибутов") }
            for _ in 0..<count { _ = try bytes(); _ = try bytes() }
        }
        return a
    }
}

/// Ответ сервера.
enum SFTPResponse {
    case status(code: UInt32, message: String)
    case handle(Data)
    case data(Data)
    case names([(name: String, longName: String, attrs: SFTPAttributes)])
    case attrs(SFTPAttributes)
    case extended(Data)

    static func parse(type: UInt8, body: Data) throws -> (id: UInt32, response: SFTPResponse) {
        var r = SFTPReader(body)
        let id = try r.u32()
        switch SFTPType(rawValue: type) {
        case .status:
            let code = try r.u32()
            let msg = r.remaining >= 4 ? (try r.string()) : ""
            return (id, .status(code: code, message: msg))
        case .handle:
            return (id, .handle(try r.bytes()))
        case .data:
            return (id, .data(try r.bytes()))
        case .name:
            let count = try r.u32()
            guard count < 100_000 else { throw SFTPError.protocolViolation("слишком много записей") }
            var list: [(String, String, SFTPAttributes)] = []
            list.reserveCapacity(Int(count))
            for _ in 0..<count {
                let n = try r.string(), l = try r.string(), a = try r.attrs()
                list.append((n, l, a))
            }
            return (id, .names(list))
        case .attrs:
            return (id, .attrs(try r.attrs()))
        case .extendedReply:
            return (id, .extended(body.dropFirst(4)))
        default:
            throw SFTPError.protocolViolation("неожиданный тип ответа \(type)")
        }
    }
}
