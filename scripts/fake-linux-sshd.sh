#!/bin/bash
# Демо-«Linux-сервер» для разработки: настоящий sshd на 127.0.0.1:2223, сессии которого
# видят симулированные /proc, /sys и утилиты (см. fake_linux_server.py).
# Это инструмент разработчика, к приложению не относится.
#
# Использование: scripts/fake-linux-sshd.sh start <каталог> | stop <каталог>
# Ключ для профиля в приложении: <каталог>/key (адрес 127.0.0.1, порт 2223, пользователь — ваш).
set -euo pipefail

CMD="${1:-}"; DIR="${2:-}"
[ -n "$CMD" ] && [ -n "$DIR" ] || { echo "Использование: $0 start|stop <каталог>"; exit 2; }
HERE="$(cd "$(dirname "$0")" && pwd)"
PORT=2223

case "$CMD" in
  start)
    mkdir -p "$DIR/sim"; chmod 700 "$DIR"
    [ -f "$DIR/host_ed25519" ] || ssh-keygen -q -t ed25519 -N "" -f "$DIR/host_ed25519"
    [ -f "$DIR/key" ]          || ssh-keygen -q -t ed25519 -N "" -f "$DIR/key"
    cp "$DIR/key.pub" "$DIR/authorized_keys"
    # Пути без пробелов: значения SetEnv разделяются пробелами.
    cat > "$DIR/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/host_ed25519
PidFile $DIR/sshd.pid
AuthorizedKeysFile $DIR/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
Subsystem sftp /usr/libexec/sftp-server
StrictModes no
LogLevel ERROR
PerSourcePenalties no
MaxStartups 100:30:200
SetEnv NEXUS_PROC=$DIR/sim/proc NEXUS_SYS=$DIR/sim/sys NEXUS_ETC=$DIR/sim/etc PATH=$DIR/sim/bin:/usr/bin:/bin:/usr/sbin:/sbin
EOF
    [ -f "$DIR/sim.pid" ] && kill "$(cat "$DIR/sim.pid")" 2>/dev/null || true
    [ -f "$DIR/sshd.pid" ] && kill "$(cat "$DIR/sshd.pid")" 2>/dev/null || true
    nohup python3 "$HERE/fake_linux_server.py" "$DIR/sim" >/dev/null 2>&1 &
    echo $! > "$DIR/sim.pid"
    sleep 2   # первый набор файлов
    /usr/sbin/sshd -f "$DIR/sshd_config" -E "$DIR/sshd.log"
    sleep 1
    echo "Демо-сервер: 127.0.0.1:$PORT, ключ $DIR/key (sshd pid $(cat "$DIR/sshd.pid"))"
    ;;
  stop)
    [ -f "$DIR/sshd.pid" ] && kill "$(cat "$DIR/sshd.pid")" 2>/dev/null || true
    [ -f "$DIR/sim.pid" ] && kill "$(cat "$DIR/sim.pid")" 2>/dev/null || true
    echo "остановлен"
    ;;
esac
