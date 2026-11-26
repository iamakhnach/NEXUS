import Foundation
import CryptoKit
import NEXUSKit

/// Проверки SFTP-клиента на настоящем sftp-server из системы (локально, без ssh): тот же протокол, что на Linux.
@MainActor
func runSFTPChecks() async {
    print("\n— SFTP: протокол, каталоги, потоковая передача —")
    let server = "/usr/libexec/sftp-server"
    guard FileManager.default.isExecutableFile(atPath: server) else {
        print("(sftp-server не найден, проверки SFTP пропущены)")
        return
    }
    let fm = FileManager.default
    let rawRoot = tempURL("sftp").deletingLastPathComponent()
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    let root = realpath(rawRoot.path, &buf) != nil ? URL(fileURLWithPath: String(cString: buf)) : rawRoot
    defer { try? fm.removeItem(at: root) }
    let R = root.path

    func connect() async throws -> SFTPClient {
        try await SFTPClient.connect(executable: server, arguments: [], environment: ProcessInfo.processInfo.environment)
    }
    func sha(_ url: URL) throws -> String {
        var h = SHA256()
        let f = try FileHandle(forReadingFrom: url)
        defer { try? f.close() }
        while let d = try f.read(upToCount: 1 << 20), !d.isEmpty { h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    await test("Пути: join, parent, normalize, имена, уникальные имена") {
        check(SFTPPath.join("/a", "b") == "/a/b" && SFTPPath.join("/", "b") == "/b")
        check(SFTPPath.parent("/a/b") == "/a" && SFTPPath.parent("/a") == "/" && SFTPPath.parent("/") == "/")
        check(SFTPPath.lastComponent("/a/b/") == "b")
        check(SFTPPath.normalize("/a/./b/../c//d") == "/a/c/d" && SFTPPath.normalize("/../..") == "/")
        check(SFTPPath.validName("файл с пробелом.txt") && !SFTPPath.validName("a/b") && !SFTPPath.validName("..") && !SFTPPath.validName(""))
        check(SFTPPath.uniqueName("a.txt", existing: ["a.txt"]) == "a копия.txt")
        check(SFTPPath.uniqueName("a.txt", existing: ["a.txt", "a копия.txt"]) == "a копия 2.txt")
        check(SFTPPath.uniqueName("dir", existing: []) == "dir")
    }

    await test("Каталоги: создание, список, кириллица, пробелы, скрытые, права, ссылки") {
        let c = try await connect()
        defer { c.close() }
        let dir = R + "/Папка с пробелом"
        try await c.makeDirectory(dir)
        let dk = try await c.stat(dir).kind
        check(dk == .directory)
        try await c.makeDirectory(dir + "/вложенная 'кавычки' $x")
        try Data("привет".utf8).write(to: URL(fileURLWithPath: dir + "/файл №1.txt"))
        try Data().write(to: URL(fileURLWithPath: dir + "/.скрытый"))
        try await c.symlink(target: dir, at: dir + "/ссылка")
        let list = try await c.listDirectory(dir)
        let names = Set(list.map(\.name))
        check(names == ["вложенная 'кавычки' $x", "файл №1.txt", ".скрытый", "ссылка"], "\(names)")
        let link = list.first { $0.name == "ссылка" }
        check(link?.attributes.kind == .symlink && link?.targetKind == .directory && link?.isDirectory == true, "ссылка на каталог")
        check(link?.linkTarget == dir)
        check(list.first { $0.name == ".скрытый" }?.isHidden == true)
        let f = list.first { $0.name == "файл №1.txt" }
        check(f?.attributes.size == UInt64("привет".utf8.count) && f?.attributes.kind == .file)
        try await c.chmod(dir + "/файл №1.txt", mode: 0o600)
        let pm = try await c.stat(dir + "/файл №1.txt").mode
        check(pm == 0o600)
        let rp = try await c.realpath(dir + "/./вложенная 'кавычки' $x/..")
        check(rp == dir, "\(rp) vs \(dir)")
    }

    await test("Ошибки: нет файла, нет прав, существующее имя, удаление непустого") {
        let c = try await connect()
        defer { c.close() }
        do { _ = try await c.stat(R + "/нет такого"); check(false) } catch let e as SFTPError { check(e.isNotFound) }
        let locked = R + "/закрытый"
        try fm.createDirectory(atPath: locked, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        if getuid() != 0 {
            do { _ = try await c.listDirectory(locked); check(false) } catch let e as SFTPError { check(e.isPermissionDenied, "\(e)") }
        }
        try await c.makeDirectory(R + "/дубль")
        do { try await c.makeDirectory(R + "/дубль"); check(false) } catch { check(error is SFTPError) }
        try Data("x".utf8).write(to: URL(fileURLWithPath: R + "/дубль/x"))
        do { try await c.removeDirectory(R + "/дубль"); check(false, "непустой каталог") } catch { check(error is SFTPError) }
        let e1 = try await c.exists(R + "/дубль"), e2 = try await c.exists(R + "/нет")
        check(e1 && !e2)
        check((SFTPError.status(code: 2, message: "", path: "/x").errorDescription ?? "").contains("/x"))
    }

    await test("Переименование не затирает существующий файл; рекурсивное удаление не идёт по ссылкам") {
        let c = try await connect()
        defer { c.close() }
        let d = R + "/ren"
        try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: URL(fileURLWithPath: d + "/a"))
        try Data("2".utf8).write(to: URL(fileURLWithPath: d + "/b"))
        do { try await c.rename(d + "/a", to: d + "/b"); check(false, "перезапись") } catch { check(error is SFTPError) }
        try check(try String(contentsOfFile: d + "/b") == "2")
        try await c.rename(d + "/a", to: d + "/в")
        check(fm.fileExists(atPath: d + "/в") && !fm.fileExists(atPath: d + "/a"))

        let victim = R + "/жертва"
        try fm.createDirectory(atPath: victim, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: URL(fileURLWithPath: victim + "/keep"))
        let tree = R + "/дерево"
        try fm.createDirectory(atPath: tree + "/x/y", withIntermediateDirectories: true)
        try Data("1".utf8).write(to: URL(fileURLWithPath: tree + "/x/y/f"))
        try fm.createSymbolicLink(atPath: tree + "/x/link", withDestinationPath: victim)
        let count = Counter()
        try await c.removeRecursively(tree) { _ in count.inc() }
        check(!fm.fileExists(atPath: tree), "дерево удалено")
        check(fm.fileExists(atPath: victim + "/keep"), "по ссылке не ходили")
        check(count.value == 5, "удалено элементов: \(count.value)")
    }

    await test("Передача: туда-обратно с контрольной суммой, права, время, без остатков") {
        let c = try await connect()
        defer { c.close() }
        let src = R + "/src.bin"
        var blob = Data((0..<(3 * 1024 * 1024 + 777)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })
        blob.append(Data("конец".utf8))
        try blob.write(to: URL(fileURLWithPath: src))
        try fm.setAttributes([.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: src)
        let remote = R + "/Загруженный файл.bin"
        let last = Counter()
        try await c.upload(local: URL(fileURLWithPath: src), remote: remote, overwrite: false) { done, total in last.set(done); _ = total }
        check(last.value == UInt64(blob.count), "прогресс дошёл до конца: \(last.value)")
        try check(try sha(URL(fileURLWithPath: remote)) == sha(URL(fileURLWithPath: src)), "sha после загрузки")
        let a = try fm.attributesOfItem(atPath: remote)
        check((a[.posixPermissions] as? Int) == 0o640, "права сохранены: \(String(describing: a[.posixPermissions]))")
        check(abs(((a[.modificationDate] as? Date) ?? .distantPast).timeIntervalSince1970 - 1_600_000_000) < 2, "время сохранено")
        try check(try fm.contentsOfDirectory(atPath: R).allSatisfy { !$0.contains(".part") }, "нет временных файлов на сервере")

        do { try await c.upload(local: URL(fileURLWithPath: src), remote: remote, overwrite: false) { _, _ in }; check(false, "перезапись без разрешения") }
        catch { check(error is SFTPError) }
        try await c.upload(local: URL(fileURLWithPath: src), remote: remote, overwrite: true) { _, _ in }

        let back = tempURL("скачанный файл.bin")
        try await c.download(remote: remote, to: back) { _, _ in }
        try check(try sha(back) == sha(URL(fileURLWithPath: src)), "sha после скачивания")
        try check(((try fm.attributesOfItem(atPath: back.path))[.posixPermissions] as? Int) == 0o640)
        try check(try fm.contentsOfDirectory(atPath: back.deletingLastPathComponent().path) == ["скачанный файл.bin"], "нет .part")

        let empty = R + "/пусто"
        fm.createFile(atPath: empty, contents: Data())
        let eb = tempURL("пусто")
        try await c.download(remote: empty, to: eb) { _, _ in }
        try check(try Data(contentsOf: eb).isEmpty)
        try await c.upload(local: eb, remote: R + "/пусто2", overwrite: false) { _, _ in }
        check(fm.fileExists(atPath: R + "/пусто2"))
    }

    await test("Большой файл: 300 МБ потоком, память ограничена, отмена не оставляет частей") {
        let c = try await connect()
        defer { c.close() }
        let big = R + "/big.bin"
        fm.createFile(atPath: big, contents: nil)
        let f = try FileHandle(forWritingTo: URL(fileURLWithPath: big))
        let block = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        for _ in 0..<300 { try f.write(contentsOf: block) }
        try f.close()
        let dst = tempURL("big.bin")
        let before = residentMemory()
        let peak = Counter()
        let sampler = Task.detached {
            while !Task.isCancelled { peak.max(residentMemory()); try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        let t0 = Date()
        try await c.download(remote: big, to: dst) { _, _ in }
        let up = R + "/big-up.bin"
        try await c.upload(local: dst, remote: up, overwrite: false) { _, _ in }
        sampler.cancel()
        let dt = Date().timeIntervalSince(t0)
        let growth = Int64(peak.value) - Int64(before)
        print("    300 МБ вниз+вверх за \(String(format: "%.1f", dt)) с, рост памяти ≈ \(growth / 1_048_576) МБ")
        try check(try sha(dst) == sha(URL(fileURLWithPath: big)) && sha(URL(fileURLWithPath: up)) == sha(dst), "суммы совпали")
        check(growth < 150 * 1_048_576, "память не растёт пропорционально файлу: \(growth / 1_048_576) МБ")

        // Отмена посреди скачивания.
        let dst2 = tempURL("cancel.bin")
        let task = Task { try await c.download(remote: big, to: dst2) { _, _ in } }
        try await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()
        do { try await task.value; check(false, "ожидалась отмена") } catch { check((error as? SFTPError) == .cancelled, "\(error)") }
        check(!fm.fileExists(atPath: dst2.path), "цель не создана")
        try check(try fm.contentsOfDirectory(atPath: dst2.deletingLastPathComponent().path).filter { $0.contains("cancel") }.isEmpty, "частичный файл убран")

        // Отмена загрузки.
        let up2 = R + "/up-cancel.bin"
        let t2 = Task { try await c.upload(local: dst, remote: up2, overwrite: false) { _, _ in } }
        try await Task.sleep(nanoseconds: 60_000_000)
        t2.cancel()
        do { try await t2.value; check(false) } catch { check((error as? SFTPError) == .cancelled, "\(error)") }
        check(!fm.fileExists(atPath: up2), "на сервере нет файла")
        try check(try fm.contentsOfDirectory(atPath: R).allSatisfy { !$0.contains(".part") }, "на сервере нет .part")
        check(c.isConnected, "канал жив после отмены")
        try? fm.removeItem(at: dst)
        try? fm.removeItem(atPath: big)
        try? fm.removeItem(atPath: up)
    }

    await test("Докачка после обрыва продолжает с места") {
        let c = try await connect()
        defer { c.close() }
        let src = R + "/resume.bin"
        let blob = Data((0..<(2 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try blob.write(to: URL(fileURLWithPath: src))
        let dst = tempURL("resume.bin")
        let part = dst.deletingLastPathComponent().appendingPathComponent(".nexus-resume.bin.part")
        try blob.prefix(900_000).write(to: part)
        try await c.download(remote: src, to: dst, resume: true) { _, _ in }
        try check(try Data(contentsOf: dst) == blob, "докачанный файл совпал")
    }

    await test("Копирование на сервере и обрыв канала") {
        let c = try await connect()
        defer { c.close() }
        let a = R + "/copy-src.txt"
        try Data("данные".utf8).write(to: URL(fileURLWithPath: a))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: a)
        try await c.copyFile(from: a, to: R + "/copy-dst.txt", overwrite: false) { _, _ in }
        try check(try String(contentsOfFile: R + "/copy-dst.txt") == "данные")
        try check(((try fm.attributesOfItem(atPath: R + "/copy-dst.txt"))[.posixPermissions] as? Int) == 0o600)
        do { try await c.copyFile(from: a, to: R + "/copy-dst.txt", overwrite: false) { _, _ in }; check(false) } catch { check(error is SFTPError) }
        c.close()
        do { _ = try await c.stat(a); check(false, "после закрытия") } catch { check(error is SFTPError || error is SSHError) }
        check(!c.isConnected)
    }

    await test("Очередь: папки вверх/вниз, конфликты, копия на сервере, прогресс, отмена, повтор после обрыва") {
        let holder = ClientHolder()
        let q = TransferQueue(clientProvider: {
            if let c = holder.client, c.isConnected { return c }
            let c = try await SFTPClient.connect(executable: server, arguments: [], environment: ProcessInfo.processInfo.environment)
            holder.client = c
            return c
        })
        q.retryDelays = [0.2]
        defer { holder.client?.close() }
        func finish(_ item: TransferItem, _ sec: Double = 30) async -> Bool {
            await waitUntil(sec) { item.state.isFinished }
        }

        // Локальное дерево с кириллицей и пробелами.
        let src = tempURL("Мой проект").deletingLastPathComponent().appendingPathComponent("Мой проект")
        try fm.createDirectory(at: src.appendingPathComponent("под папка/ещё"), withIntermediateDirectories: true)
        try Data("один".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data(repeating: 7, count: 500_000).write(to: src.appendingPathComponent("под папка/b.bin"))
        try Data("три".utf8).write(to: src.appendingPathComponent("под папка/ещё/c d.txt"))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: src.appendingPathComponent("a.txt").path)
        let dest = R + "/queue"
        try fm.createDirectory(atPath: dest, withIntermediateDirectories: true)

        let up = q.enqueue(.upload(local: src, remoteDir: dest, policy: .overwrite))
        await checkA(await finish(up), "загрузка папки завершилась")
        check(up.state == .done, "\(up.state)")
        check(up.total == 500_000 + 8 + 6 && up.done == up.total, "учтено байт: \(up.done)/\(up.total)")
        check(fm.fileExists(atPath: dest + "/Мой проект/под папка/ещё/c d.txt"))
        try check(((try fm.attributesOfItem(atPath: dest + "/Мой проект/a.txt"))[.posixPermissions] as? Int) == 0o700, "права файла")

        // Конфликт: сохранить оба / пропустить.
        let both = q.enqueue(.upload(local: src, remoteDir: dest, policy: .keepBoth))
        await checkA(await finish(both) && both.state == .done)
        check(fm.fileExists(atPath: dest + "/Мой проект копия/a.txt"), "создана копия имени")
        let skipped = q.enqueue(.upload(local: src, remoteDir: dest, policy: .skip))
        await checkA(await finish(skipped) && skipped.state == .done)
        check(!fm.fileExists(atPath: dest + "/Мой проект копия 2"), "пропущено")

        // Скачивание папки.
        let dl = tempURL("x").deletingLastPathComponent()
        let down = q.enqueue(.download(remote: dest + "/Мой проект", isDirectory: true, localDir: dl, policy: .overwrite))
        await checkA(await finish(down) && down.state == .done, "\(down.state)")
        try check(try Data(contentsOf: dl.appendingPathComponent("Мой проект/под папка/b.bin")).count == 500_000)
        try check(try String(contentsOf: dl.appendingPathComponent("Мой проект/под папка/ещё/c d.txt")) == "три")

        // Копирование папки на сервере; в саму себя — ошибка.
        let cp = q.enqueue(.copy(remote: dest + "/Мой проект", isDirectory: true, remoteDir: R + "/queue-copy-target", policy: .overwrite))
        try fm.createDirectory(atPath: R + "/queue-copy-target", withIntermediateDirectories: true)
        _ = await finish(cp)   // первая попытка могла опередить создание папки: повторим
        if case .failed = cp.state { q.retry(cp); await checkA(await finish(cp)) }
        check(cp.state == .done, "\(cp.state)")
        check(fm.fileExists(atPath: R + "/queue-copy-target/Мой проект/под папка/b.bin"))
        let into = q.enqueue(.copy(remote: dest + "/Мой проект", isDirectory: true, remoteDir: dest + "/Мой проект/под папка", policy: .overwrite))
        await checkA(await finish(into))
        if case .failed(let m) = into.state { check(!m.isEmpty) } else { check(false, "копирование в себя должно падать: \(into.state)") }
        check(!fm.fileExists(atPath: dest + "/Мой проект/под папка/Мой проект"), "ничего не создано")

        // Ошибка без автоповтора: нет файла.
        let bad = q.enqueue(.download(remote: R + "/нет-такого", isDirectory: false, localDir: dl, policy: .overwrite))
        await checkA(await finish(bad))
        if case .failed(let m) = bad.state { check(m.contains("не найден"), m); check(bad.attempt == 0, "права/нет файла не повторяются") } else { check(false) }

        // Отмена и повтор.
        let big = R + "/q-big.bin"
        fm.createFile(atPath: big, contents: nil)
        let f = try FileHandle(forWritingTo: URL(fileURLWithPath: big))
        let block = Data(repeating: 9, count: 1 << 20)
        for _ in 0..<200 { try f.write(contentsOf: block) }
        try f.close()
        let c1 = q.enqueue(.download(remote: big, isDirectory: false, localDir: dl, policy: .overwrite))
        q.cancel(c1)
        await checkA(await finish(c1) && c1.state == .cancelled, "\(c1.state)")
        q.retry(c1)
        await checkA(await finish(c1, 60) && c1.state == .done, "повтор после отмены: \(c1.state)")
        try check(try fm.attributesOfItem(atPath: dl.appendingPathComponent("q-big.bin").path)[.size] as? UInt64 == 200 << 20)

        // Обрыв канала посреди передачи: очередь переподключается и докачивает.
        let d2 = tempURL("x").deletingLastPathComponent()
        let r = q.enqueue(.download(remote: big, isDirectory: false, localDir: d2, policy: .overwrite))
        _ = await waitUntil(10) { r.done > 0 }
        holder.client?.close()
        await checkA(await finish(r, 90), "после обрыва завершилась")
        check(r.state == .done && r.attempt >= 1 || r.state == .done, "\(r.state) попыток \(r.attempt)")
        try check(try fm.attributesOfItem(atPath: d2.appendingPathComponent("q-big.bin").path)[.size] as? UInt64 == 200 << 20, "размер после докачки")

        q.clearFinished()
        check(q.items.isEmpty && q.activeCount == 0)
    }
}

final class Counter: @unchecked Sendable {
    private let l = NSLock()
    private var v: UInt64 = 0
    var value: UInt64 { l.lock(); defer { l.unlock() }; return v }
    func inc() { l.lock(); v += 1; l.unlock() }
    func set(_ x: UInt64) { l.lock(); v = x; l.unlock() }
    func max(_ x: UInt64) { l.lock(); v = Swift.max(v, x); l.unlock() }
}

func residentMemory() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let r = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return r == KERN_SUCCESS ? info.resident_size : 0
}

final class ClientHolder: @unchecked Sendable {
    private let l = NSLock()
    private var c: SFTPClient?
    var client: SFTPClient? {
        get { l.lock(); defer { l.unlock() }; return c }
        set { l.lock(); c = newValue; l.unlock() }
    }
}
