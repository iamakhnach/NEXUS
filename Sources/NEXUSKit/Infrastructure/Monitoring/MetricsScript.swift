import Foundation

/// Скрипты сбора метрик, исполняемые на сервере (POSIX sh, без bash-специфики).
///
/// Скрипт передаётся в base64 через `printf … | base64 -d | sh`: так команда состоит из
/// безопасных символов и одинаково работает под любой login-оболочкой (bash, zsh, fish, csh).
/// Пути /proc и /sys можно переопределить (NEXUS_PROC / NEXUS_SYS / NEXUS_ETC) — это
/// нужно для проверок на фикстурах.
public enum MetricsScript {
    public struct Options: Sendable, Equatable {
        public var includeProcesses: Bool
        public var includeInterfaces: Bool
        public init(includeProcesses: Bool = false, includeInterfaces: Bool = false) {
            self.includeProcesses = includeProcesses
            self.includeInterfaces = includeInterfaces
        }
    }

    private static let preamble = #"""
    LC_ALL=C; export LC_ALL
    P="${NEXUS_PROC:-/proc}"; S="${NEXUS_SYS:-/sys}"; E="${NEXUS_ETC:-/etc}"
    echo "@@begin"
    """#

    /// Сведения, которые не меняются: ОС, ядро, процессор, адреса, доступные инструменты.
    public static func staticScript() -> String {
        preamble + #"""

        echo "@@os"; uname -s 2>/dev/null </dev/null
        echo "@@kernel"; uname -r 2>/dev/null </dev/null
        echo "@@arch"; uname -m 2>/dev/null </dev/null
        echo "@@hostname"; hostname 2>/dev/null </dev/null || cat "$P/sys/kernel/hostname" 2>/dev/null </dev/null
        echo "@@osrelease"; cat "$E/os-release" 2>/dev/null </dev/null
        echo "@@cpuinfo"; grep -E "^(processor|model name|Model|Hardware|cpu cores|physical id|siblings)" "$P/cpuinfo" 2>/dev/null </dev/null
        echo "@@lscpu"; lscpu 2>/dev/null </dev/null | grep -E "^(Model name|Architecture|Socket|Core|Thread|CPU\(s\))"
        echo "@@ips"; ip -o addr show 2>/dev/null </dev/null || hostname -I 2>/dev/null </dev/null
        echo "@@systemd"; if [ -d /run/systemd/system ]; then echo yes; else echo no; fi
        echo "@@uid"; id -u 2>/dev/null </dev/null
        echo "@@tools"
        for t in tmux docker nvidia-smi sensors journalctl systemctl; do
          if command -v "$t" >/dev/null 2>&1; then echo "$t"; fi
        done
        echo "@@ifaces"
        for d in "$S"/class/net/*; do
          [ -e "$d" ] || continue
          n=${d##*/}
          printf "%s|%s|%s|%s|%s\n" "$n" "$(cat "$d/operstate" 2>/dev/null </dev/null)" "$(cat "$d/address" 2>/dev/null </dev/null)" "$(cat "$d/speed" 2>/dev/null </dev/null)" "$(cat "$d/mtu" 2>/dev/null </dev/null)"
        done
        echo "@@end"

        """#
    }

    /// Динамические счётчики. Скорости считаются приложением по двум замерам.
    public static func sampleScript(_ options: Options = Options()) -> String {
        var s = preamble + #"""

        echo "@@uptime"; cat "$P/uptime" 2>/dev/null </dev/null
        echo "@@stat"; grep -E "^cpu" "$P/stat" 2>/dev/null </dev/null
        echo "@@meminfo"; grep -E "^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SReclaimable|Shmem|SwapTotal|SwapFree):" "$P/meminfo" 2>/dev/null </dev/null
        echo "@@loadavg"; cat "$P/loadavg" 2>/dev/null </dev/null
        echo "@@netdev"; cat "$P/net/dev" 2>/dev/null </dev/null
        echo "@@diskstats"; cat "$P/diskstats" 2>/dev/null </dev/null
        echo "@@df"; df -P -k 2>/dev/null </dev/null
        echo "@@mounts"; cat "$P/mounts" 2>/dev/null </dev/null
        echo "@@thermal"
        for z in "$S"/class/thermal/thermal_zone*; do
          [ -r "$z/temp" ] || continue
          printf "%s|%s\n" "$(cat "$z/type" 2>/dev/null </dev/null)" "$(cat "$z/temp" 2>/dev/null </dev/null)"
        done
        echo "@@hwmon"
        for h in "$S"/class/hwmon/hwmon*; do
          [ -d "$h" ] || continue
          n=$(cat "$h/name" 2>/dev/null </dev/null)
          for t in "$h"/temp*_input; do
            [ -r "$t" ] || continue
            b=${t%_input}
            printf "%s|%s|%s\n" "$n" "$(cat "${b}_label" 2>/dev/null </dev/null)" "$(cat "$t" 2>/dev/null </dev/null)"
          done
        done
        echo "@@cpufreq"; cat "$S"/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq 2>/dev/null </dev/null
        echo "@@cpufreqmax"; cat "$S"/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq 2>/dev/null </dev/null
        echo "@@conns"; awk 'FNR>1 { if ($4=="01") e++; else if ($4=="0A") l++ } END { print e+0, l+0 }' "$P/net/tcp" "$P/net/tcp6" 2>/dev/null </dev/null
        if command -v nvidia-smi >/dev/null 2>&1; then
          echo "@@nvidia"
          NV=$(nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,power.limit,clocks.sm,clocks.mem --format=csv,noheader,nounits 2>/dev/null </dev/null)
          NVRC=$?
          printf '%s\n' "$NV"
          echo "@@nvidia_rc $NVRC"
          echo "@@nvidia_q"
          # Если драйвер не отдал загрузку в табличном запросе ([N/A]), берём её из подробного отчёта.
          case "$NV" in
            *"["*) for i in $(printf '%s\n' "$NV" | cut -d, -f1); do
                     printf "%s|%s\n" "$i" "$(nvidia-smi -q -d UTILIZATION -i "$i" 2>/dev/null </dev/null | grep -m1 -E '^[[:space:]]*Gpu[[:space:]]*:')"
                   done;;
          esac
        fi
        echo "@@amdgpu"
        for c in "$S"/class/drm/card[0-9]*; do
          d="$c/device"
          [ -r "$d/gpu_busy_percent" ] || continue
          t=""; for f in "$d"/hwmon/hwmon*/temp1_input; do [ -r "$f" ] && t=$(cat "$f" 2>/dev/null </dev/null); done
          pw=""; for f in "$d"/hwmon/hwmon*/power1_average; do [ -r "$f" ] && pw=$(cat "$f" 2>/dev/null </dev/null); done
          printf "%s|%s|%s|%s|%s|%s\n" "${c##*/}" "$(cat "$d/gpu_busy_percent" 2>/dev/null </dev/null)" "$(cat "$d/mem_info_vram_used" 2>/dev/null </dev/null)" "$(cat "$d/mem_info_vram_total" 2>/dev/null </dev/null)" "$t" "$pw"
        done

        """#
        if options.includeProcesses {
            s += #"""
            echo "@@ps_cpu"; ps -eo pid=,user:24=,pcpu=,pmem=,rss=,etimes=,stat=,comm= --sort=-pcpu 2>/dev/null </dev/null | head -n 16
            echo "@@ps_mem"; ps -eo pid=,user:24=,pcpu=,pmem=,rss=,etimes=,stat=,comm= --sort=-rss 2>/dev/null </dev/null | head -n 16

            """#
        }
        if options.includeInterfaces {
            s += #"""
            echo "@@ifaces"
            for d in "$S"/class/net/*; do
              [ -e "$d" ] || continue
              n=${d##*/}
              printf "%s|%s|%s|%s|%s\n" "$n" "$(cat "$d/operstate" 2>/dev/null </dev/null)" "$(cat "$d/address" 2>/dev/null </dev/null)" "$(cat "$d/speed" 2>/dev/null </dev/null)" "$(cat "$d/mtu" 2>/dev/null </dev/null)"
            done

            """#
        }
        s += "echo \"@@end\"\n"
        return s
    }

    /// Команда для `ssh host <команда>`: безопасна для любой login-оболочки.
    public static func remoteCommand(for script: String) -> String {
        let b64 = Data(script.utf8).base64EncodedString()
        return "printf %s \(b64) | base64 -d | sh"
    }
}
