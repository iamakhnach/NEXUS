import Foundation

/// Превращает два последовательных замера в готовые к показу значения.
public enum MetricsComputer {
    /// Фильтр «физических» интерфейсов для суммарного трафика: без петли и виртуальных
    /// мостов/контейнеров, чтобы один и тот же трафик не считался дважды.
    static func isVirtualInterface(_ name: String) -> Bool {
        let prefixes = ["lo", "veth", "docker", "br-", "virbr", "cni", "flannel", "cali", "lxc", "tap", "vnet"]
        return prefixes.contains { name == $0 || name.hasPrefix($0) && $0 != "lo" }
    }

    /// Интервал между замерами в секундах (по часам сервера, иначе по часам клиента).
    static func interval(_ prev: RawSample, _ cur: RawSample) -> Double? {
        if let a = prev.uptime, let b = cur.uptime, b > a { return b - a }
        let dt = cur.receivedAt.timeIntervalSince(prev.receivedAt)
        return dt > 0 ? dt : nil
    }

    static func delta(_ a: UInt64, _ b: UInt64) -> UInt64? { b >= a ? b - a : nil }

    static func cpuShares(_ prev: CPUCounters, _ cur: CPUCounters)
        -> (usage: Double, user: Double, system: Double, iowait: Double, steal: Double, idle: Double)? {
        guard let du = delta(prev.user, cur.user), let dn = delta(prev.nice, cur.nice),
              let ds = delta(prev.system, cur.system), let di = delta(prev.idle, cur.idle),
              let dw = delta(prev.iowait, cur.iowait), let dq = delta(prev.irq, cur.irq),
              let dsq = delta(prev.softirq, cur.softirq), let dst = delta(prev.steal, cur.steal) else { return nil }
        let total = du + dn + ds + di + dw + dq + dsq + dst
        guard total > 0 else { return nil }
        let t = Double(total)
        let idle = Double(di) / t * 100
        let wait = Double(dw) / t * 100
        return (usage: max(0, 100 - idle - wait), user: Double(du + dn) / t * 100,
                system: Double(ds + dq + dsq) / t * 100, iowait: wait, steal: Double(dst) / t * 100, idle: idle)
    }

    public static func snapshot(previous: RawSample?, current c: RawSample) -> MetricSnapshot {
        let dt = previous.flatMap { interval($0, c) }.flatMap { $0 >= 0.2 ? $0 : nil }

        // CPU
        var cpu: CPUMetrics?
        if c.cpuTotal != nil || c.load != nil {
            var shares: (usage: Double, user: Double, system: Double, iowait: Double, steal: Double, idle: Double)?
            var perCore: [Double] = []
            if dt != nil, let p = previous, let pt = p.cpuTotal, let ct = c.cpuTotal {
                shares = cpuShares(pt, ct)
                if p.cpuCores.count == c.cpuCores.count {
                    perCore = zip(p.cpuCores, c.cpuCores).map { cpuShares($0, $1)?.usage ?? 0 }
                }
            }
            cpu = CPUMetrics(
                usage: shares?.usage, user: shares?.user, system: shares?.system, iowait: shares?.iowait,
                steal: shares?.steal, idle: shares?.idle, perCore: perCore,
                load1: c.load?.0, load5: c.load?.1, load15: c.load?.2,
                frequencyMHz: c.cpuFreqMHz, maxFrequencyMHz: c.cpuMaxFreqMHz)
        }

        // Сеть
        var network: NetworkMetrics?
        if let net = c.net {
            var rows: [InterfaceRate] = []
            var rxTotal: UInt64 = 0, txTotal: UInt64 = 0
            var rxRate: Double?, txRate: Double?
            for name in net.keys.sorted() where name != "lo" {
                let cur = net[name]!
                var rx: Double?, tx: Double?
                if let dt, let pv = previous?.net?[name] {
                    if let d = delta(pv.rxBytes, cur.rxBytes) { rx = Double(d) / dt }
                    if let d = delta(pv.txBytes, cur.txBytes) { tx = Double(d) / dt }
                }
                rows.append(InterfaceRate(name: name, rxRate: rx, txRate: tx, rxBytes: cur.rxBytes, txBytes: cur.txBytes,
                                          rxErrors: cur.rxErrors, txErrors: cur.txErrors,
                                          rxDropped: cur.rxDropped, txDropped: cur.txDropped))
                if !isVirtualInterface(name) {
                    rxTotal &+= cur.rxBytes; txTotal &+= cur.txBytes
                    if let rx { rxRate = (rxRate ?? 0) + rx }
                    if let tx { txRate = (txRate ?? 0) + tx }
                }
            }
            network = NetworkMetrics(rxRate: rxRate, txRate: txRate, rxTotal: rxTotal, txTotal: txTotal,
                                     interfaces: rows, establishedConnections: c.established, listeningSockets: c.listening)
        }

        // Диски
        var disk: DiskMetrics?
        if c.filesystems != nil || c.disk != nil {
            var read: Double?, write: Double?, iops: Double?
            if let dt, let pd = previous?.disk, let cd = c.disk {
                if let d = delta(pd.sectorsRead, cd.sectorsRead) { read = Double(d) * 512 / dt }
                if let d = delta(pd.sectorsWritten, cd.sectorsWritten) { write = Double(d) * 512 / dt }
                if let r = delta(pd.reads, cd.reads), let w = delta(pd.writes, cd.writes) { iops = Double(r + w) / dt }
            }
            disk = DiskMetrics(filesystems: c.filesystems ?? [], readRate: read, writeRate: write, iops: iops)
        }

        return MetricSnapshot(
            timestamp: c.receivedAt, uptime: c.uptime, cpu: cpu, memory: c.memory, network: network, disk: disk,
            gpus: c.gpus, gpuNote: c.gpuNote, temperatures: c.temperatures,
            topCPU: c.topCPU, topMemory: c.topMemory, interfaces: c.interfaces)
    }

    public static func historyPoint(_ s: MetricSnapshot) -> HistoryPoint {
        HistoryPoint(
            date: s.timestamp, cpu: s.cpu?.usage, memory: s.memory.map { $0.usedFraction * 100 },
            gpu: s.gpus?.compactMap(\.loadPercent).max(), rx: s.network?.rxRate, tx: s.network?.txRate,
            diskRead: s.disk?.readRate, diskWrite: s.disk?.writeRate, cpuTemp: s.cpuTemperature)
    }
}
