import Foundation

/// Скрипты управления llama-server на сервере. Все команды заранее определены: из пользовательского ввода в них попадают
/// только проверенные значения профиля, и каждое экранируется. Секреты не передаются: ключ API читается самим сервером
/// из защищённого файла (`--api-key-file`, `curl -H @-`), приложение его не видит.
public enum AIScripts {
    // MARK: Общая часть

    static func q(_ s: String) -> String { ShellQuote.quote(s) }

    /// Переменные профиля и функции проверки процесса. Процесс считается «нашим», только если совпадают PID,
    /// время старта, исполняемый файл, порт и владелец (защита от переиспользованного PID и посторонних процессов).
    static func prelude(_ p: AIModelProfile) -> String {
        """
        LC_ALL=C; export LC_ALL
        S=\(RemotePath.shell(p.stateDir))
        BIN=\(RemotePath.shell(p.binaryPath))
        MODELDIR=\(RemotePath.shell(p.modelDir))
        MODEL=\(RemotePath.shell(p.modelPath))
        KEYFILE=\(RemotePath.shell(p.apiKeyFile))
        HOST=\(q(p.host)); PROBE=\(q(p.probeHost)); PORT=\(p.port)
        BASE="http://$PROBE:$PORT"
        LOG="$S/server.log"
        norm() { sed 's/  */ /g;s/^ //;s/ $//'; }
        pstart() { ps -ww -p "$1" -o lstart= 2>/dev/null | norm; }
        pargs() { ps -ww -p "$1" -o args= 2>/dev/null; }
        ident_ok() {
          [ -n "$1" ] && [ -n "$2" ] || return 1
          kill -0 "$1" 2>/dev/null || return 1
          [ "$(pstart "$1")" = "$2" ] || return 1
          _a=$(pargs "$1")
          case "$_a" in "$BIN "*) ;; *) return 1;; esac
          case "$_a" in *" --port $PORT "*|*" --port $PORT") ;; *) return 1;; esac
          [ "$(ps -p "$1" -o uid= 2>/dev/null | tr -d ' ')" = "$(id -u)" ] || return 1
          return 0
        }
        read_state() { REC=$(cat "$S/pid" 2>/dev/null); PID=${REC%%|*}; PST=${REC#*|}; [ "$REC" = "$PID" ] && PST=""; return 0; }
        find_ext() {
          ps -ww -u "$(id -u)" -o pid=,args= 2>/dev/null | while read -r _p _a; do
            case "$_a" in "$BIN "*) case "$_a" in *" --port $PORT "*|*" --port $PORT") echo "$_p"; break;; esac;; esac
          done
        }
        port_in_use() {
          if command -v ss >/dev/null 2>&1; then ss -H -ltn "sport = :$PORT" 2>/dev/null | grep -q .
          elif command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1
          else curl -s -m 2 -o /dev/null "$BASE/" 2>/dev/null; [ $? -ne 7 ]; fi
        }
        port_holder() {
          if command -v ss >/dev/null 2>&1; then ss -H -ltnp "sport = :$PORT" 2>/dev/null | head -n 1 | sed 's/^.*users:/users:/'
          elif command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | sed -n '2p' | cut -c1-60; fi
        }
        KEYHDR() { printf 'Authorization: Bearer %s\\n' "$(cat "$KEYFILE" 2>/dev/null)"; }

        """
    }

    // MARK: Проверки перед запуском

    /// Строки «CHECK|ключ|ok|warn|fail|подробность». Ничего не меняет на сервере, кроме создания каталога состояния.
    public static func preflight(_ p: AIModelProfile) -> String {
        prelude(p) + """

        echo "@@begin"
        if [ -f "$BIN" ] && [ -x "$BIN" ]; then echo "CHECK|binary|ok|"; elif [ -e "$BIN" ]; then echo "CHECK|binary|fail|notexec"; else echo "CHECK|binary|fail|missing"; fi
        if [ -f "$MODEL" ] && [ -r "$MODEL" ]; then echo "CHECK|model|ok|$(wc -c < "$MODEL" | tr -d ' ')"; elif [ -e "$MODEL" ]; then echo "CHECK|model|fail|unreadable"; else echo "CHECK|model|fail|missing"; fi
        if [ -d "$MODELDIR" ]; then echo "CHECK|modeldir|ok|"; else echo "CHECK|modeldir|fail|missing"; fi
        if [ -f "$KEYFILE" ] && [ -r "$KEYFILE" ]; then
          if [ -s "$KEYFILE" ]; then
            _m=$(stat -c %a "$KEYFILE" 2>/dev/null || stat -f %Lp "$KEYFILE" 2>/dev/null)
            case "$_m" in *[0-7][0-7]) case "${_m#"${_m%??}"}" in 00) echo "CHECK|apikey|ok|";; *) echo "CHECK|apikey|warn|perms:$_m";; esac;; *) echo "CHECK|apikey|ok|";; esac
          else echo "CHECK|apikey|fail|empty"; fi
        elif [ -e "$KEYFILE" ]; then echo "CHECK|apikey|fail|unreadable"; else echo "CHECK|apikey|fail|missing"; fi
        if mkdir -p "$S" 2>/dev/null && [ -w "$S" ]; then echo "CHECK|statedir|ok|"; else echo "CHECK|statedir|fail|"; fi
        read_state
        if [ -n "$PID" ] && ident_ok "$PID" "$PST"; then echo "CHECK|instance|fail|running:$PID"
        else
          _e=$(find_ext | head -n 1)
          if [ -n "$_e" ]; then echo "CHECK|instance|fail|external:$_e"; else echo "CHECK|instance|ok|"; fi
        fi
        if port_in_use; then echo "CHECK|port|fail|$(port_holder | tr '|' ' ')"; else echo "CHECK|port|ok|"; fi
        if command -v nvidia-smi >/dev/null 2>&1; then
          _g=$(nvidia-smi -L 2>&1 </dev/null); _rc=$?
          if [ $_rc -eq 0 ] && [ -n "$_g" ]; then echo "CHECK|gpu|ok|$(printf '%s' "$_g" | head -n 1 | cut -c1-120)"; else echo "CHECK|gpu|fail|$(printf '%s' "$_g" | head -n 1 | cut -c1-120)"; fi
        else echo "CHECK|gpu|fail|nocmd"; fi
        echo "@@end"

        """
    }

    // MARK: Запуск, остановка

    /// Выражения аргументов для `set --`: пути раскрываются оболочкой сервера, остальное — в одинарных кавычках.
    public static func argumentExpressions(_ p: AIModelProfile) -> [String] {
        let paths: Set<Int> = [1, 13]   // позиции -m <путь> и --api-key-file <путь> заданы порядком в AIModelProfile.arguments()
        var out: [String] = []
        let a = p.arguments()
        let keyIndex = a.firstIndex(of: "--api-key-file").map { $0 + 1 }
        for (i, v) in a.enumerated() {
            if i == 1 || i == keyIndex { out.append(RemotePath.shell(v)) } else { out.append(q(v)) }
        }
        _ = paths
        return out
    }

    /// Запуск в отдельной сессии: закрытие окна приложения или SSH-сеанса модель не останавливает.
    /// Коды выхода: 4 — занят замок, 5 — уже запущена, 6 — порт занят, 7 — нет файла, 8 — нет каталога, 9 — процесс сразу завершился.
    public static func start(_ p: AIModelProfile) -> String {
        prelude(p) + """

        echo "@@begin"
        umask 077
        mkdir -p "$S" || { echo "ERR|STATEDIR|"; exit 3; }
        chmod 700 "$S" 2>/dev/null
        if ! mkdir "$S/lock" 2>/dev/null; then
          find "$S/lock" -maxdepth 0 -mmin +2 -exec rmdir {} \\; 2>/dev/null
          mkdir "$S/lock" 2>/dev/null || { echo "ERR|LOCKED|"; exit 4; }
        fi
        trap 'rmdir "$S/lock" 2>/dev/null' EXIT
        read_state
        if [ -n "$PID" ] && ident_ok "$PID" "$PST"; then echo "ERR|ALREADY|$PID"; exit 5; fi
        rm -f "$S/pid"
        _e=$(find_ext | head -n 1)
        if [ -n "$_e" ]; then echo "ERR|EXTERNAL|$_e"; exit 5; fi
        if port_in_use; then echo "ERR|PORT_BUSY|$(port_holder | tr '|' ' ')"; exit 6; fi
        [ -f "$BIN" ] && [ -x "$BIN" ] || { echo "ERR|NOBIN|"; exit 7; }
        [ -f "$MODEL" ] && [ -r "$MODEL" ] || { echo "ERR|NOMODEL|"; exit 7; }
        [ -f "$KEYFILE" ] && [ -r "$KEYFILE" ] || { echo "ERR|NOKEY|"; exit 7; }
        cd "$MODELDIR" 2>/dev/null || { echo "ERR|NODIR|"; exit 8; }
        [ -s "$LOG" ] && mv -f "$LOG" "$LOG.1"
        : > "$LOG"
        set -- \(argumentExpressions(p).joined(separator: " "))
        if command -v setsid >/dev/null 2>&1; then
          setsid nohup "$BIN" "$@" >> "$LOG" 2>&1 < /dev/null &
        else
          # Без setsid (не Linux): SIGHUP игнорируется и наследуется процессом после exec.
          ( trap '' HUP; exec "$BIN" "$@" ) >> "$LOG" 2>&1 < /dev/null &
        fi
        _i=0; CH=""
        while [ $_i -lt 12 ]; do
          sleep 0.5
          CH=$(find_ext | head -n 1)
          [ -n "$CH" ] && break
          _i=$((_i+1))
        done
        if [ -z "$CH" ]; then echo "ERR|EXITED|"; tail -n 8 "$LOG" 2>/dev/null | sed 's/^/LOG|/'; exit 9; fi
        # Мгновенный сбой (нет памяти GPU, неверный файл): процесс должен прожить хотя бы секунду.
        sleep 1
        _st=$(pstart "$CH")
        if [ -z "$_st" ] || ! kill -0 "$CH" 2>/dev/null; then echo "ERR|EXITED|"; tail -n 8 "$LOG" 2>/dev/null | sed 's/^/LOG|/'; exit 9; fi
        echo "$CH|$_st" > "$S/pid"
        echo "OK|$CH|$_st"
        echo "@@end"

        """
    }

    /// Сохраняет стартовые строки текущего запуска в `startup.log` каталога запуска (`launches/<PID_время>/`) и возвращает их.
    /// Строки с ключами и заголовками авторизации отбрасываются; хранится не более 10 последних запусков.
    public static func startupCapture(_ p: AIModelProfile) -> String {
        prelude(p) + """

        echo "@@begin"
        read_state
        if [ -z "$PID" ] || ! ident_ok "$PID" "$PST"; then echo "@@launch"; echo "NONE"; echo "@@end"; exit 0; fi
        LID=$(printf '%s_%s' "$PID" "$PST" | tr -c 'A-Za-z0-9\n' '_' | tr -d '\n')
        D="$S/launches/$LID"
        umask 077
        mkdir -p "$D" 2>/dev/null || { echo "@@launch"; echo "NONE"; echo "@@end"; exit 0; }
        [ -f "$D/meta" ] || printf 'pid=%s\nlstart=%s\ncaptured=%s\n' "$PID" "$PST" "$(date +%s)" > "$D/meta"
        awk 'NR<=700{print} /server is listening|starting the main loop|model loaded/{exit}' "$LOG" 2>/dev/null | grep -viE 'api[-_ ]?key|bearer|authorization' > "$D/startup.log.tmp"
        mv -f "$D/startup.log.tmp" "$D/startup.log"
        ls -1t "$S/launches" 2>/dev/null | tail -n +11 | while read -r _d; do case "$_d" in *[!A-Za-z0-9_]*|"") ;; *) rm -rf "$S/launches/$_d";; esac; done
        echo "@@launch"; echo "$LID|$PID|$PST|$(sed -n 's/^captured=//p' "$D/meta" | head -n 1)"
        echo "@@startup"; cat "$D/startup.log"
        echo "@@end"

        """
    }

    /// Стартовые строки прошлого запуска (идентификатор проверяется: только буквы, цифры и «_»).
    public static func launchLog(_ p: AIModelProfile, launchID: String) -> String {
        guard !launchID.isEmpty, launchID.unicodeScalars.allSatisfy({ ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)))) || $0 == "_" }) else { return "echo NONE\n" }
        return prelude(p) + "cat \"$S/launches/\(launchID)/startup.log\" 2>/dev/null\n"
    }

    /// Запрос завершения (SIGTERM) только для процесса, который принадлежит профилю и проходит проверку личности.
    public static func stop(_ p: AIModelProfile, force: Bool) -> String {
        prelude(p) + """

        echo "@@begin"
        read_state
        [ -n "$PID" ] || { echo "NONE"; exit 0; }
        if ! ident_ok "$PID" "$PST"; then
          if kill -0 "$PID" 2>/dev/null; then echo "FOREIGN|$PID"; else echo "GONE|$PID"; fi
          rm -f "$S/pid"; exit 0
        fi
        if kill -\(force ? "KILL" : "TERM") "$PID" 2>/dev/null; then echo "SENT|$PID"; else echo "FAIL|$PID"; exit 1; fi

        """
    }

    /// После завершения: убирает файл PID, если процесса больше нет, и сообщает, свободен ли порт.
    public static func release(_ p: AIModelProfile) -> String {
        prelude(p) + """

        read_state
        if [ -n "$PID" ] && ! kill -0 "$PID" 2>/dev/null; then rm -f "$S/pid"; fi
        rmdir "$S/lock" 2>/dev/null
        if port_in_use; then echo "PORT|busy"; else echo "PORT|free"; fi

        """
    }

    /// Принять под управление процесс, запущенный вручную с тем же файлом и портом.
    public static func adopt(_ p: AIModelProfile) -> String {
        prelude(p) + """

        mkdir -p "$S" && chmod 700 "$S" 2>/dev/null
        _e=$(find_ext | head -n 1)
        [ -n "$_e" ] || { echo "NONE"; exit 0; }
        echo "$_e|$(pstart "$_e")" > "$S/pid"
        echo "OK|$_e"

        """
    }

    public static func createKey(_ p: AIModelProfile) -> String {
        prelude(p) + """

        if [ -e "$KEYFILE" ]; then echo "EXISTS"; exit 0; fi
        umask 077
        mkdir -p "$(dirname "$KEYFILE")" || { echo "ERR"; exit 1; }
        head -c 48 /dev/urandom | base64 | tr -d '\\n=/+' | head -c 48 > "$KEYFILE" || { echo "ERR"; exit 1; }
        chmod 600 "$KEYFILE"
        echo "CREATED"

        """
    }

    public static func logs(_ p: AIModelProfile, lines: Int, previous: Bool = false) -> String {
        prelude(p) + "tail -n \(max(1, min(lines, 5000))) \(previous ? "\"$LOG.1\"" : "\"$LOG\"") 2>/dev/null\n"
    }

    // MARK: Мониторинг (один запрос: процесс, API, CPU, RAM, GPU)

    /// Снимок состояния: статус процесса и API, CPU по ядрам (два замера через `gapSeconds`), память, нагрузка, частота, GPU.
    /// `includeStatic` добавляет сведения о процессоре (lscpu). Пути /proc и /sys переопределяются для проверок на фикстурах.
    public static func snapshot(_ p: AIModelProfile, gapSeconds: Double = 1, includeStatic: Bool = false) -> String {
        let gap = String(format: "%.1f", max(0, gapSeconds))
        return prelude(p) + """

        P="${NEXUS_PROC:-/proc}"; SY="${NEXUS_SYS:-/sys}"
        echo "@@begin"
        read_state
        _state=none
        if [ -n "$PID" ]; then if ident_ok "$PID" "$PST"; then _state=running; else _state=stale; fi; fi
        _ext=""; [ "$_state" != running ] && _ext=$(find_ext | head -n 1)
        echo "@@state"; echo "$_state|$PID|$_ext"
        if [ "$_state" = running ]; then
          echo "@@proc"; ps -ww -p "$PID" -o etime=,rss= 2>/dev/null
          echo "@@pticks1"; cat "$P/$PID/stat" 2>/dev/null
        fi
        echo "@@cpu1"; grep '^cpu' "$P/stat" 2>/dev/null
        sleep \(gap)
        echo "@@cpu2"; grep '^cpu' "$P/stat" 2>/dev/null
        if [ "$_state" = running ]; then echo "@@pticks2"; cat "$P/$PID/stat" 2>/dev/null; echo "@@pthreads"; ls "$P/$PID/task" 2>/dev/null | wc -l; fi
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
        echo "@@port"; if port_in_use; then echo listening; else echo free; fi
        echo "@@health"; _c=$(curl -sS -m 3 -o /dev/null -w '%{http_code}' "$BASE/health" 2>/dev/null); echo "${_c:-000}"
        if [ "$_state" != running ]; then echo "@@logtail"; tail -n 12 "$LOG" 2>/dev/null; fi
        \(includeStatic ? "echo \"@@lscpu\"; lscpu 2>/dev/null" : "")
        echo "@@end"

        """
    }

    /// Лёгкий статус одного экземпляра: процесс, RSS и VRAM процесса, порт, /health, хвост журнала. Без замеров CPU и опроса GPU целиком —
    /// подходит для опроса нескольких экземпляров. Формат вывода совместим с `AIParser.parseSnapshot`.
    public static func status(_ p: AIModelProfile) -> String {
        prelude(p) + """

        echo "@@begin"
        read_state
        _state=none
        if [ -n "$PID" ]; then if ident_ok "$PID" "$PST"; then _state=running; else _state=stale; fi; fi
        _ext=""; [ "$_state" != running ] && _ext=$(find_ext | head -n 1)
        echo "@@state"; echo "$_state|$PID|$_ext"
        if [ "$_state" = running ]; then echo "@@proc"; ps -ww -p "$PID" -o etime=,rss= 2>/dev/null; fi
        if command -v nvidia-smi >/dev/null 2>&1; then echo "@@gpuapps"; nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null </dev/null; fi
        echo "@@port"; if port_in_use; then echo listening; else echo free; fi
        echo "@@health"; _c=$(curl -sS -m 3 -o /dev/null -w '%{http_code}' "$BASE/health" 2>/dev/null); echo "${_c:-000}"
        if [ "$_state" != running ]; then echo "@@logtail"; tail -n 12 "$LOG" 2>/dev/null; fi
        echo "@@end"

        """
    }

    // MARK: API

    private static func timeoutArg(_ s: Int) -> Int { max(2, min(s, 1800)) }

    /// Проверка /health (без ключа) и /v1/models (с ключом из файла на сервере).
    public static func health(_ p: AIModelProfile) -> String {
        let base = "http://\(p.probeHost.contains(":") ? "[\(p.probeHost)]" : p.probeHost):\(p.port)"
        return prelude(p) + """

        T=$(mktemp) || exit 1; E=$(mktemp) || exit 1
        trap 'rm -f "$T" "$E"' EXIT
        echo "@@begin"
        _m=$(curl -sS -m 6 -o "$T" -w '%{http_code}|%{time_total}' \(q(base + "/health")) 2>"$E")
        echo "@@health"; echo "${_m:-000|0}"; echo "@@healthbody"; head -c 2000 "$T"; echo
        echo "@@healtherr"; head -c 400 "$E"
        _m=$(KEYHDR | curl -sS -m 10 -H @- -o "$T" -w '%{http_code}|%{time_total}' \(q(base + "/v1/models")) 2>"$E")
        echo "@@models"; echo "${_m:-000|0}"; echo "@@modelsbody"; head -c 65536 "$T"; echo
        echo "@@modelserr"; head -c 400 "$E"
        _m=$(KEYHDR | curl -sS -m 6 -H @- -o "$T" -w '%{http_code}|%{time_total}' \(q(base + "/props")) 2>"$E")
        echo "@@props"; echo "${_m:-000|0}"; echo "@@propsbody"; head -c 16384 "$T"; echo
        echo "@@end"

        """
    }

    /// Генерация через /v1/chat/completions. Тело запроса передаётся в base64 и пишется во временный файл (0600),
    /// заголовок с ключом — через stdin curl: ключ не попадает ни в аргументы, ни в вывод.
    public static func chat(_ p: AIModelProfile, requestBody: Data, timeoutSeconds: Int) -> String {
        let base = "http://\(p.probeHost.contains(":") ? "[\(p.probeHost)]" : p.probeHost):\(p.port)"
        return prelude(p) + """

        umask 077
        T=$(mktemp) || exit 1; E=$(mktemp) || exit 1; B=$(mktemp) || exit 1
        trap 'rm -f "$T" "$E" "$B"' EXIT
        printf %s '\(requestBody.base64EncodedString())' | base64 -d > "$B"
        echo "@@begin"
        _m=$(KEYHDR | curl -sS -m \(timeoutArg(timeoutSeconds)) -H @- -H 'Content-Type: application/json' --data-binary @"$B" -o "$T" -w '%{http_code}|%{time_total}' \(q(base + "/v1/chat/completions")) 2>"$E")
        echo "@@meta"; echo "${_m:-000|0}"
        echo "@@body"; head -c 524288 "$T"; echo
        echo "@@err"; head -c 400 "$E"
        echo "@@end"

        """
    }

    // MARK: Процессы ИИ

    /// Процессы, связанные с локальным ИИ: список из `ps`, загрузка CPU по двум замерам /proc, потоки, VRAM процессов.
    public static func aiProcesses(extraNames: [String]) -> String {
        let names = (["llama-server", "llama-cli", "llama-bench", "llama-simple", "llama-run", "llama-embedding", "llama-quantize", "ollama", "vllm", "koboldcpp"]
                     + extraNames.filter { $0.range(of: "^[A-Za-z0-9._-]{1,64}$", options: .regularExpression) != nil }).joined(separator: "|")
        return """
        LC_ALL=C; export LC_ALL
        P="${NEXUS_PROC:-/proc}"
        echo "@@begin"
        echo "@@hz"; getconf CLK_TCK 2>/dev/null
        _list=$(ps -ww -eo pid=,args= 2>/dev/null | awk -v re=\(q("^(" + names + ")$")) '{ c=$2; sub(".*/","",c); if (c ~ re) print $1 }')
        echo "@@procs"
        for _p in $_list; do ps -ww -p "$_p" -o pid=,ppid=,user=,pcpu=,rss=,etime=,args= 2>/dev/null; done
        echo "@@ticks1"; for _p in $_list; do printf '%s ' "$_p"; cat "$P/$_p/stat" 2>/dev/null || echo; done
        sleep 1
        echo "@@ticks2"; for _p in $_list; do printf '%s ' "$_p"; cat "$P/$_p/stat" 2>/dev/null || echo; done
        echo "@@threads"; for _p in $_list; do echo "$_p $(ls "$P/$_p/task" 2>/dev/null | wc -l | tr -d ' ')"; done
        echo "@@gpuapps"; if command -v nvidia-smi >/dev/null 2>&1; then nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null </dev/null; fi
        echo "@@end"

        """
    }

    /// Потоки одного процесса: /proc/PID/task/*/stat дважды с паузой (аналог `top -H -p PID`, но в виде таблицы).
    public static func threads(pid: Int) -> String {
        guard pid > 1 else { return "echo '@@begin'; echo '@@end'" }
        return """
        LC_ALL=C; export LC_ALL
        P="${NEXUS_PROC:-/proc}"
        echo "@@begin"
        echo "@@hz"; getconf CLK_TCK 2>/dev/null
        echo "@@t1"; cat "$P/\(pid)"/task/*/stat 2>/dev/null
        sleep 1
        echo "@@t2"; cat "$P/\(pid)"/task/*/stat 2>/dev/null
        echo "@@end"

        """
    }

    // MARK: Графические устройства

    /// Обнаруженные видеоустройства и возможности сборки llama.cpp. Ничего не обещает про объединение памяти устройств.
    public static func devices(_ p: AIModelProfile) -> String {
        """
        LC_ALL=C; export LC_ALL
        BIN=\(RemotePath.shell(p.binaryPath)); CLI=\(RemotePath.shell(p.cliPath))
        T() { if command -v timeout >/dev/null 2>&1; then timeout "$@"; else shift; "$@"; fi; }
        echo "@@begin"
        echo "@@lspci"; if command -v lspci >/dev/null 2>&1; then lspci 2>/dev/null | grep -Ei 'VGA|3D|Display'; else echo "NOCMD"; fi
        echo "@@nvidia"; if command -v nvidia-smi >/dev/null 2>&1; then T 15 nvidia-smi -L 2>&1 </dev/null | head -n 8; else echo "NOCMD"; fi
        echo "@@devices"; if [ -x "$CLI" ]; then T 30 "$CLI" --list-devices 2>&1 </dev/null | head -n 40; else echo "NOCMD"; fi
        echo "@@version"; if [ -x "$BIN" ]; then T 20 "$BIN" --version 2>&1 </dev/null | head -n 12; else echo "NOCMD"; fi
        echo "@@vulkan"; if command -v vulkaninfo >/dev/null 2>&1; then T 20 vulkaninfo --summary 2>&1 </dev/null | grep -E 'deviceName|deviceType|driverName|apiVersion' | head -n 16; else echo "NOCMD"; fi
        echo "@@end"

        """
    }
}
