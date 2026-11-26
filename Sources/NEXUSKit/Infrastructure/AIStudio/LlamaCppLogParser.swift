import Foundation

/// Буфер памяти, о котором сообщил runtime при загрузке модели.
public struct AIBufferInfo: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case model, kv, compute, output, other }
    public var device: String
    public var kind: Kind
    public var mib: Double
    public var id: String { "\(device)/\(kind.rawValue)" }
}

/// Фактическое распределение, подтверждённое журналом запуска runtime. Поле nil — в журнале этой информации не нашлось.
public struct AILaunchLayout: Codable, Equatable, Sendable {
    public var totalLayers: Int?
    public var gpuLayers: Int?
    public var devices: [String] = []
    public var buffers: [AIBufferInfo] = []
    public var kvTotalMiB: Double?
    public var kvTypeK: String?
    public var kvTypeV: String?
    public var kvCells: Int?
    public var kvLayers: Int?
    public var contextSize: Int?
    public var batchSize: Int?
    public var ubatchSize: Int?
    public var threads: Int?
    public var threadsBatch: Int?
    public var flashAttention: String?
    /// Строки журнала, на которых основан разбор (для проверки пользователем).
    public var sourceLines: [String] = []
    /// Предупреждения и ошибки из стартовых строк.
    public var problems: [String] = []

    public init() {}

    public var cpuLayers: Int? {
        guard let t = totalLayers, let g = gpuLayers, t >= g else { return nil }
        return t - g
    }

    /// Суммарный размер буферов указанного вида по устройству.
    public func bufferMiB(device: String, kind: AIBufferInfo.Kind) -> Double? {
        let v = buffers.filter { $0.device == device && $0.kind == kind }
        return v.isEmpty ? nil : v.map(\.mib).reduce(0, +)
    }

    public var deviceNames: [String] {
        var seen = Set<String>(), out: [String] = []
        for b in buffers where seen.insert(b.device).inserted { out.append(b.device) }
        return out
    }

    /// Есть ли в разборе хоть что-то подтверждённое.
    public var hasData: Bool { totalLayers != nil || !buffers.isEmpty || contextSize != nil || kvTotalMiB != nil }

    public func modelMiB(onGPU: Bool) -> Double? {
        let v = buffers.filter { $0.kind == .model && (Self.isGPUDevice($0.device) == onGPU) }
        return v.isEmpty ? nil : v.map(\.mib).reduce(0, +)
    }

    /// Устройство буфера — не процессор (CPU, CPU_Mapped, CUDA_Host и т. п. относятся к оперативной памяти).
    public static func isGPUDevice(_ name: String) -> Bool {
        let n = name.lowercased()
        if n.hasPrefix("cpu") || n.contains("host") || n.contains("mapped") { return false }
        return true
    }
}

/// Разбор стартовых строк llama.cpp. Формат строк зависит от версии: поддержаны старые (`llm_load_tensors`, `llama_new_context_with_model`)
/// и новые (`load_tensors`, `llama_context`, `llama_kv_cache`) варианты. Что не распознано — остаётся пустым («Недоступно»), значения не выдумываются.
public enum LlamaCppLogParser {
    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let offloaded = re(#"offloaded\s+(\d+)\s*/\s*(\d+)\s+layers\s+to\s+GPU"#)
    private static let nLayer = re(#"n_layer\s*=\s*(\d+)"#)
    private static let buffer = re(#":\s+(\S+)\s+(model\s+|KV\s+|compute\s+|output\s+|RS\s+)?buffer size\s*=\s*([\d.]+)\s*(KiB|MiB|GiB)"#)
    private static let kvNew = re(#"size\s*=\s*([\d.]+)\s*MiB\s*\(\s*(\d+)\s+cells,\s*(\d+)\s+layers.*?K\s*\((\w+)\):\s*([\d.]+)\s*MiB,\s*V\s*\((\w+)\):\s*([\d.]+)\s*MiB"#)
    private static let kvOld = re(#"KV self size\s*=\s*([\d.]+)\s*MiB,\s*K\s*\((\w+)\):\s*([\d.]+)\s*MiB,\s*V\s*\((\w+)\):\s*([\d.]+)\s*MiB"#)
    private static let nCtx = re(#"\bn_ctx\s*=\s*(\d+)"#)
    private static let nBatch = re(#"\bn_batch\s*=\s*(\d+)"#)
    private static let nUbatch = re(#"\bn_ubatch\s*=\s*(\d+)"#)
    private static let threads = re(#"n_threads\s*=\s*(\d+)(?:\s*\(n_threads_batch\s*=\s*(\d+)\))?"#)
    private static let flash = re(#"flash_attn\s*=\s*(\S+)"#)
    private static let cudaDevice = re(#"Device\s+(\d+):\s*(.+?),\s*compute capability"#)
    private static let vulkanDevice = re(#"ggml_vulkan:\s*(\d+)\s*=\s*(.+?)(?:\s*\(|\s*\|\s*|$)"#)
    private static let rocmDevice = re(#"Device\s+(\d+):\s*(.+?),\s*gfx\w+"#)

    private static func groups(_ r: NSRegularExpression, in s: String) -> [String?]? {
        let ns = s as NSString
        guard let m = r.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let g = m.range(at: i)
            return g.location == NSNotFound ? nil : ns.substring(with: g)
        }
    }

    private static func mib(_ v: String, _ unit: String) -> Double? {
        guard let d = Double(v) else { return nil }
        switch unit { case "KiB": return d / 1024; case "GiB": return d * 1024; default: return d }
    }

    public static func parse(_ lines: [String]) -> AILaunchLayout {
        var l = AILaunchLayout()
        func keep(_ s: String) { if l.sourceLines.count < 80 { l.sourceLines.append(s) } }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if let g = groups(offloaded, in: line), let a = g[1].flatMap({ Int($0) }), let b = g[2].flatMap({ Int($0) }) {
                l.gpuLayers = a; l.totalLayers = b; keep(line); continue
            }
            if let g = groups(kvNew, in: line), let t = g[1].flatMap({ Double($0) }) {
                l.kvTotalMiB = t; l.kvCells = g[2].flatMap { Int($0) }; l.kvLayers = g[3].flatMap { Int($0) }; l.kvTypeK = g[4]; l.kvTypeV = g[6]; keep(line); continue
            }
            if let g = groups(kvOld, in: line), let t = g[1].flatMap({ Double($0) }) {
                l.kvTotalMiB = t; l.kvTypeK = g[2]; l.kvTypeV = g[4]; keep(line); continue
            }
            if let g = groups(buffer, in: line), let dev = g[1], let v = g[3], let unit = g[4], let size = mib(v, unit) {
                let kindText = (g[2] ?? "").trimmingCharacters(in: .whitespaces)
                let kind: AIBufferInfo.Kind
                switch kindText { case "model", "": kind = .model; case "KV": kind = .kv; case "compute": kind = .compute; case "output": kind = .output; default: kind = .other }
                // «llm_load_tensors: CUDA0 buffer size» (старый формат без слова model) — веса; «output buffer size» — буфер вывода.
                if !l.buffers.contains(where: { $0.device == dev && $0.kind == kind && $0.mib == size }) { l.buffers.append(AIBufferInfo(device: dev, kind: kind, mib: size)) }
                keep(line); continue
            }
            if let g = groups(cudaDevice, in: line), let name = g[2] { appendDevice(&l, "CUDA\(g[1] ?? "0"): \(name)"); keep(line); continue }
            if let g = groups(rocmDevice, in: line), let name = g[2] { appendDevice(&l, "ROCm\(g[1] ?? "0"): \(name)"); keep(line); continue }
            if line.contains("ggml_vulkan"), let g = groups(vulkanDevice, in: line), let name = g[2], !line.lowercased().contains("found") { appendDevice(&l, "Vulkan\(g[1] ?? "0"): \(name.trimmingCharacters(in: .whitespaces))"); keep(line); continue }
            if line.contains("n_ctx"), l.contextSize == nil, let g = groups(nCtx, in: line), let n = g[1].flatMap({ Int($0) }) { l.contextSize = n; keep(line) }
            if line.contains("n_batch"), let g = groups(nBatch, in: line), let n = g[1].flatMap({ Int($0) }) { l.batchSize = l.batchSize ?? n; keep(line) }
            if line.contains("n_ubatch"), let g = groups(nUbatch, in: line), let n = g[1].flatMap({ Int($0) }) { l.ubatchSize = l.ubatchSize ?? n; keep(line) }
            if line.contains("n_threads"), let g = groups(threads, in: line), let n = g[1].flatMap({ Int($0) }) { l.threads = l.threads ?? n; l.threadsBatch = l.threadsBatch ?? g[2].flatMap { Int($0) }; keep(line) }
            if line.contains("flash_attn"), let g = groups(flash, in: line) { l.flashAttention = l.flashAttention ?? g[1]; keep(line) }
            let low = line.lowercased()
            if (low.contains("error") || low.contains("failed") || low.contains("out of memory") || low.contains("warn")) && !low.contains("no error") && l.problems.count < 12 { l.problems.append(AIRedactor.clean(line, maxLength: 240)) }
        }
        return l
    }

    private static func appendDevice(_ l: inout AILaunchLayout, _ d: String) { if !l.devices.contains(d) { l.devices.append(d) } }

    /// `n_layer` из журнала (число повторяющихся слоёв), если он есть.
    public static func repeatingLayers(_ lines: [String]) -> Int? {
        for line in lines { if let g = groups(nLayer, in: line), let n = g[1].flatMap({ Int($0) }) { return n } }
        return nil
    }
}
