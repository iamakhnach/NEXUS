import Foundation

/// Разбор заголовка GGUF (метаданные модели). Читает только то, что реально записано в файле;
/// ничего не угадывает по имени файла.
public enum GGUFParser {
    public enum ParseError: Error, Equatable, LocalizedError {
        case notGGUF, unsupportedVersion(UInt32), truncated, corrupt

        public var errorDescription: String? {
            switch self {
            case .notGGUF: return L10n.t("ai.studio.gguf.notGGUF")
            case .unsupportedVersion(let v): return L10n.t("ai.studio.gguf.version", Int(v))
            case .truncated: return L10n.t("ai.studio.gguf.truncated")
            case .corrupt: return L10n.t("ai.studio.gguf.corrupt")
            }
        }
    }

    /// Названия типов квантования llama.cpp (`general.file_type`).
    static let fileTypes: [Int: String] = [
        0: "F32", 1: "F16", 2: "Q4_0", 3: "Q4_1", 7: "Q8_0", 8: "Q5_0", 9: "Q5_1", 10: "Q2_K", 11: "Q3_K_S", 12: "Q3_K_M", 13: "Q3_K_L",
        14: "Q4_K_S", 15: "Q4_K_M", 16: "Q5_K_S", 17: "Q5_K_M", 18: "Q6_K", 19: "IQ2_XXS", 20: "IQ2_XS", 21: "Q2_K_S", 22: "IQ3_XS",
        23: "IQ3_XXS", 24: "IQ1_S", 25: "IQ4_NL", 26: "IQ3_S", 27: "IQ3_M", 28: "IQ2_S", 29: "IQ2_M", 30: "IQ4_XS", 31: "IQ1_M",
        32: "BF16", 36: "TQ1_0", 37: "TQ2_0", 38: "MXFP4",
    ]

    private struct Reader {
        let d: Data
        var o = 0
        init(_ d: Data) { self.d = d }
        mutating func take(_ n: Int) throws -> Data {
            guard n >= 0, o + n <= d.count else { throw ParseError.truncated }
            defer { o += n }
            return d.subdata(in: (d.startIndex + o)..<(d.startIndex + o + n))
        }
        mutating func u32() throws -> UInt32 { try take(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian }
        mutating func u64() throws -> UInt64 { try take(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian }
        mutating func string(limit: Int = 1 << 20) throws -> String {
            let n = try u64()
            guard n <= UInt64(limit) else { throw ParseError.corrupt }
            return String(decoding: try take(Int(n)), as: UTF8.self)
        }
    }

    private enum Value { case int(Int64), uint(UInt64), string(String), other }

    private static func scalarSize(_ t: UInt32) -> Int? {
        switch t { case 0, 1, 7: return 1; case 2, 3: return 2; case 4, 5, 6: return 4; case 10, 11, 12: return 8; default: return nil }
    }

    private static func readValue(_ r: inout Reader, type t: UInt32, depth: Int = 0) throws -> Value {
        switch t {
        case 8: return .string(try r.string())
        case 4: return .uint(UInt64(try r.u32()))
        case 5: return .int(Int64(Int32(bitPattern: try r.u32())))
        case 10: return .uint(try r.u64())
        case 11: return .int(Int64(bitPattern: try r.u64()))
        case 9:
            guard depth < 2 else { throw ParseError.corrupt }
            let et = try r.u32(), count = try r.u64()
            if let sz = scalarSize(et) {
                guard count <= UInt64(Int.max / 16) else { throw ParseError.corrupt }
                _ = try r.take(Int(count) * sz)
            } else {
                guard count <= 50_000_000 else { throw ParseError.corrupt }
                for _ in 0..<count { _ = try readValue(&r, type: et, depth: depth + 1) }
            }
            return .other
        default:
            guard let sz = scalarSize(t) else { throw ParseError.corrupt }
            _ = try r.take(sz)
            return .other
        }
    }

    /// Разбирает начало файла. Ключи `general.*` и параметры архитектуры идут до токенизатора, поэтому достаточно
    /// первых сотен килобайт; чтение останавливается на первом ключе токенизатора.
    public static func parse(_ data: Data) throws -> AIModelMetadata {
        var r = Reader(data)
        guard data.count >= 4, try r.take(4) == Data("GGUF".utf8) else { throw ParseError.notGGUF }
        let version = try r.u32()
        guard version == 2 || version == 3 else { throw ParseError.unsupportedVersion(version) }
        _ = try r.u64()                       // число тензоров
        let kvCount = try r.u64()
        guard kvCount < 1_000_000 else { throw ParseError.corrupt }
        var meta = AIModelMetadata()
        var arch: String?
        var ints: [String: Int] = [:]
        do {
            for _ in 0..<kvCount {
                let key = try r.string(limit: 4096)
                let type = try r.u32()
                if key.hasPrefix("tokenizer.") { break }
                let v = try readValue(&r, type: type)
                switch (key, v) {
                case ("general.architecture", .string(let s)): arch = Sanitize.text(s, maxLength: 64)
                case ("general.name", .string(let s)): meta.displayName = Sanitize.text(s, maxLength: 120)
                case ("general.size_label", .string(let s)): meta.sizeLabel = Sanitize.text(s, maxLength: 32)
                case ("general.file_type", .uint(let n)): meta.fileTypeCode = Int(clamping: n)
                case ("general.file_type", .int(let n)): meta.fileTypeCode = Int(clamping: n)
                case (_, .uint(let n)) where key.hasSuffix(".context_length") || key.hasSuffix(".block_count"): ints[key] = Int(clamping: n)
                case (_, .int(let n)) where key.hasSuffix(".context_length") || key.hasSuffix(".block_count"): ints[key] = Int(clamping: n)
                default: break
                }
            }
        } catch ParseError.truncated {
            // Заголовок длиннее прочитанного: если главное уже есть — результат годится.
            if arch == nil { throw ParseError.truncated }
        }
        guard let a = arch else { throw ParseError.corrupt }
        meta.architecture = a
        meta.contextLength = ints["\(a).context_length"]
        meta.blockCount = ints["\(a).block_count"]
        if let c = meta.fileTypeCode { meta.quantization = fileTypes[c] }
        return meta
    }
}
