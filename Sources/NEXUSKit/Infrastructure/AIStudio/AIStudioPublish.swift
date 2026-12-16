import Foundation

/// Копия настроек AI Studio на сервере: настольное приложение кладёт её туда, мобильное читает.
/// В копии только описание моделей и запуска (пути, порты, параметры, имя файла ключа); API-подключения не выкладываются.
public enum AIStudioPublish {
    static let directory = "~/.local/share/nexus-ai/registry"

    public static func payload(_ registry: AIStudioRegistry) throws -> Data {
        var r = registry
        r.endpoints = []
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(r)
    }

    /// Свой файл на каждый профиль сервера. Без изменений файл не переписывается (время правки = время изменения настроек);
    /// профиль без экземпляров файл не заводит, но очищает уже заведённый.
    public static func writeScript(_ data: Data, serverID: UUID, hasInstances: Bool) -> String {
        """
        umask 077
        D=\(RemotePath.shell(directory))
        F="$D/\(serverID.uuidString.lowercased()).json"
        \(hasInstances ? "" : "[ -f \"$F\" ] || exit 0")
        mkdir -p "$D" || exit 3
        T="$F.tmp.$$"
        printf %s '\(data.base64EncodedString())' | base64 -d > "$T" || { rm -f "$T"; exit 4; }
        if cmp -s "$T" "$F"; then rm -f "$T"; else mv -f "$T" "$F"; fi

        """
    }

    /// Самая свежая копия, в которой есть модели (если таких нет — самая свежая): строка «MTIME|секунды», затем JSON.
    public static func readScript() -> String {
        """
        D=\(RemotePath.shell(directory))
        F=$(ls -t "$D"/*.json 2>/dev/null | while IFS= read -r f; do grep -q '"instances":\\[{' "$f" && { printf '%s\\n' "$f"; break; }; done)
        [ -n "$F" ] || F=$(ls -t "$D"/*.json 2>/dev/null | head -n 1)
        [ -n "$F" ] || { echo NONE; exit 0; }
        echo "MTIME|$(stat -c %Y "$F" 2>/dev/null || stat -f %m "$F")"
        cat "$F"

        """
    }
}
