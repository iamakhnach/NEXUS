import Foundation

private func startTransfer(_ id: Int, _ method: String, local: String, remote: String, overwrite: Bool = false) -> Int {
    let upload = method == "sftp.upload"
    let fd = open(local, upload ? O_RDONLY : (O_WRONLY | O_CREAT | O_TRUNC), 0o600)
    let size = upload ? ((try? FileManager.default.attributesOfItem(atPath: local))?[.size] as? Int ?? 0) : 0
    return call(method, ["id": id, "fd": Int(fd), "remote": remote, "size": size, "overwrite": overwrite])["transfer"] as? Int ?? -1
}

/// Ждёт конца передачи; nil — успех.
private func finish(_ transfer: Int) -> String? {
    let end = Date().addingTimeInterval(60)
    while Date() < end {
        let p = call("transfer.progress", ["transfer": transfer])
        if p["finished"] as? Bool == true { return p["error"] as? String }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return "не закончилась за 60 с"
}

func runSFTPChecks() {
    print("SFTP")
    let fm = FileManager.default
    let dir = work + "/sftp"
    try! fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let small = dir + "/small", big = dir + "/big", target = dir + "/target"
    let smallData = Data("новое содержимое\n".utf8)
    let bigData = Data((0..<(24 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    fm.createFile(atPath: small, contents: smallData)
    fm.createFile(atPath: big, contents: bigData)
    func contents(_ p: String) -> Data { fm.contents(atPath: p) ?? Data() }
    func leftovers() -> [String] { ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix(".nexus-upload-") } }
    func reset() { try? fm.removeItem(atPath: target); fm.createFile(atPath: target, contents: Data("старое".utf8), attributes: [.posixPermissions: 0o751]) }

    let id = session()
    check("загрузка нового файла", finish(startTransfer(id, "sftp.upload", local: small, remote: dir + "/new")) == nil && contents(dir + "/new") == smallData)

    reset()
    let refused = finish(startTransfer(id, "sftp.upload", local: small, remote: target))
    check("без разрешения существующий файл не меняется", refused != nil && contents(target) == Data("старое".utf8), "\(refused ?? "nil")")

    let replaced = finish(startTransfer(id, "sftp.upload", local: small, remote: target, overwrite: true))
    check("замена с разрешением", replaced == nil && contents(target) == smallData, "\(replaced ?? "nil")")
    check("права заменённого файла сохранены", (try? fm.attributesOfItem(atPath: target))?[.posixPermissions] as? Int == 0o751)

    reset()
    let link = dir + "/link"
    try! fm.createSymbolicLink(atPath: link, withDestinationPath: target)
    let viaLink = finish(startTransfer(id, "sftp.upload", local: small, remote: link, overwrite: true))
    check("замена по ссылке не уничтожает ссылку", viaLink == nil && contents(target) == smallData && (try? fm.destinationOfSymbolicLink(atPath: link)) != nil, "\(viaLink ?? "nil")")

    reset()
    let cancelled = startTransfer(id, "sftp.upload", local: big, remote: target, overwrite: true)
    Thread.sleep(forTimeInterval: 0.05)
    _ = call("transfer.cancel", ["transfer": cancelled])
    let why = finish(cancelled)
    check("отмена оставляет прежний файл", why == "cancelled" && contents(target) == Data("старое".utf8) && leftovers().isEmpty, "\(why ?? "успела завершиться") \(leftovers())")

    let many = (0..<4).map { startTransfer(id, "sftp.upload", local: big, remote: dir + "/copy\($0)") }
    var listed = 0
    for _ in 0..<10 where !raw("sftp.list", ["id": id, "path": dir]).isEmpty { listed += 1 }
    let results = many.map(finish)
    check("четыре загрузки и список каталога одновременно", results.allSatisfy { $0 == nil } && listed == 10 && (0..<4).allSatisfy { contents(dir + "/copy\($0)") == bigData }, "\(results)")

    let down = finish(startTransfer(id, "sftp.download", local: dir + "/back", remote: dir + "/copy0"))
    check("скачивание совпадает", down == nil && contents(dir + "/back") == bigData, "\(down ?? "nil")")

    reset()
    let lost = startTransfer(id, "sftp.upload", local: big, remote: target, overwrite: true)
    Thread.sleep(forTimeInterval: 0.05)
    _ = call("ssh.close", ["id": id])
    let cut = finish(lost)
    check("разрыв соединения оставляет прежний файл", cut != nil && contents(target) == Data("старое".utf8), "\(cut ?? "успела завершиться")")
}
