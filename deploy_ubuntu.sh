#!/usr/bin/env bash
# ==============================================================================
# 🀄 国粹棋牌全功能服务 - Termux Ubuntu (proot-distro) 纯 Go 单体全栈部署脚本
# 适用环境: Android 手机 Termux 内安装的 proot-distro Ubuntu (glibc 环境)
# 提示: 若希望在手机端更轻量运行，推荐退出 Ubuntu 直接使用根目录 ./deploy_termux_native.sh
# 特性:
#   1. 100% 纯 Go 运行时 (//go:embed all:dist 单二进制)，零 Node.js、零 PM2 依赖
#   2. 自动安装 Go >= 1.21 与基础网络工具，拉取 dist.tar.gz 并嵌入单二进制
#   3. 使用 tmux 守护循环跑起 go-server/mingju-single-app，彻底避免 proot 下 PM2 假死
# 可选参数:
#   --force-build  强制重新编译 Go 单体二进制
#   --update-dist  强制重新拉取最新 dist.tar.gz
# ==============================================================================

set -e

GREEN='\033[0;32m'
AMBER='\033[1;33m'
CYAN='\033[0;36m'
RED='\033[0;31m'
NC='\033[0m'

FORCE_BUILD=false
UPDATE_DIST=false

for arg in "$@"; do
  case "$arg" in
    --force-build|--rebuild) FORCE_BUILD=true ;;
    --update-dist) UPDATE_DIST=true ;;
  esac
done

calc_text_hash() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    cksum | awk '{print $1"-"$2}'
  fi
}

compute_go_hash() {
  local files
  files=$(
    {
      find go-server -maxdepth 1 -type f \( -name '*.go' -o -name 'go.mod' \) 2>/dev/null
      find go-server/dist -type f 2>/dev/null
    } | LC_ALL=C sort
  )
  if [ -z "$files" ]; then
    echo "empty"
    return
  fi
  while IFS= read -r f; do
    [ -f "$f" ] && printf '%s ' "$f" && calc_text_hash < "$f"
  done <<< "$files" | calc_text_hash
}

version_ge_121() {
  local ver="$1"
  local major minor
  major=$(echo "$ver" | cut -d'.' -f1)
  minor=$(echo "$ver" | cut -d'.' -f2)
  [ -n "$major" ] && [ -n "$minor" ] || return 1
  if [ "$major" -gt 1 ]; then
    return 0
  elif [ "$major" -eq 1 ] && [ "$minor" -ge 21 ]; then
    return 0
  fi
  return 1
}

echo -e "${AMBER}==================================================================${NC}"
echo -e "${AMBER}  🀄 国粹棋牌 Termux Ubuntu · 纯 Go 单体全栈部署 (零 Node.js)${NC}"
echo -e "${AMBER}==================================================================${NC}"

if ! command -v apt-get >/dev/null 2>&1; then
  echo -e "${RED}[错误] 未检测到 apt 包管理器！若在原生 Termux，请改用 ./deploy_termux_native.sh${NC}"
  exit 1
fi

echo -e "\n${CYAN}[1/5] 检测基础系统软件包 (curl / git / tmux / lsof / jq)...${NC}"
REQUIRED_PKGS=(curl git ca-certificates jq nano iproute2 lsof tar tmux)
MISSING_PKGS=()
for pkg in "${REQUIRED_PKGS[@]}"; do
  if ! dpkg -s "$pkg" >/dev/null 2>&1; then
    MISSING_PKGS+=("$pkg")
  fi
done

if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
  apt-get update -y
  apt-get install -y --no-install-recommends "${MISSING_PKGS[@]}"
  apt-get clean >/dev/null 2>&1 || true
else
  echo -e "${GREEN}  -> 基础软件包均已就绪，跳过 apt-get${NC}"
fi

echo -e "\n${CYAN}[2/5] 检测 Go 编译器环境 (要求 >= 1.21)...${NC}"
export PATH="/usr/local/go/bin:$PATH"
GO_OK=false
if command -v go >/dev/null 2>&1; then
  GO_VER=$(go version | awk '{print $3}' | sed 's/^go//')
  if version_ge_121 "$GO_VER"; then
    GO_OK=true
    echo -e "${GREEN}  -> Go 已就绪: go${GO_VER}${NC}"
  fi
fi

if [ "$GO_OK" = false ]; then
  ARCH=$(uname -m)
  case "$ARCH" in
    x86_64|amd64) GO_ARCH="amd64" ;;
    aarch64|arm64) GO_ARCH="arm64" ;;
    *)
      echo -e "${RED}[错误] 不支持的 CPU 架构: $ARCH${NC}"
      exit 1
      ;;
  esac
  GO_TAR="go1.22.10.linux-${GO_ARCH}.tar.gz"
  echo -e "${AMBER}  -> 正在下载官方 ${GO_TAR}...${NC}"
  curl -fsSL "https://go.dev/dl/${GO_TAR}" -o "/tmp/${GO_TAR}"
  rm -rf /usr/local/go
  tar -C /usr/local -xzf "/tmp/${GO_TAR}"
  rm -f "/tmp/${GO_TAR}"
  export PATH="/usr/local/go/bin:$PATH"
  echo -e "${GREEN}  -> Go 安装完成: $(go version)${NC}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

echo -e "\n${CYAN}[3/5] 同步前端静态资源 dist/ 并编译 Go 单体二进制...${NC}"
if [ "$UPDATE_DIST" = true ] || [ ! -f "dist/index.html" ]; then
  REMOTE_URL=$(git config --get remote.origin.url 2>/dev/null || true)
  REPO_SLUG=""
  if [[ "$REMOTE_URL" =~ github\.com[:/]([^/]+/[^/]+?)(\.git)?$ ]]; then
    REPO_SLUG="${BASH_REMATCH[1]}"
    REPO_SLUG="${REPO_SLUG%.git}"
  fi
  if [ -n "$REPO_SLUG" ]; then
    DL_URL="https://github.com/${REPO_SLUG}/releases/download/dist-latest/dist.tar.gz"
    echo -e "${AMBER}  -> 正在下载最新前端静态包 dist.tar.gz...${NC}"
    rm -f dist.tar.gz
    DL_OK=false
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
      gh release download dist-latest -R "$REPO_SLUG" -p "dist.tar.gz" -O dist.tar.gz >/dev/null 2>&1 && DL_OK=true || DL_OK=false
    fi
    if [ "$DL_OK" = false ]; then
      CURL_ARGS=(-fsSL --connect-timeout 10 --max-time 45)
      [ -n "${GITHUB_TOKEN:-}" ] && CURL_ARGS+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
      curl "${CURL_ARGS[@]}" "$DL_URL" -o dist.tar.gz 2>/dev/null && DL_OK=true || DL_OK=false
    fi
    if [ "$DL_OK" = true ] && tar -tzf dist.tar.gz >/dev/null 2>&1; then
      rm -rf dist
      tar -xzf dist.tar.gz
      rm -f dist.tar.gz
    else
      rm -f dist.tar.gz
    fi
  fi
  if [ ! -f "dist/index.html" ]; then
    if [ -f "go-server/dist/index.html" ]; then
      mkdir -p dist && cp -r go-server/dist/. dist/
    elif [ -f "prebuilt/dist-core.tar.gz" ] && tar -tzf prebuilt/dist-core.tar.gz >/dev/null 2>&1; then
      rm -rf dist && mkdir -p dist
      tar -xzf prebuilt/dist-core.tar.gz
      [ -d "public" ] && cp -r public/. dist/
      echo -e "${GREEN}  -> 已启用仓库内置预编译前端包 prebuilt/dist-core.tar.gz + public/ 资源${NC}"
    elif command -v npm >/dev/null 2>&1; then
      npm install --no-audit --no-fund && npm run build
    fi
  fi
fi

if [ ! -f "dist/index.html" ]; then
  echo -e "${RED}[错误] 缺少 dist/index.html，请从 GitHub Releases 下载 dist.tar.gz 或保留 prebuilt/dist-core.tar.gz${NC}"
  exit 1
fi

mkdir -p go-server/dist
find go-server/dist -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true
cp -r dist/* go-server/dist/

CURRENT_GO_HASH=$(compute_go_hash)
SAVED_GO_HASH=""
[ -f "go-server/.go-build-hash" ] && SAVED_GO_HASH=$(cat "go-server/.go-build-hash" 2>/dev/null || true)

if [ "$FORCE_BUILD" = true ] || [ ! -x "go-server/mingju-single-app" ] || [ -z "$SAVED_GO_HASH" ] || [ "$CURRENT_GO_HASH" != "$SAVED_GO_HASH" ]; then
  echo -e "${AMBER}  -> 正在编译纯 Go 单二进制 (go-server/mingju-single-app)...${NC}"
  (cd go-server && CGO_ENABLED=0 go build -ldflags="-s -w" -o mingju-single-app .)
  chmod +x go-server/mingju-single-app
  printf '%s' "$CURRENT_GO_HASH" > go-server/.go-build-hash
else
  echo -e "${GREEN}  -> 复用现有 go-server/mingju-single-app${NC}"
fi

echo -e "\n${CYAN}[4/5] 检查环境变量 (.env) 与数据目录...${NC}"
if [ ! -f ".env" ] && [ ! -f "$HOME/.env" ]; then
  if [ -f ".env.example" ]; then
    cp .env.example .env
  else
    cat << 'EOF' > .env
URL=""
APP_URL=""
BOT_MODE="auto"
TELEGRAM_BOT_TOKEN=""
ADMIN_USERNAMES="admin_username"
TELEGRAM_WEBHOOK_SECRET=""
ADMIN_API_SECRET=""
PORT=3000
HOST="0.0.0.0"
GO_ENV="production"
EOF
  fi
  echo -e "${AMBER}  -> 已生成 .env，请编辑填入 TELEGRAM_BOT_TOKEN${NC}"
fi

mkdir -p data
if [ ! -f "data/game_database.json" ]; then
  echo '{"profiles":{},"records":[],"authorizedPhones":[],"adminPhones":[],"revokedPhones":[],"adminLogs":[],"systemAnnouncements":[]}' > data/game_database.json
fi

echo -e "\n${CYAN}[5/5] 使用 tmux 启动纯 Go 单体全栈服务...${NC}"
if command -v pm2 >/dev/null 2>&1; then
  pm2 delete chess-server 2>/dev/null || true
fi
if command -v lsof >/dev/null 2>&1; then
  OLD_PID=$(lsof -t -i:3000 2>/dev/null || true)
  [ -n "$OLD_PID" ] && kill -9 $OLD_PID 2>/dev/null || true
fi

cat << 'EOF' > "$SCRIPT_DIR/.run_ubuntu_server.sh"
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
while true; do
  ./go-server/mingju-single-app
  sleep 2
done
EOF
chmod +x "$SCRIPT_DIR/.run_ubuntu_server.sh"

tmux kill-session -t chess-ubuntu 2>/dev/null || true
tmux new-session -d -s chess-ubuntu -n server "bash \"$SCRIPT_DIR/.run_ubuntu_server.sh\""

LAN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7}' | head -n 1 || hostname -I | awk '{print $1}')

echo -e "\n${GREEN}==================================================================${NC}"
echo -e "${GREEN}  🎉 国粹棋牌 (纯 Go 单体全栈) 已在 Termux Ubuntu 启动成功！${NC}"
echo -e "${GREEN}  📱 手机本机访问:   http://127.0.0.1:3000${NC}"
echo -e "${GREEN}  🏠 局域网好友对战: http://${LAN_IP:-192.168.1.x}:3000${NC}"
echo -e "${AMBER}  🛠️ 常用指令:${NC}"
echo -e "     - 代码更新刷新: bash deploy_ubuntu.sh"
echo -e "     - 查看实时日志: tmux attach -t chess-ubuntu"
echo -e "${GREEN}==================================================================${NC}"
