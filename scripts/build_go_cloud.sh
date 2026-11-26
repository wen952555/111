#!/usr/bin/env bash
set -e
echo "=== Cloud Go Builder ==="

# 1. Build frontend if dist/index.html is missing
if [ ! -f "dist/index.html" ]; then
  npm run build
fi

# 2. Check or download Go if not present
if ! command -v go >/dev/null 2>&1; then
  echo "Go not found in container. Downloading Go 1.22.5 linux-amd64..."
  mkdir -p .go
  if [ ! -f ".go/go.tar.gz" ]; then
    curl -L -o .go/go.tar.gz https://dl.google.com/go/go1.22.5.linux-amd64.tar.gz
  fi
  tar -C .go -xzf .go/go.tar.gz
  export PATH="$(pwd)/.go/go/bin:$PATH"
else
  export PATH="$(go env GOBIN):$(dirname $(which go)):$PATH"
fi

echo "Using Go: $(go version)"

# 3. Copy dist to go-server/dist for embed
mkdir -p go-server/dist
find go-server/dist -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true
if [ -d "dist" ]; then
  cp -r dist/* go-server/dist/
fi

# 4. Build single Go binary
cd go-server
CGO_ENABLED=0 go build -ldflags="-s -w" -o mingju-single-app .
cd ..
echo "Successfully built go-server/mingju-single-app!"
