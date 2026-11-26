#!/usr/bin/env bash
# ==============================================================================
# 🀄 国粹棋牌全功能服务 - 标准 Linux PC / 云服务器纯 Go 单体全栈部署脚本
# 适用环境: Ubuntu / Debian / 通用 Linux 主机与云服务器 (x86_64 / ARM64)
# 核心架构:
#   1. 100% 纯 Go 运行时 (//go:embed all:dist 单二进制)，零 Node.js、零 PM2 依赖
#   2. 自动检测 Go >= 1.21（不足时自动安装官方 Go 工具链）与基础工具
#   3. 按需拉取 GitHub Releases 最新 dist.tar.gz 或复用本地 dist/ 嵌入二进制
#   4. 自动运行 Go 单元测试并编译 CGO_ENABLED=0 静态单二进制 mingju-single-app
#   5. 优先通过 systemd 守护进程实现开机自启；无 systemd 环境自动降级为后台守护
# 可选参数:
#   --force-build  强制重新编译 Go 单体二进制
#   --update-dist  强制重新检查并拉取 GitHub Releases 最新 dist.tar.gz
#   --skip-test    跳过 go test 单元测试
# ==============================================================================

set -e

GREEN='\033[0;32m'
AMBER='\033[1;33m'
CYAN='\033[0;36m'
RED='\033[0;31m'
NC='\033[0m'

FORCE_BUILD=false
UPDATE_DIST=false
SKIP_TEST=false

for arg in "$@"; do
  case "$arg" in
    --force-build|--rebuild) FORCE_BUILD=true ;;
    --update-dist) UPDATE_DIST=true ;;
    --skip-test) SKIP_TEST=true ;;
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

compute_frontend_hash() {
  local files
  files=$(find index.html vite.config.ts tsconfig.json package.json server_url.txt src public -type f 2>/dev/null | LC_ALL=C sort)
  if [ -z "$files" ]; then
    echo "empty"
    return
  fi
  while IFS= read -r f; do
    [ -f "$f" ] && printf '%s ' "$f" && calc_text_hash < "$f"
  done <<< "$files" | calc_text_hash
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

read_port_from_env() {
  local port=""
  for env_file in "$SCRIPT_DIR/.env" "$SCRIPT_DIR/../.env" "$HOME/.env"; do
    if [ -f "$env_file" ]; then
      local val
      val=$(grep -E '^[[:space:]]*(export[[:space:]]+)?PORT=' "$env_file" | tail -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | tr -d '[:space:]' || true)
      [ -n "$val" ] && port="$val"
    fi
  done
  echo "${port:-3000}"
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
echo -e "${AMBER}  🐧 Linux 主机 / 云服务器 · 纯 Go 单体全栈部署 (零 Node.js)${NC}"
echo -e "${AMBER}==================================================================${NC}"

SUDO=""
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
fi

# 1. 检测基础网络与系统工具
echo -e "\n${CYAN}[1/6] 检测基础系统软件包...${NC}"
if command -v apt-get >/dev/null 2>&1; then
  REQUIRED_PKGS=(curl git ca-certificates jq lsof tar)
  MISSING_PKGS=()
  for pkg in "${REQUIRED_PKGS[@]}"; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      MISSING_PKGS+=("$pkg")
    fi
  done

  if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    echo -e "${AMBER}  -> 缺少系统软件包: ${MISSING_PKGS[*]}，正在按需安装...${NC}"
    $SUDO apt-get update -y
    $SUDO apt-get install -y --no-install-recommends "${MISSING_PKGS[@]}"
    $SUDO apt-get clean >/dev/null 2>&1 || true
    echo -e "${GREEN}  -> 缺失软件包安装完成${NC}"
  else
    echo -e "${GREEN}  -> 所有基础系统软件包均已安装，跳过 apt-get${NC}"
  fi
else
  for cmd in curl git tar; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo -e "${RED}[错误] 缺少必备命令 $cmd，请先使用系统包管理器安装！${NC}"
      exit 1
    fi
  done
fi

# 2. 检测并按需安装 Go >= 1.21
echo -e "\n${CYAN}[2/6] 检测 Go 编译器环境 (要求 >= 1.21)...${NC}"
export PATH="/usr/local/go/bin:$PATH"
GO_OK=false
if command -v go >/dev/null 2>&1; then
  GO_VER=$(go version | awk '{print $3}' | sed 's/^go//')
  if version_ge_121 "$GO_VER"; then
    GO_OK=true
    echo -e "${GREEN}  -> Go 已就绪: go${GO_VER} (满足 >= 1.21，跳过安装)${NC}"
  else
    echo -e "${AMBER}  -> 当前系统 Go 版本较旧 (go${GO_VER} < 1.21)，将自动安装官方 Go 1.22...${NC}"
  fi
fi

if [ "$GO_OK" = false ]; then
  ARCH=$(uname -m)
  case "$ARCH" in
    x86_64|amd64) GO_ARCH="amd64" ;;
    aarch64|arm64) GO_ARCH="arm64" ;;
    *)
      echo -e "${RED}[错误] 不支持的 CPU 架构: $ARCH，请手动安装 Go 1.21+ 后重试。${NC}"
      exit 1
      ;;
  esac
  GO_TAR="go1.22.10.linux-${GO_ARCH}.tar.gz"
  echo -e "${AMBER}  -> 正在下载官方 ${GO_TAR}...${NC}"
  curl -fsSL "https://go.dev/dl/${GO_TAR}" -o "/tmp/${GO_TAR}"
  $SUDO rm -rf /usr/local/go
  $SUDO tar -C /usr/local -xzf "/tmp/${GO_TAR}"
  rm -f "/tmp/${GO_TAR}"
  export PATH="/usr/local/go/bin:$PATH"
  echo -e "${GREEN}  -> Go 安装完成: $(go version)${NC}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# 3. 检查并同步前端静态包 dist/
echo -e "\n${CYAN}[3/6] 检测前端静态资源 (dist/index.html)...${NC}"
CURRENT_FRONTEND_HASH=$(compute_frontend_hash)
SAVED_FRONTEND_HASH=""
[ -f "dist/.frontend-hash" ] && SAVED_FRONTEND_HASH=$(cat "dist/.frontend-hash" 2>/dev/null || true)

NEED_DIST_CHECK=false
if [ "$UPDATE_DIST" = true ] || [ ! -f "dist/index.html" ]; then
  NEED_DIST_CHECK=true
elif [ -n "$SAVED_FRONTEND_HASH" ] && [ "$CURRENT_FRONTEND_HASH" != "$SAVED_FRONTEND_HASH" ]; then
  echo -e "${AMBER}  -> 检测到前端源码较上次部署有更新，检查远端 dist.tar.gz...${NC}"
  NEED_DIST_CHECK=true
fi

if [ "$NEED_DIST_CHECK" = true ]; then
  REMOTE_URL=$(git config --get remote.origin.url 2>/dev/null || true)
  REPO_SLUG=""
  if [[ "$REMOTE_URL" =~ github\.com[:/]([^/]+/[^/]+?)(\.git)?$ ]]; then
    REPO_SLUG="${BASH_REMATCH[1]}"
    REPO_SLUG="${REPO_SLUG%.git}"
  fi
  DIST_UPDATED=false
  if [ -n "$REPO_SLUG" ]; then
    DL_URL="https://github.com/${REPO_SLUG}/releases/download/dist-latest/dist.tar.gz"
    REMOTE_ETAG=$(curl -fsSLI --connect-timeout 8 --max-time 15 "$DL_URL" 2>/dev/null | awk 'tolower($1)=="etag:"{print $2}' | tr -d '\r' | tail -n 1 || true)
    SAVED_ETAG=""
    [ -f "dist/.release-etag" ] && SAVED_ETAG=$(cat "dist/.release-etag" 2>/dev/null || true)

    if [ "$UPDATE_DIST" = false ] && [ -f "dist/index.html" ] && [ -n "$REMOTE_ETAG" ] && [ "$REMOTE_ETAG" = "$SAVED_ETAG" ]; then
      echo -e "${AMBER}  -> 远端 dist-latest 版本与本地一致 (ETag 未变更)，跳过下载${NC}"
      DIST_UPDATED=true
    else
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
        mkdir -p dist
        printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
        [ -n "$REMOTE_ETAG" ] && printf '%s' "$REMOTE_ETAG" > dist/.release-etag
        echo -e "${GREEN}  -> 前端静态包 dist.tar.gz 下载解压完成${NC}"
        DIST_UPDATED=true
      else
        rm -f dist.tar.gz
        echo -e "${AMBER}  -> 未能下载远端 dist.tar.gz，检查本地打包/内置预编译资源...${NC}"
      fi
    fi
  fi

  if [ "$DIST_UPDATED" = false ]; then
    if [ -f "dist/index.html" ] && [ "$UPDATE_DIST" = false ]; then
      echo -e "${GREEN}  -> 保留本地已有 dist/index.html${NC}"
    elif [ -f "go-server/dist/index.html" ]; then
      mkdir -p dist
      cp -r go-server/dist/. dist/
      printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
      echo -e "${GREEN}  -> 已从 go-server/dist 恢复前端静态资源${NC}"
    elif command -v npm >/dev/null 2>&1; then
      echo -e "${AMBER}  -> 检测到本地存在 npm，执行前端 Vite 构建...${NC}"
      npm install --no-audit --no-fund
      npm run build
      mkdir -p dist
      printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
    elif [ -f "prebuilt/dist-core.tar.gz" ] && tar -tzf prebuilt/dist-core.tar.gz >/dev/null 2>&1; then
      rm -rf dist
      mkdir -p dist
      tar -xzf prebuilt/dist-core.tar.gz
      [ -d "public" ] && cp -r public/. dist/
      printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
      echo -e "${GREEN}  -> 已启用仓库内置预编译前端包 prebuilt/dist-core.tar.gz + public/ 资源${NC}"
    fi
  fi
else
  mkdir -p dist
  [ -z "$SAVED_FRONTEND_HASH" ] && printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
  echo -e "${GREEN}  -> 前端静态包 dist/index.html 已就绪，跳过拉取${NC}"
fi

if [ ! -f "dist/index.html" ]; then
  echo -e "${RED}[错误] 缺少 dist/index.html，请确认仓库 Actions 已生成 dist-latest 或存在 prebuilt/dist-core.tar.gz${NC}"
  exit 1
fi

# 4. 嵌入 dist 至 go-server/dist，运行测试并编译单一静态二进制
echo -e "\n${CYAN}[4/6] 嵌入静态资源、测试并编译 Go 单二进制...${NC}"
mkdir -p go-server/dist
find go-server/dist -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true
cp -r dist/* go-server/dist/

CURRENT_GO_HASH=$(compute_go_hash)
SAVED_GO_HASH=""
[ -f "go-server/.go-build-hash" ] && SAVED_GO_HASH=$(cat "go-server/.go-build-hash" 2>/dev/null || true)

if [ "$FORCE_BUILD" = true ] || [ ! -x "go-server/mingju-single-app" ] || [ -z "$SAVED_GO_HASH" ] || [ "$CURRENT_GO_HASH" != "$SAVED_GO_HASH" ]; then
  (
    cd go-server
    if [ "$SKIP_TEST" = false ]; then
      echo -e "${AMBER}  -> 运行 Go 单元测试 (go test ./...)...${NC}"
      go test ./...
    fi
    echo -e "${AMBER}  -> 编译单文件静态可执行程序 (CGO_ENABLED=0)...${NC}"
    CGO_ENABLED=0 go build -ldflags="-s -w" -o mingju-single-app .
  )
  chmod +x go-server/mingju-single-app
  printf '%s' "$CURRENT_GO_HASH" > go-server/.go-build-hash
  echo -e "${GREEN}  -> 编译完成: go-server/mingju-single-app ($(du -h go-server/mingju-single-app | awk '{print $1}'))${NC}"
else
  echo -e "${GREEN}  -> Go 源码与嵌入资源无变化，复用现有 go-server/mingju-single-app${NC}"
fi

# 5. 检查 .env 与 data 目录
echo -e "\n${CYAN}[5/6] 检查环境变量 (.env) 与数据目录...${NC}"
if [ -f "$HOME/.env" ]; then
  echo -e "${GREEN}  -> 检测到用户根目录配置: ~/.env${NC}"
elif [ -f ".env" ]; then
  echo -e "${GREEN}  -> 检测到项目目录已有 .env 配置文件${NC}"
else
  if [ -f ".env.example" ]; then
    cp .env.example .env
  else
    cat << 'EOF' > .env
URL=""
APP_URL=""
CLOUDFLARED_TUNNEL_TOKEN=""
TELEGRAM_BOT_TOKEN=""
ADMIN_USERNAMES="admin_username"
TELEGRAM_API_BASE=""
BOT_MODE="webhook"
WEBHOOK_URL=""
TELEGRAM_WEBHOOK_SECRET=""
ADMIN_API_SECRET=""
PORT=3000
HOST="0.0.0.0"
GO_ENV="production"
EOF
  fi
  echo -e "${AMBER}  -> 已生成 .env，请编辑填入 TELEGRAM_BOT_TOKEN、URL 及 ADMIN_API_SECRET${NC}"
fi

mkdir -p data
if [ ! -f "data/game_database.json" ]; then
  echo '{"profiles":{},"records":[],"authorizedPhones":[],"adminPhones":[],"revokedPhones":[],"adminLogs":[],"systemAnnouncements":[]}' > data/game_database.json
fi

PORT=$(read_port_from_env)

# 6. 启动/平滑重启纯 Go 守护服务 (清除任何历史 Node/PM2 残留)
echo -e "\n${CYAN}[6/6] 配置并启动 Go 单体守护服务 (端口 ${PORT})...${NC}"
if command -v pm2 >/dev/null 2>&1; then
  pm2 delete chess-server 2>/dev/null || true
fi

if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  SERVICE_FILE="/etc/systemd/system/guocui-chess.service"
  RUN_USER=$(id -un)
  $SUDO tee "$SERVICE_FILE" >/dev/null << EOF
[Unit]
Description=Guocui Chess Go Monolithic Fullstack Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RUN_USER}
WorkingDirectory=${SCRIPT_DIR}
ExecStart=${SCRIPT_DIR}/go-server/mingju-single-app
Restart=always
RestartSec=2
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
  if command -v lsof >/dev/null 2>&1; then
    OLD_PID=$(lsof -t -i:"$PORT" 2>/dev/null || true)
    if [ -n "$OLD_PID" ]; then
      $SUDO kill $OLD_PID 2>/dev/null || true
      sleep 1
    fi
  fi
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable guocui-chess >/dev/null 2>&1 || true
  $SUDO systemctl restart guocui-chess
  DAEMON_MODE="systemd (guocui-chess.service)"
else
  # 无 systemd 环境（如容器）降级为 nohup 守护循环
  if [ -f "$SCRIPT_DIR/.go_server.pid" ]; then
    OLD_GUARD_PID=$(cat "$SCRIPT_DIR/.go_server.pid" 2>/dev/null || true)
    [ -n "$OLD_GUARD_PID" ] && kill "$OLD_GUARD_PID" 2>/dev/null || true
  fi
  if command -v lsof >/dev/null 2>&1; then
    OLD_PID=$(lsof -t -i:"$PORT" 2>/dev/null || true)
    [ -n "$OLD_PID" ] && kill -9 $OLD_PID 2>/dev/null || true
  fi
  cat << 'EOF' > "$SCRIPT_DIR/.run_linux_guard.sh"
#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
while true; do
  ./go-server/mingju-single-app
  sleep 2
done
EOF
  chmod +x "$SCRIPT_DIR/.run_linux_guard.sh"
  nohup "$SCRIPT_DIR/.run_linux_guard.sh" > "$SCRIPT_DIR/go-server.log" 2>&1 &
  echo "$!" > "$SCRIPT_DIR/.go_server.pid"
  DAEMON_MODE="nohup 守护进程 (日志: ${SCRIPT_DIR}/go-server.log)"
fi

LAN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7}' | head -n 1 || hostname -I | awk '{print $1}')

echo -e "\n${GREEN}==================================================================${NC}"
echo -e "${GREEN}  🎉 国粹棋牌 (纯 Go 单体全栈) 已在 Linux 完成部署/增量更新！${NC}"
echo -e "${GREEN}  ⚙️  运行守护方式: ${DAEMON_MODE}${NC}"
echo -e "${GREEN}  🖥️  本机访问地址: http://127.0.0.1:${PORT}${NC}"
echo -e "${GREEN}  🏠 局域网访问:   http://${LAN_IP:-192.168.1.x}:${PORT}${NC}"
echo -e "${AMBER}  🛠️ 常用管理与更新指令:${NC}"
echo -e "     - 拉取更新重编: git pull && ./deploy_linux.sh"
echo -e "     - 强制重编 Go:  ./deploy_linux.sh --force-build"
echo -e "     - 强制更新前端: ./deploy_linux.sh --update-dist"
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  echo -e "     - 查看实时日志: sudo journalctl -u guocui-chess -f"
  echo -e "     - 重启/查看状态: sudo systemctl restart guocui-chess && sudo systemctl status guocui-chess"
else
  echo -e "     - 查看实时日志: tail -f ${SCRIPT_DIR}/go-server.log"
fi
echo -e "${GREEN}==================================================================${NC}"
