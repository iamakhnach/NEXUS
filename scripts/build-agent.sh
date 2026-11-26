#!/bin/bash
# Собирает агент NEXUS (Go) в статические бинарники без CGO.
#   scripts/build-agent.sh          — linux/amd64 + linux/arm64 → Sources/NEXUSKit/Agent (входят в приложение)
#   scripts/build-agent.sh --dev    — дополнительно darwin/arm64 → build/agent-dev (только для проверок на этом Mac)
#   scripts/build-agent.sh --test   — сначала прогнать тесты агента
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/agent"

if [ -x "$ROOT/.toolchain/go/bin/go" ]; then
  export PATH="$ROOT/.toolchain/go/bin:$PATH" GOPATH="$ROOT/.toolchain/gopath" GOCACHE="$ROOT/.toolchain/gocache"
fi
command -v go >/dev/null || { echo "Go не найден (ожидается .toolchain/go или go в PATH)"; exit 1; }

VERSION="$(grep -E '^var version' main.go | sed -E 's/.*"([^"]+)".*/\1/')"
OUT="$ROOT/Sources/NEXUSKit/Agent"
mkdir -p "$OUT"
for a in "$@"; do [ "$a" = "--test" ] && go test ./... -count=1; done

build() { # os arch outfile
  CGO_ENABLED=0 GOOS="$1" GOARCH="$2" go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o "$3" .
}
for arch in amd64 arm64; do build linux "$arch" "$OUT/nexus-agent-linux-$arch"; done

# Манифест: версия и контрольные суммы. Приложение сверяет сумму при установке.
{
  echo "{"
  echo "  \"version\": \"$VERSION\","
  echo "  \"protocol\": 1,"
  echo "  \"binaries\": {"
  first=1
  for arch in amd64 arm64; do
    sum="$(shasum -a 256 "$OUT/nexus-agent-linux-$arch" | cut -d' ' -f1)"
    [ $first -eq 1 ] || echo ","
    printf '    "linux-%s": "%s"' "$arch" "$sum"
    first=0
  done
  echo ""
  echo "  }"
  echo "}"
} > "$OUT/manifest.json"

if [[ " $* " == *" --dev "* ]]; then
  mkdir -p "$ROOT/build/agent-dev"
  build darwin arm64 "$ROOT/build/agent-dev/nexus-agent-darwin-arm64"
  echo "dev: build/agent-dev/nexus-agent-darwin-arm64"
fi
ls -l "$OUT" | awk 'NR>1 {print $5, $9}'
echo "агент $VERSION собран"
