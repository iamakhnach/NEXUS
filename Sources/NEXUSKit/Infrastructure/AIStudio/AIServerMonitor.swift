import Foundation

// Мониторинг ресурсов сервера для AI: один пакетный запрос на замер. Данные показываются только если они реально доступны;
// память разных видеокарт (например, встроенной AMD и дискретной NVIDIA) никогда не суммируется в общий пул.

/// Видеоустройство, найденное через sysfs (`/sys/class/drm`): AMD, Intel и NVIDIA без nvidia-smi.
public struct AIOtherGPU: Identifiable, Equatable, Sendable {
    public var card: String
    public var pciAddress: String
    public var vendorID: String
    public var deviceID: String
    public var vendor: String
    /// Название из lspci (если известно).
    public var name: String?
    public var vramUsedBytes: UInt64?
    public var vramTotalBytes: UInt64?
    public var busyPercent: Double?
    public var temperature: Double?
    public var powerWatts: Double?
    /// Частоты (МГц): hwmon `freq1_input`/`freq2_input` или текущая строка `pp_dpm_sclk`/`pp_dpm_mclk` драйвера amdgpu.
    public var coreClockMHz: Double?
    public var memoryClockMHz: Double?
    /// GTT — системная память, доступная видеоустройству (у встроенных AMD — основной пул).
    public var gttUsedBytes: UInt64?
    public var gttTotalBytes: UInt64?
    public var id: String { "drm:" + card }

    public init(card: String, pciAddress: String, vendorID: String, deviceID: String, vendor: String, name: String?, vramUsedBytes: UInt64?, vramTotalBytes: UInt64?,
                busyPercent: Double?, temperature: Double?, powerWatts: Double?, coreClockMHz: Double? = nil, memoryClockMHz: Double? = nil, gttUsedBytes: UInt64? = nil, gttTotalBytes: UInt64? = nil) {
        self.card = card; self.pciAddress = pciAddress; self.vendorID = vendorID; self.deviceID = deviceID; self.vendor = vendor; self.name = name
        self.vramUsedBytes = vramUsedBytes; self.vramTotalBytes = vramTotalBytes; self.busyPercent = busyPercent; self.temperature = temperature; self.powerWatts = powerWatts
        self.coreClockMHz = coreClockMHz; self.memoryClockMHz = memoryClockMHz; self.gttUsedBytes = gttUsedBytes; self.gttTotalBytes = gttTotalBytes
    }

    public var vramPercent: Double? {
        guard let u = vramUsedBytes, let t = vramTotalBytes, t > 0 else { return nil }
        return Double(u) / Double(t) * 100
    }
    public var title: String { name ?? "\(vendor) [\(vendorID):\(deviceID)]" }

    /// Загрузка для показа: значение драйвера, а при 0 или отсутствии — процент занятой видеопамяти (расчёт приложения).
    public var loadPercent: Double? {
        if let b = busyPercent, b > 0 { return b }
        if let u = vramUsedBytes, u > 0, let p = vramPercent { return p }
        return busyPercent
    }
    public var loadFromVRAM: Bool { !((busyPercent ?? 0) > 0) && loadPercent != busyPercent }
}

public struct AINetSample: Identifiable, Equatable, Sendable {
    public var interface: String
    public var rxBytesPerSecond: Double
    public var txBytesPerSecond: Double
    public var id: String { interface }
}

/// Процесс AI-нагрузки (llama.cpp, Ollama, vLLM, MLX) на сервере.
public struct AIServerProcess: Identifiable, Equatable, Sendable {
    public var pid: Int
    public var cpuPercent: Double?
    public var rssBytes: UInt64
    public var uptimeSeconds: Int?
    public var command: String
    public var id: Int { pid }
    public var name: String { (command.split(separator: " ").first.map(String.init) ?? command).split(separator: "/").last.map(String.init) ?? command }
}

public struct AIServerSnapshot: Equatable, Sendable {
    public var base: AISnapshot
    public var otherGPUs: [AIOtherGPU]
    public var network: [AINetSample]
    public var processes: [AIServerProcess]
    /// Температура процессора (hwmon: coretemp/k10temp, запасной вариант — thermal_zone) и датчик, давший значение. nil — датчика нет.
    public var cpuTemperature: Double?
    public var cpuTemperatureSensor: String?
    public var date: Date { base.date }

    public init(base: AISnapshot, otherGPUs: [AIOtherGPU], network: [AINetSample], processes: [AIServerProcess], cpuTemperature: Double? = nil, cpuTemperatureSensor: String? = nil) {
        self.base = base; self.otherGPUs = otherGPUs; self.network = network; self.processes = processes; self.cpuTemperature = cpuTemperature; self.cpuTemperatureSensor = cpuTemperatureSensor
    }
}

public struct AIServerStatic: Equatable, Sendable {
    public var cpu: AIParser.CPUInfo?
    /// Видеоустройства по данным lspci (адрес → описание).
    public var pci: [String: String]
    public var pciLines: [String]
}

public enum AIServerParser {
    static func vendorName(_ id: String) -> String {
        switch id.lowercased().replacingOccurrences(of: "0x", with: "") {
        case "1002": return "AMD"
        case "10de": return "NVIDIA"
        case "8086": return "Intel"
        default: return L10n.t("ai.studio.diag.unknownVendor")
        }
    }

    /// Разбор снимка. `gap` — интервал между замерами CPU и сети.
    public static func parse(_ output: String, gap: Double, staticInfo: AIServerStatic? = nil) -> AIServerSnapshot? {
        guard let base = AIParser.parseSnapshot(output) else { return nil }
        let s = Sections.parse(output)

        // Видеоустройства sysfs. NVIDIA с работающим nvidia-smi уже есть в `base.gpus` и не дублируется.
        var others: [AIOtherGPU] = []
        for l in (s["drm"] ?? "").split(separator: "\n") where l.hasPrefix("CARD|") {
            let f = l.split(separator: "|", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard f.count >= 11 else { continue }
            let vendor = vendorName(f[2])
            if vendor == "NVIDIA", !base.gpus.isEmpty { continue }
            func u64(_ x: String) -> UInt64? { UInt64(x) }
            func d(_ x: String) -> Double? { Double(x) }
            others.append(AIOtherGPU(card: f[1], pciAddress: f[10], vendorID: f[2].replacingOccurrences(of: "0x", with: ""), deviceID: f[3].replacingOccurrences(of: "0x", with: ""),
                                     vendor: vendor, name: staticInfo?.pci[f[10]],
                                     vramUsedBytes: u64(f[4]), vramTotalBytes: u64(f[5]), busyPercent: d(f[6]),
                                     temperature: d(f[7]).map { $0 / 1000 }, powerWatts: d(f[8]).map { $0 / 1_000_000 },
                                     coreClockMHz: f.count > 11 ? d(f[11]) : nil, memoryClockMHz: f.count > 12 ? d(f[12]) : nil,
                                     gttUsedBytes: f.count > 13 ? u64(f[13]) : nil, gttTotalBytes: f.count > 14 ? u64(f[14]) : nil))
        }

        // Сеть: скорость по двум замерам /proc/net/dev (без lo).
        func netBytes(_ t: String?) -> [String: (UInt64, UInt64)] {
            var m: [String: (UInt64, UInt64)] = [:]
            for l in (t ?? "").split(separator: "\n") {
                guard let c = l.firstIndex(of: ":") else { continue }
                let name = l[..<c].trimmingCharacters(in: .whitespaces)
                let v = l[l.index(after: c)...].split(separator: " ", omittingEmptySubsequences: true).compactMap { UInt64($0) }
                if name != "lo", v.count >= 9 { m[name] = (v[0], v[8]) }
            }
            return m
        }
        let n1 = netBytes(s["net1"]), n2 = netBytes(s["net2"])
        var net: [AINetSample] = []
        if gap > 0 {
            for (name, b) in n2 {
                guard let a = n1[name], b.0 >= a.0, b.1 >= a.1 else { continue }
                net.append(AINetSample(interface: name, rxBytesPerSecond: Double(b.0 - a.0) / gap, txBytesPerSecond: Double(b.1 - a.1) / gap))
            }
        }
        net.sort { ($0.rxBytesPerSecond + $0.txBytesPerSecond) > ($1.rxBytesPerSecond + $1.txBytesPerSecond) }

        // Процессы ИИ: «pid pcpu rss etime команда».
        var procs: [AIServerProcess] = []
        for l in (s["aiprocs"] ?? "").split(separator: "\n") {
            let f = l.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true).map(String.init)
            guard f.count >= 5, let pid = Int(f[0]), let rss = UInt64(f[2]) else { continue }
            procs.append(AIServerProcess(pid: pid, cpuPercent: Double(f[1]), rssBytes: rss &* 1024, uptimeSeconds: AIParser.etimeSeconds(f[3]),
                                         command: AIRedactor.clean(f[4], maxLength: 400)))
        }
        // Температура CPU: строки «датчик|метка|милли°C». Предпочитается пакет/кристалл (Package id, Tctl, Tdie), иначе максимум по ядрам.
        var temps: [(sensor: String, label: String, value: Double)] = []
        for l in (s["cputemp"] ?? "").split(separator: "\n") {
            let f = l.split(separator: "|", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard f.count >= 3, let v = Double(f[2]), v > 0, v < 150_000 else { continue }
            temps.append((f[0], f[1], v / 1000))
        }
        var cpuT: Double?, sensor: String?
        if let pkg = temps.first(where: { ["package", "tctl", "tdie", "cpu"].contains(where: $0.label.lowercased().hasPrefix) }) { cpuT = pkg.value; sensor = pkg.sensor + (pkg.label.isEmpty ? "" : " / " + pkg.label) }
        else if let m = temps.max(by: { $0.value < $1.value }) { cpuT = m.value; sensor = m.sensor + (m.label.isEmpty ? "" : " / " + m.label) }
        return AIServerSnapshot(base: base, otherGPUs: others, network: Array(net.prefix(6)), processes: procs, cpuTemperature: cpuT, cpuTemperatureSensor: sensor)
    }

    public static func parseStatic(_ output: String) -> AIServerStatic {
        let s = Sections.parse(output)
        var pci: [String: String] = [:], lines: [String] = []
        for l in (s["lspci"] ?? "").split(separator: "\n") {
            let t = String(l)
            guard let sp = t.firstIndex(of: " ") else { continue }
            let addr = String(t[..<sp])
            var desc = String(t[t.index(after: sp)...])
            if let c = desc.range(of: ": ") { desc = String(desc[c.upperBound...]) }   // без «VGA compatible controller:»
            pci[addr] = Sanitize.text(desc, maxLength: 160)
            lines.append(Sanitize.text(t, maxLength: 200))
        }
        return AIServerStatic(cpu: AIParser.parseLscpu(s["lscpu"]), pci: pci, pciLines: lines)
    }
}

extension AIScripts {
    /// Пакетный замер ресурсов сервера без привязки к профилю: CPU по ядрам и сеть (два замера), память, нагрузка, частоты,
    /// NVIDIA (nvidia-smi), прочие видеоустройства (sysfs), процессы ИИ. Пути /proc и /sys переопределяются для фикстур.
    public static func serverMonitor(gapSeconds: Double = 1, includeStatic: Bool = false) -> String {
        let gap = String(format: "%.1f", max(0.2, gapSeconds))
        return """
        LC_ALL=C; export LC_ALL
        P="${NEXUS_PROC:-/proc}"; SY="${NEXUS_SYS:-/sys}"
        echo "@@begin"
        echo "@@cpu1"; grep '^cpu' "$P/stat" 2>/dev/null
        echo "@@net1"; cat "$P/net/dev" 2>/dev/null
        sleep \(gap)
        echo "@@cpu2"; grep '^cpu' "$P/stat" 2>/dev/null
        echo "@@net2"; cat "$P/net/dev" 2>/dev/null
        echo "@@hz"; getconf CLK_TCK 2>/dev/null
        echo "@@mem"; grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SReclaimable|Shmem|SwapTotal|SwapFree):' "$P/meminfo" 2>/dev/null
        echo "@@load"; cat "$P/loadavg" 2>/dev/null
        echo "@@uptime"; cat "$P/uptime" 2>/dev/null
        echo "@@freq"; cat "$SY"/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq 2>/dev/null
        echo "@@gpu"
        if command -v nvidia-smi >/dev/null 2>&1; then
          _o=$(nvidia-smi --query-gpu=index,name,utilization.gpu,utilization.memory,memory.used,memory.total,temperature.gpu,power.draw,power.limit,clocks.gr,clocks.mem,pstate --format=csv,noheader,nounits 2>&1 </dev/null); _rc=$?
          if [ $_rc -eq 0 ]; then printf '%s\\n' "$_o"; else echo "ERR|$_rc|$(printf '%s' "$_o" | head -n 1 | cut -c1-160)"; fi
          echo "@@gpuapps"; nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null </dev/null
        else echo "ERR|nocmd|"; fi
        echo "@@drm"
        for _d in "$SY"/class/drm/card[0-9]*/device; do
          [ -r "$_d/vendor" ] || continue
          _c=$(basename "$(dirname "$_d")")
          case "$_c" in *-*) continue;; esac
          _rd() { [ -r "$_d/$1" ] && head -n 1 "$_d/$1" 2>/dev/null; }
          _t=""; for _f in "$_d"/hwmon/hwmon*/temp1_input; do [ -r "$_f" ] && { _t=$(head -n 1 "$_f"); break; }; done
          _w=""; for _f in "$_d"/hwmon/hwmon*/power1_average "$_d"/hwmon/hwmon*/power1_input; do [ -r "$_f" ] && { _w=$(head -n 1 "$_f"); break; }; done
          _a=$(basename "$(readlink -f "$_d" 2>/dev/null)")
          _sc=""; for _f in "$_d"/hwmon/hwmon*/freq1_input; do [ -r "$_f" ] && { _sc=$(( $(head -n 1 "$_f") / 1000000 )); break; }; done
          [ -z "$_sc" ] && [ -r "$_d/pp_dpm_sclk" ] && _sc=$(sed -n 's/^[0-9]*: *\\([0-9]*\\)[Mm][Hh][Zz].*\\*.*/\\1/p' "$_d/pp_dpm_sclk" | head -n 1)
          _mc=""; for _f in "$_d"/hwmon/hwmon*/freq2_input; do [ -r "$_f" ] && { _mc=$(( $(head -n 1 "$_f") / 1000000 )); break; }; done
          [ -z "$_mc" ] && [ -r "$_d/pp_dpm_mclk" ] && _mc=$(sed -n 's/^[0-9]*: *\\([0-9]*\\)[Mm][Hh][Zz].*\\*.*/\\1/p' "$_d/pp_dpm_mclk" | head -n 1)
          echo "CARD|$_c|$(_rd vendor)|$(_rd device)|$(_rd mem_info_vram_used)|$(_rd mem_info_vram_total)|$(_rd gpu_busy_percent)|$_t|$_w|x|$_a|$_sc|$_mc|$(_rd mem_info_gtt_used)|$(_rd mem_info_gtt_total)"
        done
        echo "@@cputemp"
        for _h in "$SY"/class/hwmon/hwmon*; do
          [ -r "$_h/name" ] || continue
          _n=$(head -n 1 "$_h/name")
          case "$_n" in coretemp|k10temp|zenpower|cpu_thermal|cpu-thermal) ;; *) continue;; esac
          for _t in "$_h"/temp*_input; do
            [ -r "$_t" ] || continue
            _l=""; [ -r "${_t%_input}_label" ] && _l=$(head -n 1 "${_t%_input}_label")
            echo "$_n|$_l|$(head -n 1 "$_t")"
          done
        done
        for _z in "$SY"/class/thermal/thermal_zone*; do
          [ -r "$_z/type" ] || continue
          case "$(head -n 1 "$_z/type")" in x86_pkg_temp|cpu-thermal|cpu_thermal) echo "thermal|cpu|$(head -n 1 "$_z/temp" 2>/dev/null)";; esac
        done
        echo "@@aiprocs"
        ps -eo pid=,pcpu=,rss=,etime=,args= 2>/dev/null | grep -E 'llama-(server|cli|bench)|ollama|vllm|mlx_lm' | grep -v grep | head -n 12
        \(includeStatic ? "echo \"@@lscpu\"; lscpu 2>/dev/null\n        echo \"@@lspci\"; if command -v lspci >/dev/null 2>&1; then lspci -D 2>/dev/null | grep -Ei 'VGA|3D|Display'; fi" : "")
        echo "@@end"

        """
    }
}
