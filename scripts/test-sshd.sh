#!/bin/bash
# Локальный тестовый sshd для интеграционных проверок (127.0.0.1:2222, только ваш пользователь).
# Использование: scripts/test-sshd.sh start <каталог> | stop <каталог>
# После start экспортируйте NEXUS_TEST_SSH_DIR=<каталог> и запустите `swift run NEXUSChecks`.
set -euo pipefail

CMD="${1:-}"; DIR="${2:-}"
[ -n "$CMD" ] && [ -n "$DIR" ] || { echo "Использование: $0 start|stop <каталог>"; exit 2; }
PORT=2222

case "$CMD" in
  start)
    mkdir -p "$DIR"; chmod 700 "$DIR"
    [ -f "$DIR/host_ed25519" ]  || ssh-keygen -q -t ed25519 -N "" -f "$DIR/host_ed25519"
    [ -f "$DIR/host2_ed25519" ] || ssh-keygen -q -t ed25519 -N "" -f "$DIR/host2_ed25519"
    [ -f "$DIR/key_plain" ]     || ssh-keygen -q -t ed25519 -N "" -f "$DIR/key_plain"
    [ -f "$DIR/key_pass" ]      || ssh-keygen -q -t ed25519 -N "test-passphrase-123" -f "$DIR/key_pass"
    [ -f "$DIR/key_unknown" ]   || ssh-keygen -q -t ed25519 -N "" -f "$DIR/key_unknown"
    cat "$DIR/key_plain.pub" "$DIR/key_pass.pub" > "$DIR/authorized_keys"
    cat > "$DIR/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/host_ed25519
PidFile $DIR/sshd.pid
AuthorizedKeysFile $DIR/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
StrictModes no
LogLevel ERROR
PerSourcePenalties no
MaxStartups 100:30:200
Subsystem sftp /usr/libexec/sftp-server
EOF
    [ -f "$DIR/sshd.pid" ] && kill "$(cat "$DIR/sshd.pid")" 2>/dev/null || true
    /usr/sbin/sshd -f "$DIR/sshd_config" -E "$DIR/sshd.log"
    sleep 1
    echo "sshd запущен на 127.0.0.1:$PORT (pid $(cat "$DIR/sshd.pid"))"
    ;;
  stop)
    [ -f "$DIR/sshd.pid" ] && kill "$(cat "$DIR/sshd.pid")" 2>/dev/null && echo "sshd остановлен" || echo "sshd не запущен"
    ;;
esac
