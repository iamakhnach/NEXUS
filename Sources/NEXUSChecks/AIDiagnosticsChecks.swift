import Foundation
import NEXUSKit

@MainActor
func runAIDiagnosticsChecks() async {
    print("\n— AI Studio: диагностика сервера, производительность, настройки —")
    let fm = FileManager.default

    /// Фикстура «сервера»: /proc, /sys и утилиты. `sleep` подменён: он двигает счётчики CPU и сети, как будто прошла секунда.
    func fixture(nvidia: Bool, drm: Bool = true, cpuTemp: String? = "coretemp") throws -> (root: URL, env: [String: String]) {
        let root = fm.temporaryDirectory.appendingPathComponent("aidiag-\(UUID().uuidString.prefix(8))")
        func w(_ rel: String, _ text: String, exec: Bool = false) throws {
            let u = root.appendingPathComponent(rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: u, atomically: true, encoding: .utf8)
            if exec { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path) }
        }
        try w("proc/stat", "cpu  1000 0 400 8000 100 0 20 0 0 0\ncpu0 500 0 200 4000 50 0 10 0 0 0\ncpu1 500 0 200 4000 50 0 10 0 0 0\n")
        try w("proc/net/dev", "Inter-|   Receive\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets\n    lo: 5000 1 0 0 0 0 0 0 5000 1 0 0 0 0 0 0\n  eth0: 10000000 100 0 0 0 0 0 0 2000000 50 0 0 0 0 0 0\n wlan0: 100 1 0 0 0 0 0 0 100 1 0 0 0 0 0 0\n")
        try w("proc/meminfo", "MemTotal:       16000000 kB\nMemFree:         1000000 kB\nMemAvailable:    9000000 kB\nBuffers:          500000 kB\nCached:          6000000 kB\nSwapTotal:       4000000 kB\nSwapFree:        3000000 kB\n")
        try w("proc/loadavg", "0.52 0.58 0.59 1/345 6789\n")
        try w("proc/uptime", "5000.00 9000.00\n")
        try w("sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", "3200000\n")
        // sleep двигает счётчики: CPU +ядра заняты, сеть +2 МБ приёма и +0,5 МБ передачи на eth0.
        let statAfter = "cpu  1100 0 440 8060 100 0 20 0 0 0\ncpu0 600 0 220 4030 50 0 10 0 0 0\ncpu1 500 0 220 4030 50 0 10 0 0 0\n"
        let netAfter = "Inter-|   Receive\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets\n    lo: 6000 1 0 0 0 0 0 0 6000 1 0 0 0 0 0 0\n  eth0: 12000000 120 0 0 0 0 0 0 2500000 60 0 0 0 0 0 0\n wlan0: 100 1 0 0 0 0 0 0 100 1 0 0 0 0 0 0\n"
        try w("pathbin/sleep", "#!/bin/sh\ncat > '\(root.path)/proc/stat' <<'EOF'\n\(statAfter)EOF\ncat > '\(root.path)/proc/net/dev' <<'EOF'\n\(netAfter)EOF\n", exec: true)
        try w("pathbin/ps", "#!/bin/sh\necho '  4242  95.0 5242880    05:10 /opt/llama/llama-server -m x.gguf --port 9931 --api-key-file /k'\necho '  100   1.0   1000    10:00 /usr/sbin/sshd'\n", exec: true)
        try w("pathbin/lspci", "#!/bin/sh\necho '0000:00:08.1 VGA compatible controller: Advanced Micro Devices, Inc. [AMD/ATI] Cezanne (rev c5)'\necho '0000:01:00.0 3D controller: NVIDIA Corporation GA107M [GeForce RTX 3050 Ti Mobile] (rev a1)'\n", exec: true)
        switch cpuTemp {
        case "coretemp"?:
            try w("sys/class/hwmon/hwmon0/name", "coretemp\n"); try w("sys/class/hwmon/hwmon0/temp1_label", "Package id 0\n"); try w("sys/class/hwmon/hwmon0/temp1_input", "61000\n")
            try w("sys/class/hwmon/hwmon0/temp2_label", "Core 0\n"); try w("sys/class/hwmon/hwmon0/temp2_input", "58000\n"); try w("sys/class/hwmon/hwmon1/name", "nvme\n"); try w("sys/class/hwmon/hwmon1/temp1_input", "99000\n")
        case "k10temp"?:
            try w("sys/class/hwmon/hwmon0/name", "k10temp\n"); try w("sys/class/hwmon/hwmon0/temp1_label", "Tctl\n"); try w("sys/class/hwmon/hwmon0/temp1_input", "67500\n")
        case "thermal"?:
            try w("sys/class/thermal/thermal_zone0/type", "x86_pkg_temp\n"); try w("sys/class/thermal/thermal_zone0/temp", "55000\n"); try w("sys/class/thermal/thermal_zone1/type", "acpitz\n"); try w("sys/class/thermal/thermal_zone1/temp", "99000\n")
        default: break
        }
        if nvidia {
            try w("pathbin/nvidia-smi", "#!/bin/sh\ncase \"$*\" in *compute-apps*) echo '4242, 1500';; *query-gpu*) echo '0, NVIDIA GeForce RTX 3050 Ti Laptop GPU, 42, 18, 1400, 4096, 61, 38.5, 60.0, 1500, 6000, P2';; esac\n", exec: true)
        }
        if drm {
            try fm.createDirectory(at: root.appendingPathComponent("sys/devices/pci0000:00/0000:00:08.1/hwmon/hwmon3"), withIntermediateDirectories: true)
            try w("sys/devices/pci0000:00/0000:00:08.1/vendor", "0x1002\n"); try w("sys/devices/pci0000:00/0000:00:08.1/device", "0x1638\n")
            try w("sys/devices/pci0000:00/0000:00:08.1/mem_info_vram_used", "268435456\n"); try w("sys/devices/pci0000:00/0000:00:08.1/mem_info_vram_total", "536870912\n")
            try w("sys/devices/pci0000:00/0000:00:08.1/gpu_busy_percent", "37\n")
            try w("sys/devices/pci0000:00/0000:00:08.1/hwmon/hwmon3/temp1_input", "54000\n"); try w("sys/devices/pci0000:00/0000:00:08.1/hwmon/hwmon3/power1_average", "12000000\n")
            try w("sys/devices/pci0000:00/0000:00:08.1/hwmon/hwmon3/freq1_input", "1200000000\n"); try w("sys/devices/pci0000:00/0000:00:08.1/hwmon/hwmon3/freq2_input", "1600000000\n")
            try w("sys/devices/pci0000:00/0000:00:08.1/mem_info_gtt_used", "1073741824\n"); try w("sys/devices/pci0000:00/0000:00:08.1/mem_info_gtt_total", "8589934592\n")
            try w("sys/devices/pci0000:00/0000:01:00.0/vendor", "0x10de\n"); try w("sys/devices/pci0000:00/0000:01:00.0/device", "0x25a0\n")
            for (card, pci) in [("card0", "0000:00:08.1"), ("card1", "0000:01:00.0")] {
                try fm.createDirectory(at: root.appendingPathComponent("sys/class/drm/\(card)"), withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: root.appendingPathComponent("sys/class/drm/\(card)/device").path, withDestinationPath: root.appendingPathComponent("sys/devices/pci0000:00/\(pci)").path)
            }
            try fm.createDirectory(at: root.appendingPathComponent("sys/class/drm/card0-eDP-1/device"), withIntermediateDirectories: true)
        }
        return (root, ["PATH": "\(root.path)/pathbin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": root.path, "NEXUS_PROC": root.appendingPathComponent("proc").path, "NEXUS_SYS": root.appendingPathComponent("sys").path])
    }

    await test("Монитор сервера: CPU, RAM/SWAP, сеть, процессы ИИ; AMD и NVIDIA — раздельные устройства без общего пула") {
        let fx = try fixture(nvidia: true)
        defer { try? fm.removeItem(at: fx.root) }
        let runner = AdminRunner(executor: LocalShellExecutor(env: fx.env))
        let st = try await runner.run(AIScripts.serverMonitor(gapSeconds: 1, includeStatic: true), timeout: 30)
        let staticInfo = AIServerParser.parseStatic(st.stdout)
        check(staticInfo.pci.count == 2 && staticInfo.pciLines.count == 2, "\(staticInfo.pci)")
        guard let s = AIServerParser.parse(st.stdout, gap: 1, staticInfo: staticInfo) else { check(false, st.stdout); return }
        check(s.base.cpuTotal.map { abs($0 - 70) < 0.5 } == true, "CPU: \(String(describing: s.base.cpuTotal))")
        check(s.base.cpuPerCore.count == 2 && s.base.memory?.total == 16_000_000 * 1024 && s.base.memory?.swapUsed == 1_000_000 * 1024 && s.base.loadAverage?.0 == 0.52)
        check(s.base.gpus.count == 1 && s.base.gpus[0].name.contains("3050") && s.base.gpus[0].memoryTotalMiB == 4096 && s.base.gpus[0].utilization == 42 && s.base.gpus[0].temperature == 61 && s.base.gpus[0].powerWatts == 38.5, "NVIDIA: \(s.base.gpus)")
        check(s.otherGPUs.count == 1, "дублей NVIDIA нет, встроенная AMD есть: \(s.otherGPUs.map(\.card))")
        let amd = s.otherGPUs[0]
        check(amd.vendor == "AMD" && amd.card == "card0" && amd.vramTotalBytes == 536_870_912 && amd.vramUsedBytes == 268_435_456 && amd.vramPercent == 50 && amd.busyPercent == 37 && amd.temperature == 54 && amd.powerWatts == 12 && amd.name?.contains("Cezanne") == true, "\(amd)")
        // Память устройств не объединяется: у каждого своя, суммарного поля нет.
        check(s.base.gpus[0].memoryTotalMiB == 4096 && Double(amd.vramTotalBytes ?? 0) / 1_048_576 == 512)
        check(s.network.count == 2 && s.network[0].interface == "eth0" && s.network[0].rxBytesPerSecond == 2_000_000 && s.network[0].txBytesPerSecond == 500_000 && !s.network.contains { $0.interface == "lo" }, "\(s.network)")
        check(s.processes.count == 1 && s.processes[0].pid == 4242 && s.processes[0].rssBytes == 5_242_880 * 1024 && s.processes[0].uptimeSeconds == 310 && s.processes[0].name == "llama-server" && s.processes[0].cpuPercent == 95, "\(s.processes)")
        check(amd.coreClockMHz == 1200 && amd.memoryClockMHz == 1600 && amd.gttUsedBytes == 1_073_741_824 && amd.gttTotalBytes == 8_589_934_592, "частоты и GTT AMD: \(amd)")
        check(s.cpuTemperature == 61 && s.cpuTemperatureSensor == "coretemp / Package id 0", "температура CPU: пакет, а не nvme: \(String(describing: s.cpuTemperature)) \(String(describing: s.cpuTemperatureSensor))")
        check(!s.processes[0].command.contains("/k ") || !AIRedactor.redact(s.processes[0].command).contains("api-key-file /k"), "путь к файлу ключа скрывается")
    }

    await test("Монитор сервера: без nvidia-smi — NVIDIA без метрик, без sysfs — устройств нет (ничего не выдумывается)") {
        let fx = try fixture(nvidia: false)
        defer { try? fm.removeItem(at: fx.root) }
        let runner = AdminRunner(executor: LocalShellExecutor(env: fx.env))
        let r = try await runner.run(AIServerScripts.monitor, timeout: 30)
        guard let s = AIServerParser.parse(r.stdout, gap: 1) else { check(false, r.stdout); return }
        check(s.base.gpus.isEmpty && s.base.gpuProblem != nil, "NVIDIA без nvidia-smi: \(String(describing: s.base.gpuProblem))")
        check(s.otherGPUs.count == 2 && s.otherGPUs.contains { $0.vendor == "NVIDIA" && $0.vramTotalBytes == nil && $0.busyPercent == nil && $0.temperature == nil }, "\(s.otherGPUs)")
        let bare = try fixture(nvidia: false, drm: false)
        defer { try? fm.removeItem(at: bare.root) }
        let r2 = try await AdminRunner(executor: LocalShellExecutor(env: bare.env)).run(AIServerScripts.monitor, timeout: 30)
        let s2 = AIServerParser.parse(r2.stdout, gap: 1)
        check(s2?.otherGPUs.isEmpty == true && s2?.base.gpus.isEmpty == true)
        check(AIServerParser.parse("мусор", gap: 1) == nil && AIServerParser.parse("@@begin\n@@end", gap: 1) != nil)
    }

    await test("Журнал llama.cpp: слои, буферы, KV, контекст — новый и старый формат; недоступное остаётся пустым") {
        let new = """
        ggml_cuda_init: found 1 CUDA devices:
          Device 0: NVIDIA GeForce RTX 3050 Ti Laptop GPU, compute capability 8.6, VMM: yes
        print_info: n_ctx_train      = 131072
        print_info: n_layer          = 24
        load_tensors: loading model tensors, this can take a while... (mmap = true)
        load_tensors: offloading 7 repeating layers to GPU
        load_tensors: offloaded 7/25 layers to GPU
        load_tensors:   CPU_Mapped model buffer size = 10867.71 MiB
        load_tensors:        CUDA0 model buffer size =  2450.00 MiB
        llama_context: n_ctx         = 16384
        llama_context: n_ctx_per_seq = 16384
        llama_context: n_batch       = 128
        llama_context: n_ubatch      = 64
        llama_context: flash_attn    = auto
        llama_kv_cache: size =  384.00 MiB ( 16384 cells,  12 layers,  1/1 seqs), K (q8_0):  192.00 MiB, V (q8_0):  192.00 MiB
        llama_kv_cache:      CUDA0 KV buffer size =   112.00 MiB
        llama_kv_cache:        CPU KV buffer size =   272.00 MiB
        llama_context:      CUDA0 compute buffer size =    98.50 MiB
        llama_context:  CUDA_Host compute buffer size =    12.25 MiB
        system_info: n_threads = 6 (n_threads_batch = 6) / 12 | CUDA : ARCHS = 860 |
        """.split(separator: "\n").map(String.init)
        let l = LlamaCppLogParser.parse(new)
        check(l.totalLayers == 25 && l.gpuLayers == 7 && l.cpuLayers == 18, "слои: \(String(describing: l.gpuLayers))/\(String(describing: l.totalLayers))")
        check(l.devices == ["CUDA0: NVIDIA GeForce RTX 3050 Ti Laptop GPU"], "\(l.devices)")
        check(l.bufferMiB(device: "CPU_Mapped", kind: .model) == 10867.71 && l.bufferMiB(device: "CUDA0", kind: .model) == 2450 && l.bufferMiB(device: "CUDA0", kind: .kv) == 112 && l.bufferMiB(device: "CPU", kind: .kv) == 272)
        check(l.bufferMiB(device: "CUDA0", kind: .compute) == 98.5 && l.bufferMiB(device: "CUDA_Host", kind: .compute) == 12.25)
        check(l.kvTotalMiB == 384 && l.kvTypeK == "q8_0" && l.kvTypeV == "q8_0" && l.kvCells == 16384 && l.kvLayers == 12)
        check(l.contextSize == 16384 && l.batchSize == 128 && l.ubatchSize == 64 && l.threads == 6 && l.threadsBatch == 6 && l.flashAttention == "auto", "ctx \(String(describing: l.contextSize))")
        check(l.modelMiB(onGPU: true) == 2450 && l.modelMiB(onGPU: false) == 10867.71 && AILaunchLayout.isGPUDevice("CUDA0") && !AILaunchLayout.isGPUDevice("CUDA_Host") && !AILaunchLayout.isGPUDevice("CPU_Mapped") && AILaunchLayout.isGPUDevice("Vulkan0"))
        check(LlamaCppLogParser.repeatingLayers(new) == 24, "n_layer отдельно от «offloaded x/y»")
        check(l.hasData && l.problems.isEmpty && l.sourceLines.count >= 10)

        let old = """
        llm_load_tensors: offloaded 20/33 layers to GPU
        llm_load_tensors:        CPU buffer size =  1500.25 MiB
        llm_load_tensors:      CUDA0 buffer size =  2600.00 MiB
        llama_new_context_with_model: n_ctx      = 4096
        llama_new_context_with_model: n_batch    = 512
        llama_new_context_with_model: n_ubatch   = 512
        llama_kv_cache_init: KV self size  =  512.00 MiB, K (f16):  256.00 MiB, V (f16):  256.00 MiB
        llama_new_context_with_model:      CUDA0 compute buffer size =   296.00 MiB
        llama_new_context_with_model:  CUDA_Host compute buffer size =    16.01 MiB
        llama_new_context_with_model:        CPU output buffer size =     0.98 MiB
        """.split(separator: "\n").map(String.init)
        let o = LlamaCppLogParser.parse(old)
        check(o.gpuLayers == 20 && o.totalLayers == 33 && o.cpuLayers == 13 && o.bufferMiB(device: "CPU", kind: .model) == 1500.25 && o.bufferMiB(device: "CUDA0", kind: .model) == 2600, "старый формат: \(o.buffers)")
        check(o.kvTotalMiB == 512 && o.kvTypeK == "f16" && o.contextSize == 4096 && o.batchSize == 512 && o.bufferMiB(device: "CPU", kind: .output) == 0.98 && o.bufferMiB(device: "CUDA0", kind: .compute) == 296)

        // Другой runtime-бэкенд и единицы измерения.
        let vk = LlamaCppLogParser.parse(["ggml_vulkan: Found 1 Vulkan devices:", "ggml_vulkan: 0 = AMD Radeon Graphics (RADV RENOIR) (radv) | uma: 1 | fp16: 1", "load_tensors:      Vulkan0 model buffer size =  3.50 GiB", "load_tensors:   CPU_Mapped model buffer size =  512 KiB"])
        check(vk.devices == ["Vulkan0: AMD Radeon Graphics"] && vk.bufferMiB(device: "Vulkan0", kind: .model) == 3584 && vk.bufferMiB(device: "CPU_Mapped", kind: .model) == 0.5, "\(vk.devices) \(vk.buffers)")

        // Нет данных: ничего не выдумывается.
        for junk in [[], ["", "   "], ["hello world", "n_layer"], ["offloaded x/y layers to GPU"]] {
            let e = LlamaCppLogParser.parse(junk)
            check(!e.hasData && e.totalLayers == nil && e.gpuLayers == nil && e.cpuLayers == nil && e.buffers.isEmpty && e.kvTotalMiB == nil && e.contextSize == nil, "\(junk)")
        }
        // Есть только число слоёв на GPU без общего — CPU-слои не вычисляются.
        var half = AILaunchLayout(); half.gpuLayers = 5
        check(half.cpuLayers == nil)
        // Проблемы из журнала.
        let bad = LlamaCppLogParser.parse(["ggml_cuda_init: failed to initialize CUDA: out of memory", "all good"])
        check(bad.problems.count == 1 && !bad.hasData)
    }

    await test("История запусков: запись по PID+старту, замена дубликата, лимит, сохранение") {
        let url = fm.temporaryDirectory.appendingPathComponent("launches-\(UUID().uuidString.prefix(8)).json")
        defer { try? fm.removeItem(at: url) }
        let store = AILaunchStore(url: url)
        var lay = AILaunchLayout(); lay.totalLayers = 25; lay.gpuLayers = 7
        let sid = UUID()
        func rec(_ id: String, inst: String = "i-1", gpu: Int = 7) -> AILaunchRecord { var l = lay; l.gpuLayers = gpu; return AILaunchRecord(id: id, instanceID: inst, serverID: sid, pid: 1, capturedAt: Date(), modelPath: "/m.gguf", requested: ["-ngl": "7"], layout: l) }
        store.upsert(rec("a")); store.upsert(rec("a", gpu: 9)); store.upsert(rec("b")); store.upsert(rec("x", inst: "i-2"))
        check(store.records(instanceID: "i-1").count == 2 && store.latest(instanceID: "i-1")?.id == "b" && store.records(instanceID: "i-1").first { $0.id == "a" }?.layout.gpuLayers == 9, "дубликат заменён, не добавлен")
        for i in 0..<30 { store.upsert(rec("n\(i)")) }
        check(store.records(instanceID: "i-1").count == AILaunchStore.maxPerInstance && store.records(instanceID: "i-2").count == 1)
        let again = AILaunchStore(url: url)
        check(again.records.count == store.records.count && again.latest(instanceID: "i-1")?.id == "n29")
        again.remove(instanceID: "i-1"); check(again.records(instanceID: "i-1").isEmpty && again.records(instanceID: "i-2").count == 1)
    }

    await test("Телеметрия runtime: /metrics, /slots, /props — достоверность, причины недоступности, скорость по разности счётчиков") {
        func out(metricsCode: Int, body: String, slotsCode: Int = 200, slots: String = "[]", props: String? = nil) -> String {
            var o = "@@begin\n@@metrics\n\(metricsCode)|0.01\n@@metricsbody\n\(body)\n@@slots\n\(slotsCode)|0.01\n@@slotsbody\n\(slots)\n"
            if let props { o += "@@props\n200|0.01\n@@propsbody\n\(props)\n" }
            return o + "@@end\n"
        }
        func prom(prompt: Double, ptSec: Double, pred: Double, predSec: Double, extra: String = "") -> String {
            "# HELP llamacpp:prompt_tokens_total x\n# TYPE llamacpp:prompt_tokens_total counter\nllamacpp:prompt_tokens_total \(prompt)\nllamacpp:prompt_seconds_total \(ptSec)\nllamacpp:tokens_predicted_total \(pred)\nllamacpp:tokens_predicted_seconds_total \(predSec)\nllamacpp:prompt_tokens_seconds 80.5\nllamacpp:predicted_tokens_seconds 24.25\nllamacpp:requests_processing 1\nllamacpp:requests_deferred 2\n" + extra
        }
        let t0 = AIRuntimeTelemetryParser.parse(out(metricsCode: 200, body: prom(prompt: 100, ptSec: 2, pred: 200, predSec: 8), props: "{\"model_path\":\"/m/x.gguf\",\"total_slots\":4,\"build_info\":\"b1234-abc\",\"default_generation_settings\":{\"n_ctx\":8192}}"))!
        let t1 = AIRuntimeTelemetryParser.parse(out(metricsCode: 200, body: prom(prompt: 160, ptSec: 3, pred: 260, predSec: 10, extra: "llamacpp:kv_cache_usage_ratio 0.25\nllamacpp:kv_cache_tokens 2048\n"), slots: "[{\"id\":0,\"n_ctx\":8192,\"is_processing\":true,\"n_past\":300},{\"id\":1,\"n_ctx\":8192,\"is_processing\":false}]"))!
        check(t0.metricsStatus == .ok && t0.counters["tokens_predicted_total"] == 200 && t0.props?.contextSize == 8192 && t0.props?.totalSlots == 4 && t0.props?.buildInfo == "b1234-abc" && t0.propsStatus == .ok)
        check(t1.slots.count == 2 && t1.slots[0].isProcessing == true && t1.slots[0].usedTokens == 300 && t1.slots[1].usedTokens == nil, "\(t1.slots)")
        let m = AIRuntimeMetrics.make(current: t1, previous: t0, logContext: 4096)
        check(m.generationInstant.confidence == .approximate && abs((m.generationInstant.value ?? 0) - 30) < 0.001, "60 ток / 2 с = 30: \(String(describing: m.generationInstant.value))")
        check(m.promptInstant.confidence == .approximate && abs((m.promptInstant.value ?? 0) - 60) < 0.001 && m.promptInstant.source == .runtimeAPI)
        check(m.generationAverage.confidence == .confirmed && m.generationAverage.value == 24.25 && m.promptAverage.value == 80.5)
        check(m.kvUsagePercent.value == 25 && m.kvUsagePercent.confidence == .confirmed && m.activeRequests.value == 1 && m.queueLength.value == 2)
        check(m.contextUsed.value == 2048, "kv_cache_tokens приоритетнее /slots")
        check(m.contextCapacity.value == 8192 && m.contextCapacity.note == "/slots", "без /props — из /slots, а не из журнала (4096)")
        check(AIRuntimeMetrics.make(current: t0, previous: nil, logContext: 4096).contextCapacity.note == "/props", "/props приоритетнее")
        check(AIRuntimeMetrics.make(current: t1, previous: nil, logContext: 4096).contextCapacity.value == 8192)
        // Нет прироста — «нет активной генерации», а не ноль; сброс счётчика — не отрицательная скорость.
        let idle = AIRuntimeMetrics.make(current: t1, previous: t1, logContext: nil)
        check(idle.generationInstant.value == nil && idle.generationInstant.confidence == .unavailable && idle.generationInstant.note == L10n.t("ai.studio.rt.idle"))
        let reset = AIRuntimeMetrics.make(current: t0, previous: t1, logContext: nil)
        check(reset.generationInstant.value == nil && reset.generationInstant.note == L10n.t("ai.studio.rt.counterReset"))
        check(AIRuntimeMetrics.make(current: t1, previous: nil, logContext: nil).generationInstant.note == L10n.t("ai.studio.rt.needTwo"), "один замер — скорость не считается")
        // Метрики не включены: причина и запасные источники (слоты) вместо выдумки.
        let off = AIRuntimeTelemetryParser.parse(out(metricsCode: 501, body: "{\"error\":{\"message\":\"start with --metrics\"}}", slots: "[{\"id\":0,\"n_ctx\":4096,\"is_processing\":true},{\"id\":1,\"n_ctx\":4096,\"is_processing\":false}]"))!
        check(off.metricsStatus == .notEnabled && off.counters.isEmpty)
        let mo = AIRuntimeMetrics.make(current: off, previous: off, logContext: nil)
        check(!mo.metricsEnabled && mo.generationInstant.value == nil && mo.generationInstant.note == L10n.t("ai.studio.rt.needMetrics") && mo.kvUsagePercent.value == nil && mo.queueLength.value == nil)
        check(mo.activeRequests.value == 1 && mo.activeRequests.note == "/slots" && mo.contextCapacity.value == 4096 && mo.contextUsed.value == nil, "слоты дают активные запросы и ёмкость")
        let denied = AIRuntimeTelemetryParser.parse(out(metricsCode: 401, body: "", slotsCode: 401))!
        check(denied.metricsStatus == .unauthorized && AIRuntimeMetrics.make(current: denied, previous: nil, logContext: nil).activeRequests.value == nil)
        let down = AIRuntimeTelemetryParser.parse(out(metricsCode: 0, body: "", slotsCode: 0))!
        check(down.metricsStatus == .unreachable && AIRuntimeMetrics.make(current: down, previous: nil, logContext: nil).generationAverage.note == L10n.t("ai.studio.rt.unreachable"))
        check(AIRuntimeTelemetryParser.parse("мусор") == nil)
        check(AIRuntimeMetrics.make(current: nil, previous: nil, logContext: 2048).contextCapacity.value == 2048 && AIRuntimeMetrics.make(current: nil, previous: nil, logContext: nil).generationAverage.value == nil)
        check(AIRuntimeTelemetryParser.parseCounters("llamacpp:x nan\nother:y 1\nllamacpp:z 3").keys.sorted() == ["z"], "нечисловые и чужие метрики отбрасываются")
    }

    await test("Предупреждения: пороги оборудования, памяти, процесса и API; стабильность во времени; только наблюдение") {
        func snap(nvTemp: Double?, nvUsed: Double, amdTemp: Double?, ramAvail: UInt64, cpuT: Double?) -> AIServerSnapshot {
            let g = AIGPUSample(index: 0, name: "RTX", utilization: 10, memoryUtilization: nil, memoryUsedMiB: nvUsed, memoryTotalMiB: 4096, temperature: nvTemp, powerWatts: nil, powerLimitWatts: nil, graphicsClockMHz: nil, memoryClockMHz: nil, pState: nil)
            let base = AISnapshot(date: Date(), cpuTotal: nil, cpuPerCore: [], loadAverage: nil, cpuFrequencyMHz: nil,
                                  memory: AIMemorySample(total: 16 << 30, free: 0, available: ramAvail, buffers: 0, cached: 0, swapTotal: 0, swapFree: 0), gpus: [g], gpuProblem: nil, process: nil, processVRAMMiB: nil,
                                  managedPID: nil, externalPID: nil, portListening: false, health: .ok, uptimeSeconds: nil, logTail: [])
            let amd = AIOtherGPU(card: "card0", pciAddress: "x", vendorID: "1002", deviceID: "1", vendor: "AMD", name: "Radeon", vramUsedBytes: nil, vramTotalBytes: nil, busyPercent: nil, temperature: amdTemp, powerWatts: nil)
            return AIServerSnapshot(base: base, otherGPUs: [amd], network: [], processes: [], cpuTemperature: cpuT, cpuTemperatureSensor: "coretemp")
        }
        check(AIAlertEvaluator.evaluate(server: nil).isEmpty)
        check(AIAlertEvaluator.evaluate(server: snap(nvTemp: 60, nvUsed: 1000, amdTemp: 50, ramAvail: 8 << 30, cpuT: 60)).isEmpty, "в норме — предупреждений нет")
        let hot = AIAlertEvaluator.evaluate(server: snap(nvTemp: 93, nvUsed: 4000, amdTemp: 82, ramAvail: 300 << 20, cpuT: 96))
        let byID = Dictionary(uniqueKeysWithValues: hot.map { ($0.id, $0) })
        check(byID["hw.temp.nv0"]?.severity == .critical && byID["hw.temp.drm:card0"]?.severity == .warning && byID["hw.temp.cpu"]?.severity == .critical, "температуры: NVIDIA и AMD отдельно: \(hot.map(\.id))")
        check(byID["mem.vram.nv0"]?.severity == .critical && byID["mem.ram"]?.severity == .critical && hot.first?.severity == .critical && hot.last!.severity <= hot.first!.severity, "VRAM и RAM")
        check(byID["hw.temp.nv0"]?.category == .hardware && byID["mem.ram"]?.category == .memory && byID["hw.temp.nv0"]?.source == .driver && byID["hw.temp.cpu"]?.source == .os)
        // Экземпляр.
        func input(status: AIInstanceStatus = .running, health: AIHealth? = .ok, swap: UInt64? = nil, problems: [String] = [], metrics: AIRuntimeMetrics? = nil, age: TimeInterval? = 1, layout: AILaunchLayout? = nil, ngl: Int? = nil, ms: AIRuntimeTelemetry.EndpointStatus? = .ok) -> AIAlertInput {
            AIAlertInput(instanceID: "i1", instanceName: "A", status: status, health: health, process: swap.map { AIProcessDetail(pid: 1, startTime: "x", swapBytes: $0) }, layout: layout, requestedGPULayers: ngl,
                         runtime: metrics, runtimeMetricsStatus: ms, logProblems: problems, dataAge: age, pollInterval: 5)
        }
        check(AIAlertEvaluator.evaluate(input()).isEmpty, "здоровый экземпляр")
        check(AIAlertEvaluator.evaluate(input(status: .error("упал"), health: .unreachable)).contains { $0.id == "proc.error.i1" && $0.severity == .critical })
        check(AIAlertEvaluator.evaluate(input(problems: ["ggml_cuda: CUDA error: out of memory", "ok"])).contains { $0.id == "proc.oom.i1" && $0.severity == .critical && $0.source == .runtimeLog })
        check(AIAlertEvaluator.evaluate(input(health: .unreachable)).contains { $0.id == "api.down.i1" && $0.category == .api }, "процесс жив, API молчит")
        check(!AIAlertEvaluator.evaluate(input(status: .starting, health: .unreachable)).contains { $0.id == "api.down.i1" }, "при загрузке молчание API — норма")
        check(AIAlertEvaluator.evaluate(input(health: .unauthorized)).contains { $0.id == "api.auth.i1" })
        check(!AIAlertEvaluator.evaluate(input(status: .stopped, health: .unreachable)).contains { $0.category == .api }, "остановленный экземпляр API не проверяется")
        check(AIAlertEvaluator.evaluate(input(swap: 100 << 20)).contains { $0.id == "mem.swap.i1" } && !AIAlertEvaluator.evaluate(input(swap: 0)).contains { $0.id == "mem.swap.i1" })
        var lay = AILaunchLayout(); lay.totalLayers = 25; lay.gpuLayers = 5
        check(AIAlertEvaluator.evaluate(input(layout: lay, ngl: 7)).contains { $0.id == "proc.layers.i1" && $0.severity == .info }, "заданное ≠ подтверждённому")
        check(!AIAlertEvaluator.evaluate(input(layout: lay, ngl: 5)).contains { $0.id == "proc.layers.i1" } && !AIAlertEvaluator.evaluate(input(layout: lay, ngl: 99)).contains { $0.id == "proc.layers.i1" }, "-ngl ≥ слоёв — не расхождение")
        let tel = AIRuntimeTelemetryParser.parse("@@begin\n@@metrics\n200|0\n@@metricsbody\nllamacpp:kv_cache_usage_ratio 0.95\nllamacpp:requests_deferred 3\nllamacpp:kv_cache_tokens 950\n@@slots\n200|0\n@@slotsbody\n[{\"id\":0,\"n_ctx\":1000}]\n@@end")
        let rm = AIRuntimeMetrics.make(current: tel, previous: nil, logContext: nil)
        let rtAlerts = AIAlertEvaluator.evaluate(input(metrics: rm))
        check(rtAlerts.contains { $0.id == "rt.kv.i1" } && rtAlerts.contains { $0.id == "rt.ctx.i1" } && rtAlerts.contains { $0.id == "rt.queue.i1" && $0.severity == .info })
        check(AIAlertEvaluator.evaluate(input(ms: .notEnabled)).contains { $0.id == "rt.nometrics.i1" && $0.severity == .info })
        check(AIAlertEvaluator.evaluate(input(age: 60)).contains { $0.id == "data.stale.i1" }, "устаревшие данные помечаются")
        // Центр: время «с» сохраняется, снятые попадают в недавние.
        let center = AIAlertCenter()
        let a1 = AIAlert(id: "x", severity: .warning, category: .api, title: "t", detail: "d", source: .app, instanceID: nil)
        let t0 = Date(timeIntervalSince1970: 1000)
        center.update([a1], now: t0)
        center.update([a1], now: t0.addingTimeInterval(60))
        check(center.active.count == 1 && center.active[0].since == t0, "то же условие — время начала не сбрасывается")
        var a2 = a1; a2.severity = .critical
        center.update([a2], now: t0.addingTimeInterval(120))
        check(center.active[0].alert.severity == .critical && center.active[0].since == t0 && center.highestSeverity == .critical)
        center.update([], now: t0.addingTimeInterval(180))
        check(center.active.isEmpty && center.recent.count == 1 && center.recent[0].resolvedAt == t0.addingTimeInterval(180) && center.highestSeverity == nil)
        for i in 0..<70 { center.update([AIAlert(id: "n\(i)", severity: .info, category: .process, title: "", detail: "", source: .app, instanceID: nil)], now: t0.addingTimeInterval(Double(300 + i))) }
        check(center.recent.count <= AIAlertCenter.maxRecent)
        for k in ["ai.alert.severity.info", "ai.alert.severity.warning", "ai.alert.severity.critical", "ai.alert.category.hardware", "ai.alert.category.memory", "ai.alert.category.process", "ai.alert.category.api"] { check(L10n.t(k) != k, k) }
    }

    await test("Загрузка GPU: если драйвер сообщает 0 %, процент считается по занятой видеопамяти") {
        func nv(util: Double?, used: Double?, total: Double?) -> AIGPUSample {
            AIGPUSample(index: 0, name: "g", utilization: util, memoryUtilization: 0, memoryUsedMiB: used, memoryTotalMiB: total, temperature: nil, powerWatts: nil, powerLimitWatts: nil, graphicsClockMHz: nil, memoryClockMHz: nil, pState: nil)
        }
        let a = nv(util: 0, used: 1024, total: 4096)
        check(a.loadPercent == 25 && a.loadFromVRAM && a.memoryLoadPercent == 25, "0 % от драйвера → расчёт: \(String(describing: a.loadPercent))")
        let b = nv(util: 42, used: 1024, total: 4096)
        check(b.loadPercent == 42 && !b.loadFromVRAM, "значение драйвера не подменяется")
        let c = nv(util: nil, used: 2048, total: 4096)
        check(c.loadPercent == 50 && c.loadFromVRAM)
        let d = nv(util: 0, used: 0, total: 4096)
        check(d.loadPercent == 0 && !d.loadFromVRAM, "ничего не занято — настоящий ноль")
        let e = nv(util: 0, used: nil, total: nil)
        check(e.loadPercent == 0 && !e.loadFromVRAM, "объём неизвестен — ничего не выдумываем")
        let amd = AIOtherGPU(card: "card0", pciAddress: "x", vendorID: "1002", deviceID: "1", vendor: "AMD", name: nil, vramUsedBytes: 134_217_728, vramTotalBytes: 536_870_912, busyPercent: 0, temperature: nil, powerWatts: nil)
        check(amd.loadPercent == 25 && amd.loadFromVRAM)
        let m = GPUMetrics(index: 0, vendor: "NVIDIA", name: "g", utilization: 0, vramUsed: 1 << 30, vramTotal: 4 << 30, temperature: nil, powerWatts: nil, powerLimitWatts: nil, clockMHz: nil, memoryClockMHz: nil)
        check(m.loadPercent == 25 && m.loadFromVRAM)
        var m2 = m; m2.utilization = 60
        check(m2.loadPercent == 60 && !m2.loadFromVRAM)
    }

    await test("Оборудование: температура CPU из hwmon (coretemp, k10temp) и thermal_zone, частоты AMD из pp_dpm, отсутствие датчиков") {
        @MainActor func snap(_ cpuTemp: String?, drm: Bool = false) async throws -> AIServerSnapshot? {
            let fx = try fixture(nvidia: false, drm: drm, cpuTemp: cpuTemp)
            defer { try? fm.removeItem(at: fx.root) }
            if drm {   // без hwmon freq: текущая частота — строка со «*» в pp_dpm_*
                let d = fx.root.appendingPathComponent("sys/devices/pci0000:00/0000:00:08.1")
                try? fm.removeItem(at: d.appendingPathComponent("hwmon/hwmon3/freq1_input")); try? fm.removeItem(at: d.appendingPathComponent("hwmon/hwmon3/freq2_input"))
                try "0: 400Mhz\n1: 800Mhz *\n2: 1600Mhz\n".write(to: d.appendingPathComponent("pp_dpm_sclk"), atomically: true, encoding: .utf8)
                try "0: 1000Mhz\n1: 1333Mhz *\n".write(to: d.appendingPathComponent("pp_dpm_mclk"), atomically: true, encoding: .utf8)
            }
            let r = try await AdminRunner(executor: LocalShellExecutor(env: fx.env)).run(AIScripts.serverMonitor(gapSeconds: 1), timeout: 30)
            return AIServerParser.parse(r.stdout, gap: 1)
        }
        let k = try await snap("k10temp")
        check(k?.cpuTemperature == 67.5 && k?.cpuTemperatureSensor == "k10temp / Tctl", "\(String(describing: k?.cpuTemperatureSensor))")
        let t = try await snap("thermal")
        check(t?.cpuTemperature == 55 && t?.cpuTemperatureSensor?.hasPrefix("thermal") == true, "thermal_zone x86_pkg_temp, а не acpitz: \(String(describing: t?.cpuTemperature))")
        let none = try await snap(nil)
        check(none != nil && none?.cpuTemperature == nil && none?.cpuTemperatureSensor == nil, "нет датчика — «Недоступно», не ноль")
        let pp = try await snap(nil, drm: true)
        let amd = pp?.otherGPUs.first { $0.vendor == "AMD" }
        check(amd?.coreClockMHz == 800 && amd?.memoryClockMHz == 1333, "частоты из pp_dpm_*: \(String(describing: amd))")
        // Старая запись без новых полей читается: частот и GTT нет.
        let old = AIServerParser.parse("@@begin\n@@drm\nCARD|card0|0x1002|0x1638|100|200|10|50000|1000000|x|0000:00:08.1\n@@end", gap: 1)
        check(old?.otherGPUs.first?.coreClockMHz == nil && old?.otherGPUs.first?.gttTotalBytes == nil && old?.otherGPUs.first?.vramTotalBytes == 200)
    }

    await test("Показатели экземпляров: хранение, лимит, пики, настройки с совместимостью") {
        let dir = fm.temporaryDirectory.appendingPathComponent("aiperf-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("perf.json")
        var store: AIPerfStore? = AIPerfStore(url: url)
        let e = AIPerfEntry(serverID: UUID(), instanceID: "i-1", instanceName: "A", model: "m", source: .chat, promptTokens: 10, completionTokens: 20, promptPerSecond: 90, generationPerSecond: 21, seconds: 1.5)
        store!.record(e)
        store!.record(AIPerfEntry(serverID: nil, instanceID: "i-2", instanceName: "B", model: "m", source: .test, generationPerSecond: 7, peakRSSBytes: 1 << 30, peakVRAMMiB: 900))
        check(store!.entries.count == 2 && store!.entries(instanceID: "i-1").count == 1 && store!.entries[0].instanceID == "i-2")
        store = nil
        let again = AIPerfStore(url: url)
        check(again.entries.count == 2 && again.entries.last?.id == e.id && again.entries.last?.generationPerSecond == 21, "сохранение между запусками")
        for _ in 0..<(AIPerfStore.maxEntries + 20) { again.record(AIPerfEntry(serverID: nil, instanceID: "i-3", instanceName: "C", model: "m", source: .chat)) }
        check(again.entries.count == AIPerfStore.maxEntries)
        again.removeInstance("i-3"); check(again.entries.allSatisfy { $0.instanceID != "i-3" })
        again.clear(); check(again.entries.isEmpty)
        var peaks = AIPerfPeaks()
        func snap(rss: UInt64?, vram: Double?) -> AISnapshot {
            AISnapshot(date: Date(), cpuTotal: nil, cpuPerCore: [], loadAverage: nil, cpuFrequencyMHz: nil, memory: nil, gpus: [], gpuProblem: nil,
                       process: rss.map { AIProcessInfo(pid: 1, uptimeSeconds: 1, rssBytes: $0, cpuPercent: nil, threads: nil) }, processVRAMMiB: vram, managedPID: 1, externalPID: nil,
                       portListening: true, health: .ok, uptimeSeconds: nil, logTail: [])
        }
        peaks.add(nil); peaks.add(snap(rss: 5, vram: nil)); peaks.add(snap(rss: 9, vram: 700)); peaks.add(snap(rss: 7, vram: 300))
        check(peaks.rssBytes == 9 && peaks.vramMiB == 700)
        // Настройки: старый файл без новых ключей читается, значения по умолчанию подставляются.
        let old = try JSONDecoder().decode(AIStudioSettings.self, from: Data("{\"enterSends\":false,\"refreshInterval\":10}".utf8))
        check(old.enterSends == false && old.refreshInterval == 10 && old.monitorInterval == 5 && old.defaultPortStart == 8080 && old.defaultHost == "0.0.0.0" && old.runtimeSearchDirs.isEmpty && old.historyRetentionDays == 0)
        let sStore = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        sStore.settings.monitorInterval = 10; sStore.settings.runtimeSearchDirs = ["~/bin"]; sStore.settings.defaultLaunchValues = ["-ngl": "20"]
        let reload = AIStudioSettingsStore(url: dir.appendingPathComponent("s.json"))
        check(reload.settings.monitorInterval == 10 && reload.settings.runtimeSearchDirs == ["~/bin"] && reload.settings.defaultLaunchValues["-ngl"] == "20")
        let odd = try JSONDecoder().decode(AIStudioSettings.self, from: Data("{\"monitorInterval\":30,\"refreshInterval\":0}".utf8))
        check(odd.monitorInterval == 5 && odd.refreshInterval == 5 && AIStudioSettings.intervals == [1, 2, 5, 10] && AIStudioSettings().monitorInterval == 5, "допустимы 1, 2, 5, 10; по умолчанию 5")
        let json = String(decoding: try Data(contentsOf: dir.appendingPathComponent("s.json")), as: UTF8.self)
        check(!json.lowercased().contains("bearer") && !json.contains("api_key"), "секретов в настройках нет")
        try? fm.removeItem(at: dir)
    }
}

/// Готовый скрипт монитора для проверок (один замер, 1 секунда).
enum AIServerScripts { static var monitor: String { AIScripts.serverMonitor(gapSeconds: 1) } }
