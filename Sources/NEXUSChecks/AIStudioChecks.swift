import Foundation
import NEXUSKit

/// Собирает заголовок GGUF для проверок разбора.
private enum GGUFBuilder {
    static func u32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
    static func u64(_ v: UInt64) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 8) }
    static func str(_ s: String) -> Data { u64(UInt64(s.utf8.count)) + Data(s.utf8) }
    static func kvString(_ k: String, _ v: String) -> Data { str(k) + u32(8) + str(v) }
    static func kvU32(_ k: String, _ v: UInt32) -> Data { str(k) + u32(4) + u32(v) }
    static func kvStringArray(_ k: String, _ items: [String]) -> Data {
        str(k) + u32(9) + u32(8) + u64(UInt64(items.count)) + items.reduce(Data()) { $0 + str($1) }
    }
    static func file(version: UInt32 = 3, kvs: [Data], count: UInt64? = nil) -> Data {
        Data("GGUF".utf8) + u32(version) + u64(0) + u64(count ?? UInt64(kvs.count)) + kvs.reduce(Data()) { $0 + $1 }
    }
    static func model(arch: String = "gpt-oss", name: String = "Тестовая модель", fileType: UInt32? = 38, ctx: UInt32 = 131072, blocks: UInt32 = 24, size: String? = "20B", tokenizerItems: Int = 3) -> Data {
        var kvs = [kvString("general.architecture", arch), kvString("general.name", name)]
        if let size { kvs.append(kvString("general.size_label", size)) }
        if let fileType { kvs.append(kvU32("general.file_type", fileType)) }
        kvs += [kvU32("\(arch).context_length", ctx), kvU32("\(arch).block_count", blocks)]
        kvs.append(kvStringArray("tokenizer.ggml.tokens", (0..<tokenizerItems).map { "tok\($0)" }))
        return file(kvs: kvs)
    }
}

@MainActor
func runAIStudioChecks() async {
    print("\n— AI Studio: модель данных, реестр, runtime, каталог моделей —")
    let serverID = UUID()

    await test("Данные: сущности кодируются, идентификатор модели детерминирован, экземпляр ≠ файл модели") {
        let a1 = AIModelArtifact(serverID: serverID, path: "/m/a.gguf", sizeBytes: 5, source: .manual)
        let a2 = AIModelArtifact(serverID: serverID, path: "/m/a.gguf")
        let a3 = AIModelArtifact(serverID: serverID, path: "/m/b.gguf")
        check(a1.id == a2.id && a1.id != a3.id && a1.id.hasPrefix("m-"))
        check(a1.directory == "/m" && a1.fileName == "a.gguf" && a1.name == "a")
        var reg = AIStudioRegistry(searchPaths: ["~/Models"])
        reg.artifacts = [a1]
        reg.configs = [AILaunchConfig(id: "c", name: "c", values: ["-ngl": "3"])]
        reg.endpoints = [AIEndpoint(id: "e", name: "внешний", serverID: nil, kind: .openAICompatible, baseURL: "https://x.example/v1", access: .direct, keyAccount: "ai.endpoint.e")]
        let back = try JSONDecoder().decode(AIStudioRegistry.self, from: JSONEncoder().encode(reg))
        check(back == reg && back.endpoints[0].instanceID == nil)
        let json = String(decoding: try JSONEncoder().encode(reg), as: UTF8.self)
        check(!json.lowercased().contains("secret") && !json.contains("Bearer"), "ключей в реестре нет, только имя записи Keychain")
    }

    await test("Миграция: профиль GPT-OSS превращается в runtime + модель + конфигурацию + экземпляр + endpoint с тем же запуском") {
        var p = AIModelProfile(host: "192.168.0.172")
        p.extraArgs = ["--flash-attn", "on"]
        let reg = AIStudioMigration.migrate(profiles: [p], serverID: serverID)
        check(reg.runtimes.count == 1 && reg.artifacts.count == 1 && reg.configs.count == 1 && reg.instances.count == 1 && reg.endpoints.count == 1)
        check(reg.instances[0].id == p.id, "идентификатор профиля = экземпляр: каталог состояния на сервере тот же")
        check(reg.artifacts[0].path == p.modelPath && reg.runtimes[0].binaryPath == p.binaryPath)
        check(reg.endpoints[0].instanceID == p.id && reg.endpoints[0].baseURL == "http://192.168.0.172:9931/v1" && reg.endpoints[0].kind == .llamaCpp)
        let dir = tempURL("mig").deletingLastPathComponent().appendingPathComponent("aistudio-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = AIStudioStore(serverID: serverID, serverHost: "192.168.0.172", storeURL: dir.appendingPathComponent("r.json"))
        _ = store
        let spec = try AIStudioStoreHolder.spec(reg, serverID: serverID, host: "192.168.0.172", dir: dir, instance: p.id)
        // Единственное отличие от прежнего профиля — включённые по умолчанию метрики runtime (--metrics).
        check(spec.arguments.filter { $0 != "--metrics" } == p.arguments() && spec.arguments.contains("--metrics"), "аргументы запуска совпадают с прежним профилем, кроме метрик:\n\(spec.arguments)\n\(p.arguments())")
        check(spec.displayCommand.replacingOccurrences(of: " --metrics", with: "") == p.displayCommand && spec.workingDirectory == p.modelDir && spec.port == 9931)
        check(spec.stateDirectory == p.stateDir)
    }

    await test("Миграция из файла прежнего раздела: читается один раз, затем живёт новый реестр") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = dir.appendingPathComponent("legacy.json")
        let p = AIModelProfile(host: "10.0.0.5")
        let obj: [String: Any] = ["profiles": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(p))], "selectedID": p.id, "autoRefresh": true, "interval": 3.0, "benchmarks": []]
        try JSONSerialization.data(withJSONObject: obj).write(to: legacy)
        let url = dir.appendingPathComponent("new.json")
        let s1 = AIStudioStore(serverID: serverID, serverHost: "10.0.0.5", storeURL: url, legacyURL: legacy)
        check(s1.registry.instances.map(\.id) == [p.id] && s1.registry.migratedFromLegacy)
        check(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.removeItem(at: legacy)
        let s2 = AIStudioStore(serverID: serverID, serverHost: "10.0.0.5", storeURL: url, legacyURL: legacy)
        check(s2.registry == s1.registry, "новый файл — источник истины")
        let empty = AIStudioStore(serverID: serverID, serverHost: "x", storeURL: dir.appendingPathComponent("none.json"), legacyURL: dir.appendingPathComponent("nope.json"))
        check(empty.registry.instances.isEmpty && empty.registry.artifacts.isEmpty && empty.registry.runtimes.isEmpty, "без данных каталог пуст: фиктивных моделей нет")
    }

    await test("Реестр: порты и ссылки, один файл модели — несколько экземпляров, защита от удаления используемого") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let st = AIStudioStore(serverID: serverID, serverHost: "192.168.0.10", storeURL: dir.appendingPathComponent("r.json"))
        check(st.saveRuntime(AIRuntimeInstall(id: "rt", serverID: serverID, kind: .llamaCpp, name: "llama.cpp", binaryPath: "~/llama/llama-server", cliPath: "~/llama/llama-cli")) == nil)
        check(st.saveRuntime(AIRuntimeInstall(id: "rt2", serverID: serverID, kind: .llamaCpp, name: "копия", binaryPath: "~/llama/llama-server", cliPath: "~/llama/llama-cli")) != nil, "дубликат пути отвергается")
        check(st.addManualArtifact(path: "~/Models/x/q.gguf") == nil && st.addManualArtifact(path: "~/Models/x/q.gguf") != nil)
        check(st.addManualArtifact(path: "~/Models/x/q.bin") != nil && st.addManualArtifact(path: "rel.gguf") != nil)
        let art = st.registry.artifacts[0]
        check(st.saveConfig(AILaunchConfig(id: "fast", name: "быстрая", values: ["-ngl": "99", "-c": "8192"])) == nil)
        check(st.saveConfig(AILaunchConfig(id: "bad", name: "x", values: ["-zzz": "1"])) != nil, "неизвестный параметр")
        check(st.saveConfig(AILaunchConfig(id: "bad", name: "x", values: ["-ngl": "abc"])) != nil, "нечисловое значение")
        check(st.saveConfig(AILaunchConfig(id: "bad", name: "x", values: ["-ctk": "q99"])) != nil, "неизвестный тип кэша")
        check(st.saveConfig(AILaunchConfig(id: "slow", name: "экономная", values: ["-ngl": "0", "-t": "4"])) == nil)
        @MainActor func make(_ name: String, cfg: String, port: Int, host: String = "0.0.0.0") -> Result<AIInstance, AIRuntimeError> {
            st.createInstance(name: name, artifactID: art.id, configID: cfg, runtimeID: "rt", host: host, port: port, apiKeyFile: "~/.k")
        }
        guard case .success(let i1) = make("A", cfg: "fast", port: 9000) else { check(false, "первый экземпляр"); return }
        guard case .success(let i2) = make("B", cfg: "slow", port: 9001) else { check(false, "второй экземпляр той же модели"); return }
        check(i1.id != i2.id && i1.artifactID == i2.artifactID && st.instances(using: art.id).count == 2, "один файл — два экземпляра")
        check(make("C", cfg: "fast", port: 9000).isFailure, "тот же порт")
        check(make("C", cfg: "fast", port: 9000, host: "127.0.0.1").isFailure, "0.0.0.0 пересекается с любым адресом")
        check(!make("C", cfg: "fast", port: 9002, host: "127.0.0.1").isFailure)
        check(make("D", cfg: "nope", port: 9005).isFailure && make("", cfg: "fast", port: 9006).isFailure)
        check(st.nextFreePort(from: 9000, host: "0.0.0.0") == 9003)
        check(st.registry.endpoints.filter { $0.instanceID != nil }.count == 3 && st.endpoint(i1.endpointID)?.baseURL == "http://192.168.0.10:9000/v1", "адрес для 0.0.0.0 — адрес сервера")
        check(st.removeArtifact(art.id) != nil && st.removeConfig("fast") != nil && st.removeRuntime("rt") != nil, "используемое не удаляется")
        check(st.removeEndpoint(i1.endpointID) != nil, "endpoint экземпляра удаляется вместе с ним")
        let ext = AIEndpoint(id: "ext", name: "удалённый", serverID: nil, kind: .openAICompatible, baseURL: "https://api.example.com/v1", access: .direct, keyAccount: "ai.endpoint.ext")
        check(st.saveEndpoint(ext) == nil && st.removeEndpoint("ext") == nil, "внешний endpoint без экземпляра")
        check(st.saveEndpoint(AIEndpoint(id: "x", name: "x", serverID: nil, kind: .openAICompatible, baseURL: "ftp://a")) != nil && st.saveEndpoint(AIEndpoint(id: "x", name: "x", serverID: nil, kind: .openAICompatible, baseURL: "not a url")) != nil)
        // Изменение экземпляра: порт, конфликт, перенос на другой порт.
        var moved = i2; moved.port = 9000
        check(st.updateInstance(moved) != nil)
        moved.port = 9010
        check(st.updateInstance(moved) == nil && st.endpoint(i2.endpointID)?.baseURL.hasSuffix(":9010/v1") == true)
        st.removeInstance(i1.id)
        check(st.instance(i1.id) == nil && st.endpoint(i1.endpointID) == nil)
        let reload = AIStudioStore(serverID: serverID, serverHost: "192.168.0.10", storeURL: dir.appendingPathComponent("r.json"))
        check(reload.registry == st.registry, "после перезапуска всё на месте")
    }

    await test("llama.cpp runtime: параметры берутся из конфигурации, не из карточки модели; нет -t, пока не задан") {
        let rt = LlamaCppRuntime()
        check(rt.capabilities.streaming && rt.capabilities.loadedModelInfo && rt.kind == .llamaCpp && AIRuntimes.implemented.count == 1)
        let install = AIRuntimeInstall(id: "rt", serverID: serverID, kind: .llamaCpp, name: "l", binaryPath: "/opt/llama/llama-server", cliPath: "/opt/llama/llama-cli")
        let art = AIModelArtifact(serverID: serverID, path: "/data/models/Q 4.gguf")
        let inst = AIInstance(id: "i-1", name: "x", serverID: serverID, artifactID: art.id, configID: "c", runtimeID: "rt", host: "127.0.0.1", port: 8123, apiKeyFile: "/etc/k")
        let c1 = AILaunchConfig(id: "c", name: "c", values: rt.defaultValues())
        let s1 = try rt.launchSpec(instance: inst, artifact: art, config: c1, install: install)
        check(s1.arguments.contains("--metrics"), "в новой конфигурации метрики включены по умолчанию")
        var legacy = c1; legacy.values.removeValue(forKey: "--metrics")
        let sLegacy = try rt.launchSpec(instance: inst, artifact: art, config: legacy, install: install)
        check(sLegacy.arguments.contains("--metrics"), "метрики включены и в прежних конфигурациях без ключа")
        var off = c1; off.values["--metrics"] = "off"
        try check(!rt.launchSpec(instance: inst, artifact: art, config: off, install: install).arguments.contains("--metrics"), "явное «off» отключает метрики")
        var dup = c1; dup.extraArgs = ["--metrics"]
        try check(try rt.launchSpec(instance: inst, artifact: art, config: dup, install: install).arguments.filter { $0 == "--metrics" }.count == 1, "ключ не дублируется")
        var badFlag = c1; badFlag.values["--metrics"] = "yes"
        check(throwsError { _ = try rt.launchSpec(instance: inst, artifact: art, config: badFlag, install: install) })
        check(!s1.arguments.contains("-t") && s1.arguments.contains("-ngl") && s1.arguments.first == "-m" && s1.arguments.contains("/data/models/Q 4.gguf"))
        check(s1.arguments.contains("--api-key-file") && !s1.arguments.contains("--api-key") && s1.executable == "/opt/llama/llama-server" && s1.workingDirectory == "/data/models")
        var c2 = c1; c2.values["-t"] = "12"; c2.values["-tb"] = "16"; c2.values["-ngl"] = "33"; c2.extraArgs = ["--flash-attn", "on"]
        let s2 = try rt.launchSpec(instance: inst, artifact: art, config: c2, install: install)
        check(s2.arguments.joined(separator: " ").contains("-ngl 33") && s2.arguments.contains("-t") && s2.arguments.contains("-tb") && s2.arguments.suffix(3) == ["--flash-attn", "on", "--metrics"])
        var bad = c1; bad.values["-ngl"] = "5000"
        check(throwsError { _ = try rt.launchSpec(instance: inst, artifact: art, config: bad, install: install) })
        bad = c1; bad.extraArgs = ["--api-key", "x"]
        check(throwsError { _ = try rt.launchSpec(instance: inst, artifact: art, config: bad, install: install) }, "ключ в аргументах запрещён")
        bad = c1; bad.extraArgs = ["--port", "1"]
        check(throwsError { _ = try rt.launchSpec(instance: inst, artifact: art, config: bad, install: install) }, "управляемые флаги нельзя переопределять")
        var inst2 = inst; inst2.host = "1.2.3.4; rm -rf /"
        check(throwsError { _ = try rt.launchSpec(instance: inst2, artifact: art, config: c1, install: install) })
        check(rt.discoverScript(extraDirectories: ["~/x y", "relative", "/a'b"]).contains("llama-server") && !rt.discoverScript(extraDirectories: ["relative"]).contains("relative"))
        check(rt.parseDiscovery("@@begin\nFOUND|/usr/bin/llama-server\nFOUND|/usr/bin/llama-server\nFOUND|~/b/llama-server\nnoise\n@@end") == ["/usr/bin/llama-server", "~/b/llama-server"])
        check(rt.parameters.map(\.flag) == ["-ngl", "-c", "-b", "-ub", "-t", "-tb", "-ctk", "-ctv", "--metrics"])
    }

    await test("GGUF: архитектура, имя, квантование, контекст читаются из файла; ошибки — явные") {
        let m = try GGUFParser.parse(GGUFBuilder.model())
        check(m.architecture == "gpt-oss" && m.displayName == "Тестовая модель" && m.quantization == "MXFP4" && m.contextLength == 131072 && m.sizeLabel == "20B" && m.blockCount == 24 && m.fileTypeCode == 38, "\(m)")
        let q = try GGUFParser.parse(GGUFBuilder.model(arch: "llama", fileType: 15, ctx: 8192))
        check(q.quantization == "Q4_K_M" && q.contextLength == 8192)
        let nofile = try GGUFParser.parse(GGUFBuilder.model(fileType: nil, size: nil))
        check(nofile.quantization == nil && nofile.sizeLabel == nil, "неизвестное не выдумывается")
        let unknown = try GGUFParser.parse(GGUFBuilder.model(fileType: 999))
        check(unknown.quantization == nil && unknown.fileTypeCode == 999)
        // Обрезанное после нужных ключей — годится; до архитектуры — ошибка.
        let full = GGUFBuilder.model(tokenizerItems: 1000)
        check((try? GGUFParser.parse(full.prefix(full.count - 500))) != nil, "токенизатор обрезан, остальное прочитано")
        check(throwsError { _ = try GGUFParser.parse(full.prefix(30)) })
        check(throwsError { _ = try GGUFParser.parse(Data("PK\u{3}\u{4}....".utf8)) } && throwsError { _ = try GGUFParser.parse(Data()) })
        check(throwsError { _ = try GGUFParser.parse(GGUFBuilder.file(version: 1, kvs: [])) })
        check(throwsError { _ = try GGUFParser.parse(GGUFBuilder.file(kvs: [GGUFBuilder.kvString("general.name", "x")])) }, "нет архитектуры")
        check(throwsError { _ = try GGUFParser.parse(GGUFBuilder.file(kvs: [], count: 5_000_000)) }, "абсурдное число ключей")
        var evil = GGUFBuilder.file(kvs: [])
        evil.append(GGUFBuilder.u64(1 << 60))  // длина ключа
        check(throwsError { _ = try GGUFParser.parse(evil) }, "огромная длина строки не вызывает аварии")
        var bytes = [UInt8](GGUFBuilder.model()); for i in stride(from: 24, to: min(bytes.count, 200), by: 7) { bytes[i] = 0xFF }
        _ = try? GGUFParser.parse(Data(bytes))   // мусор не должен приводить к аварии
    }

    await test("Каталог: обнаружение файлов на «сервере», метаданные, ошибки чтения, пустые и отсутствующие каталоги") {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aicat-\(UUID().uuidString.prefix(8))")
        let fm = FileManager.default
        for d in ["models/a", "models/b c", "models/empty", "other"] { try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true) }
        try GGUFBuilder.model(arch: "llama", name: "Llama X", fileType: 15, ctx: 4096).write(to: root.appendingPathComponent("models/a/llama-x-q4.gguf"))
        try GGUFBuilder.model().write(to: root.appendingPathComponent("models/b c/gpt oss.GGUF"))
        try Data("это не модель".utf8).write(to: root.appendingPathComponent("models/a/broken.gguf"))
        try Data("txt".utf8).write(to: root.appendingPathComponent("models/a/readme.txt"))
        try GGUFBuilder.model().write(to: root.appendingPathComponent("other/third.gguf"))
        let runner = AdminRunner(executor: LocalShellExecutor(env: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": root.path]))
        let res = try await AIModelCatalog.scan(roots: [root.appendingPathComponent("models").path, root.appendingPathComponent("nonexistent").path], serverID: serverID, runner: runner)
        check(res.artifacts.count == 3, "найдено \(res.artifacts.map(\.path))")
        check(res.rootProblems.count == 1 && res.rootProblems[0].contains("nonexistent"), "\(res.rootProblems)")
        let llama = res.artifacts.first { $0.fileName == "llama-x-q4.gguf" }
        check(llama?.metadata?.quantization == "Q4_K_M" && llama?.metadata?.architecture == "llama" && llama?.metadataError == nil && (llama?.sizeBytes ?? 0) > 0 && llama?.modifiedAt != nil, "\(String(describing: llama))")
        let gptoss = res.artifacts.first { $0.fileName == "gpt oss.GGUF" }
        check(gptoss?.metadata?.quantization == "MXFP4" && gptoss?.path.contains("b c") == true, "пробелы в путях и расширение в верхнем регистре")
        let broken = res.artifacts.first { $0.fileName == "broken.gguf" }
        check(broken?.metadata == nil && broken?.metadataError?.isEmpty == false, "ошибка метаданных показана, файл остаётся в каталоге")
        check(!res.truncated && res.skipped == 0)
        // Ограничение числа файлов.
        let small = try await runner.run(AIModelCatalog.scanScript(roots: [root.path], maxFiles: 2), timeout: 30)
        check(AIModelCatalog.parseScan(small.stdout, serverID: serverID)?.truncated == true)
        // Объединение с реестром.
        let dir = root.appendingPathComponent("reg"); try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let st = AIStudioStore(serverID: serverID, serverHost: "h", storeURL: dir.appendingPathComponent("r.json"))
        let manual = root.appendingPathComponent("elsewhere/manual.gguf").path
        _ = st.addManualArtifact(path: manual)
        st.mergeDiscovered(res.artifacts, scannedRoots: [root.appendingPathComponent("models").path])
        check(st.registry.artifacts.count == 4 && st.registry.artifacts.contains { $0.path == manual && $0.source == .manual && !$0.missing })
        try fm.removeItem(at: root.appendingPathComponent("models/a/broken.gguf"))
        let res2 = try await AIModelCatalog.scan(roots: [root.appendingPathComponent("models").path], serverID: serverID, runner: runner)
        st.mergeDiscovered(res2.artifacts, scannedRoots: [root.appendingPathComponent("models").path])
        check(st.registry.artifacts.first { $0.fileName == "broken.gguf" }?.missing == true, "исчезнувший файл помечается, а не удаляется")
        check(st.registry.artifacts.first { $0.path == manual }?.missing == false, "вручную добавленный вне просканированных каталогов не затрагивается")
        // Один файл вручную.
        let one = try await AIModelCatalog.inspect(path: root.appendingPathComponent("other/third.gguf").path, serverID: serverID, runner: runner)
        check(one.source == .manual && one.metadata?.architecture == "gpt-oss")
        do { _ = try await AIModelCatalog.inspect(path: root.appendingPathComponent("none.gguf").path, serverID: serverID, runner: runner); check(false) } catch { check(true) }
        try? fm.removeItem(at: root)
    }
}

extension Result { var isFailure: Bool { if case .failure = self { return true }; return false } }

@MainActor
enum AIStudioStoreHolder {
    /// Описание запуска для готового реестра (через временный файл реестра).
    static func spec(_ reg: AIStudioRegistry, serverID: UUID, host: String, dir: URL, instance: String) throws -> AILaunchSpec {
        let url = dir.appendingPathComponent("holder-\(UUID().uuidString.prefix(6)).json")
        try JSONFileStore<AIStudioRegistry>(url: url).save(reg)
        return try AIStudioStore(serverID: serverID, serverHost: host, storeURL: url).launchSpec(for: instance)
    }
}
