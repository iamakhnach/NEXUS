import Foundation

// Мини-харнесс: каждая проверка печатает результат, итоговый код выхода ≠ 0 при ошибках.

@MainActor var failures = 0
@MainActor var total = 0
@MainActor var currentName = ""

@MainActor
func check(_ condition: @autoclosure () throws -> Bool, _ message: String = "", line: Int = #line) rethrows {
    total += 1
    if !(try condition()) {
        failures += 1
        print("  ✗ [\(currentName)] строка \(line) \(message)")
    }
}

@MainActor
func checkA(_ condition: @autoclosure () async -> Bool, _ message: String = "", line: Int = #line) async {
    let ok = await condition()
    check(ok, message, line: line)
}

func throwsError(_ body: () throws -> Void) -> Bool {
    do { try body(); return false } catch { return true }
}

@MainActor
func test(_ name: String, _ body: @MainActor () async throws -> Void) async {
    currentName = name
    let before = failures
    do { try await body() } catch {
        failures += 1
        total += 1
        print("  ✗ [\(name)] исключение: \(error)")
    }
    print(failures == before ? "✓ \(name)" : "✗ \(name)")
}

func tempURL(_ name: String = UUID().uuidString) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("nexus-checks-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

/// Ждёт выполнения условия.
@MainActor
func waitUntil(_ seconds: Double, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return condition()
}
