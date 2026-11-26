#!/data/data/com.termux/files/usr/bin/bash
# ==============================================================================
# 🀄 国粹棋牌全功能服务 - Android Termux 纯 Go 单体全栈一键部署 / 增量更新脚本
# 适用环境: Android 手机原生 Termux (直接 git clone 后运行即可，无需 Node.js / 容器)
# 架构特性:
#   - 100% 纯 Go 单体全栈服务端 (//go:embed all:dist 内嵌前端与全部音频资源)
#   - 零 Node.js、零 npm、零 PM2 依赖，内存占用约 15~30MB，秒级交叉/原生编译
#   - 智能对比 Go 源码与 dist/ 指纹，无变更跳过重复编译
#   - 自动按 ETag 拉取 GitHub Releases 最新 dist.tar.gz 并嵌入单二进制
#   - 保持已有 Cloudflare Tunnel 隧道不断线，仅热重启 Go 后端进程
# 可选参数:
#   --force-build  强制重新编译 Go 单体二进制
#   --update-dist  强制重新检查并拉取 GitHub Releases 最新 dist.tar.gz
#   --restart-all  强制重建 tmux 会话（同时重启 Go 服务与隧道）
# ==============================================================================

set -e

GREEN='\033[0;32m'
AMBER='\033[1;33m'
CYAN='\033[0;36m'
RED='\033[0;31m'
NC='\033[0m'

FORCE_BUILD=false
UPDATE_DIST=false
RESTART_ALL=false

for arg in "$@"; do
  case "$arg" in
    --force-build|--rebuild) FORCE_BUILD=true ;;
    --update-dist) UPDATE_DIST=true ;;
    --restart-all) RESTART_ALL=true ;;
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

echo -e "${AMBER}==================================================================${NC}"
echo -e "${AMBER}  📱 Android Termux 纯 Go 单体全栈部署 (零 Node.js · 秒级编译)${NC}"
echo -e "${AMBER}==================================================================${NC}"

if [ -z "$PREFIX" ] || [[ "$PREFIX" != *"com.termux"* ]]; then
  echo -e "${RED}[提示] 当前似乎不在 Termux 终端中。若是 Linux 电脑或云服务器，请改用 deploy_linux.sh！${NC}"
fi

# 1. 唤醒锁
echo -e "\n${CYAN}[1/6] 申请 Termux 唤醒锁...${NC}"
if command -v termux-wake-lock >/dev/null 2>&1; then
  termux-wake-lock 2>/dev/null || true
  echo -e "${GREEN}  -> 已激活 termux-wake-lock 唤醒守护${NC}"
else
  echo -e "${AMBER}  -> 未检测到 termux-wake-lock，请在系统设置中关闭 Termux 电池优化${NC}"
fi

# 2. 按需安装 Termux 原生 Go 工具链与隧道组件
echo -e "\n${CYAN}[2/6] 检测 Termux 原生软件包 (golang / cloudflared / tmux)...${NC}"
PKG_CHECKS=(
  "go:golang"
  "git:git"
  "curl:curl"
  "jq:jq"
  "tmux:tmux"
  "lsof:lsof"
  "tar:tar"
  "cloudflared:cloudflared"
)
MISSING_PKGS=()
for entry in "${PKG_CHECKS[@]}"; do
  cmd="${entry%%:*}"
  pkg="${entry##*:}"
  if ! command -v "$cmd" >/dev/null 2>&1 && ! dpkg -s "$pkg" >/dev/null 2>&1; then
    MISSING_PKGS+=("$pkg")
  fi
done

if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
  echo -e "${AMBER}  -> 缺少软件包: ${MISSING_PKGS[*]}，正在按需安装...${NC}"
  pkg update -y
  pkg install -y "${MISSING_PKGS[@]}"
  pkg clean >/dev/null 2>&1 || true
  echo -e "${GREEN}  -> 缺失软件包安装完成，并已清理 pkg 缓存${NC}"
else
  echo -e "${GREEN}  -> 所有必备软件包均已安装，跳过 pkg update / pkg install${NC}"
fi
echo -e "${GREEN}  -> Go: $(go version)${NC}"
if command -v cloudflared >/dev/null 2>&1; then
  echo -e "${GREEN}  -> cloudflared: $(cloudflared --version | head -n 1)${NC}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# 3. 同步前端静态包 dist/ (零 Node.js 直接拉取 GitHub Releases dist.tar.gz)
echo -e "\n${CYAN}[3/6] 检测前端静态资源 (dist/index.html)...${NC}"
CURRENT_FRONTEND_HASH=$(compute_frontend_hash)
SAVED_FRONTEND_HASH=""
[ -f "dist/.frontend-hash" ] && SAVED_FRONTEND_HASH=$(cat "dist/.frontend-hash" 2>/dev/null || true)

NEED_DIST_CHECK=false
if [ "$UPDATE_DIST" = true ] || [ ! -f "dist/index.html" ]; then
  NEED_DIST_CHECK=true
elif [ -n "$SAVED_FRONTEND_HASH" ] && [ "$CURRENT_FRONTEND_HASH" != "$SAVED_FRONTEND_HASH" ]; then
  echo -e "${AMBER}  -> 检测到前端源码较上次部署有更新，检查是否有新的 dist.tar.gz 发布包...${NC}"
  NEED_DIST_CHECK=true
elif [ -z "$SAVED_FRONTEND_HASH" ] && [ -f "dist/index.html" ]; then
  NEWER_SRC=$(find index.html vite.config.ts server_url.txt src public -type f -newer dist/index.html 2>/dev/null | head -n 1 || true)
  if [ -n "$NEWER_SRC" ]; then
    echo -e "${AMBER}  -> 检测到前端源码比现有 dist/ 更新，检查是否有新的 dist.tar.gz 发布包...${NC}"
    NEED_DIST_CHECK=true
  fi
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
      echo -e "${AMBER}  -> 远端 dist-latest 发布包版本与本地一致 (ETag 未变更)，跳过重复下载。${NC}"
      DIST_UPDATED=true
    else
      echo -e "${AMBER}  -> 正在检查并下载最新前端静态包 dist.tar.gz...${NC}"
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
        echo -e "${GREEN}  -> 远端前端静态包 dist.tar.gz 下载并解压成功！${NC}"
        DIST_UPDATED=true
      else
        rm -f dist.tar.gz
        echo -e "${AMBER}  -> 远端 dist-latest 暂不可用（可能为私有仓库、Actions 尚未发布或首次推送），启用本地离线兜底...${NC}"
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
      echo -e "${GREEN}  -> 已从 go-server/dist 恢复前端静态资源（零 Node.js）！${NC}"
    elif [ -f "prebuilt/dist-core.tar.gz" ] && tar -tzf prebuilt/dist-core.tar.gz >/dev/null 2>&1; then
      rm -rf dist
      mkdir -p dist
      tar -xzf prebuilt/dist-core.tar.gz
      if [ -d "public" ]; then
        cp -r public/. dist/
      fi
      printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
      echo -e "${GREEN}  -> 已启用仓库内置预编译前端包 prebuilt/dist-core.tar.gz + public/ 资源（零 Node.js）！${NC}"
    elif command -v npm >/dev/null 2>&1; then
      echo -e "${AMBER}  -> 检测到本地 npm，兜底执行 Vite 构建...${NC}"
      npm install --no-audit --no-fund
      npm run build
      mkdir -p dist
      printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
    fi
  fi
else
  mkdir -p dist
  [ -z "$SAVED_FRONTEND_HASH" ] && printf '%s' "$CURRENT_FRONTEND_HASH" > dist/.frontend-hash
  echo -e "${GREEN}  -> 前端静态包 dist/index.html 已是最新，跳过下载${NC}"
fi

if [ ! -f "dist/index.html" ]; then
  echo -e "${RED}[错误] 缺少 dist/index.html，无法嵌入 Go 单二进制。请确认仓库 Actions 已生成 dist-latest 或存在 prebuilt/dist-core.tar.gz${NC}"
  exit 1
fi

# 4. 同步 dist -> go-server/dist 并增量编译 Go 单体二进制
echo -e "\n${CYAN}[4/6] 嵌入静态资源并编译 Go 单体全栈二进制...${NC}"
mkdir -p go-server/dist
find go-server/dist -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true
cp -r dist/* go-server/dist/

CURRENT_GO_HASH=$(compute_go_hash)
SAVED_GO_HASH=""
[ -f "go-server/.go-build-hash" ] && SAVED_GO_HASH=$(cat "go-server/.go-build-hash" 2>/dev/null || true)

if [ "$FORCE_BUILD" = true ] || [ ! -x "go-server/mingju-single-app" ] || [ -z "$SAVED_GO_HASH" ] || [ "$CURRENT_GO_HASH" != "$SAVED_GO_HASH" ]; then
  echo -e "${AMBER}  -> 正在编译纯 Go 单二进制 (go-server/mingju-single-app)...${NC}"
  (
    cd go-server
    CGO_ENABLED=0 go build -ldflags="-s -w" -o mingju-single-app .
  )
  chmod +x go-server/mingju-single-app
  printf '%s' "$CURRENT_GO_HASH" > go-server/.go-build-hash
  echo -e "${GREEN}  -> 编译完成: go-server/mingju-single-app ($(du -h go-server/mingju-single-app | awk '{print $1}'))${NC}"
else
  echo -e "${GREEN}  -> Go 源码与嵌入资源无变化，复用现有 go-server/mingju-single-app${NC}"
fi

# 5. 初始化 Termux 根目录 ~/.env 与 data 目录
echo -e "\n${CYAN}[5/6] 检查环境变量 (优先 Termux 根目录 ~/.env) 与数据目录...${NC}"
TERMUX_ENV="$HOME/.env"
LOCAL_ENV="$SCRIPT_DIR/.env"

if [ -f "$TERMUX_ENV" ]; then
  echo -e "${GREEN}  -> 已检测到 Termux 根目录配置: ~/.env${NC}"
elif [ -f "$LOCAL_ENV" ]; then
  echo -e "${GREEN}  -> 已检测到项目目录配置: $LOCAL_ENV${NC}"
  echo -e "${AMBER}  -> 提示: 建议执行 mv \"$LOCAL_ENV\" \"$TERMUX_ENV\" 移至 Termux 根目录，删库重拉也不会丢失配置${NC}"
else
  if [ -f ".env.example" ]; then
    cp .env.example "$TERMUX_ENV"
  else
    cat << 'EOF' > "$TERMUX_ENV"
URL=""
APP_URL=""
CLOUDFLARED_TUNNEL_TOKEN=""
CLOUDFLARED_PROTOCOL="http2"
CLOUDFLARED_EDGE_IP="4"
CLOUDFLARED_HA_CONNECTIONS="2"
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
  echo -e "${AMBER}  -> 已在 Termux 根目录生成配置文件: ~/.env${NC}"
  echo -e "${AMBER}  -> 请执行 nano ~/.env 填写 CLOUDFLARED_TUNNEL_TOKEN、URL 与机器人密钥${NC}"
fi

mkdir -p data
if [ ! -f "data/game_database.json" ]; then
  echo '{"profiles":{},"records":[],"authorizedPhones":[],"adminPhones":[],"revokedPhones":[],"adminLogs":[],"systemAnnouncements":[]}' > data/game_database.json
fi

PORT=$(read_port_from_env)

# 6. 使用 tmux 启动/平滑重启纯 Go 服务与隧道
echo -e "\n${CYAN}[6/6] 配置并启动 tmux 常驻守护 (chess-native)...${NC}"

cat << 'EOF' > "$SCRIPT_DIR/.run_termux_server.sh"
#!/data/data/com.termux/files/usr/bin/bash
termux-wake-lock 2>/dev/null || true
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
while true; do
  echo "[$(date '+%F %T')] 🚀 启动国粹棋牌 Go 单体全栈服务端 (./go-server/mingju-single-app)..."
  ./go-server/mingju-single-app
  echo "[$(date '+%F %T')] ⚠️ Go 服务端退出，2 秒后自动拉起..."
  sleep 2
done
EOF
chmod +x "$SCRIPT_DIR/.run_termux_server.sh"

OLD_TUNNEL_HASH=""
[ -f "$SCRIPT_DIR/.run_termux_tunnel.sh" ] && OLD_TUNNEL_HASH=$(calc_text_hash < "$SCRIPT_DIR/.run_termux_tunnel.sh")

cat << 'EOF' > "$SCRIPT_DIR/.run_termux_tunnel.sh"
#!/data/data/com.termux/files/usr/bin/bash
termux-wake-lock 2>/dev/null || true
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 按与 Go 服务端一致的优先级加载环境变量 (Termux 根目录 ~/.env 优先)
for env_file in "$SCRIPT_DIR/.env" "$SCRIPT_DIR/../.env" "$HOME/.env"; do
  if [ -f "$env_file" ]; then
    set -a
    . "$env_file"
    set +a
  fi
done

PORT="${PORT:-3000}"
TOKEN="${CLOUDFLARED_TUNNEL_TOKEN:-$TUNNEL_TOKEN}"
CF_PROTO="${CLOUDFLARED_PROTOCOL:-http2}"
CF_EDGE_IP="${CLOUDFLARED_EDGE_IP:-4}"
CF_HA="${CLOUDFLARED_HA_CONNECTIONS:-2}"

if [ -n "$TOKEN" ]; then
  while true; do
    echo "[$(date '+%F %T')] 🌐 读取 ~/.env Token 启动 Cloudflare Tunnel (协议: ${CF_PROTO}, IPv${CF_EDGE_IP}, 连接数: ${CF_HA})..."
    cloudflared tunnel --edge-ip-version "$CF_EDGE_IP" --protocol "$CF_PROTO" --ha-connections "$CF_HA" run --token "$TOKEN"
    echo "[$(date '+%F %T')] ⚠️ 隧道断开，3 秒后自动重连..."
    sleep 3
  done
elif [ -f "$HOME/.cloudflared/config.yml" ]; then
  while true; do
    echo "[$(date '+%F %T')] 🌐 启动配置文件模式 Cloudflare Tunnel (协议: ${CF_PROTO}, IPv${CF_EDGE_IP}, 连接数: ${CF_HA})..."
    cloudflared tunnel --edge-ip-version "$CF_EDGE_IP" --protocol "$CF_PROTO" --ha-connections "$CF_HA" run
    echo "[$(date '+%F %T')] ⚠️ 隧道断开，3 秒后自动重连..."
    sleep 3
  done
else
  echo "[提示] 未在 ~/.env 中检测到 CLOUDFLARED_TUNNEL_TOKEN，且不存在 ~/.cloudflared/config.yml。"
  echo "请编辑 ~/.env 填入 CLOUDFLARED_TUNNEL_TOKEN=\"你的Token\" 后执行："
  echo "  ./deploy_termux_native.sh --restart-all"
  echo "或直接在此窗口运行临时测试域名："
  echo "  cloudflared tunnel --edge-ip-version 4 --protocol http2 --url http://127.0.0.1:${PORT}"
  exec bash
fi
EOF
chmod +x "$SCRIPT_DIR/.run_termux_tunnel.sh"
NEW_TUNNEL_HASH=$(calc_text_hash < "$SCRIPT_DIR/.run_termux_tunnel.sh")

if [ "$RESTART_ALL" = false ] && tmux has-session -t chess-native 2>/dev/null && [ "$OLD_TUNNEL_HASH" = "$NEW_TUNNEL_HASH" ]; then
  echo -e "${GREEN}  -> 检测到隧道会话已在运行，仅热重启 Go 单体后端服务（保持隧道不断线）...${NC}"
  if command -v lsof >/dev/null 2>&1; then
    OLD_PID=$(lsof -t -i:"$PORT" 2>/dev/null || true)
    if [ -n "$OLD_PID" ]; then
      kill $OLD_PID 2>/dev/null || true
      sleep 1
      STILL_PID=$(lsof -t -i:"$PORT" 2>/dev/null || true)
      [ -n "$STILL_PID" ] && kill -9 $STILL_PID 2>/dev/null || true
    fi
  fi
  if tmux list-windows -t chess-native -F '#{window_name}' 2>/dev/null | grep -qx 'server'; then
    tmux respawn-window -k -t chess-native:server "bash \"$SCRIPT_DIR/.run_termux_server.sh\"" 2>/dev/null || true
  else
    tmux new-window -t chess-native -n server "bash \"$SCRIPT_DIR/.run_termux_server.sh\"" 2>/dev/null || true
  fi
else
  if command -v lsof >/dev/null 2>&1; then
    OLD_PID=$(lsof -t -i:"$PORT" 2>/dev/null || true)
    [ -n "$OLD_PID" ] && kill -9 $OLD_PID 2>/dev/null || true
  fi
  tmux kill-session -t chess-native 2>/dev/null || true
  tmux new-session -d -s chess-native -n server "bash \"$SCRIPT_DIR/.run_termux_server.sh\""
  tmux new-window -t chess-native -n tunnel "bash \"$SCRIPT_DIR/.run_termux_tunnel.sh\""
fi

HEALTH_OK=false
for _try in 1 2 3 4 5; do
  if curl -fsS --connect-timeout 2 "http://127.0.0.1:${PORT}/api/health" >/dev/null 2>&1; then
    HEALTH_OK=true
    break
  fi
  sleep 1
done
if [ "$HEALTH_OK" = true ]; then
  echo -e "${GREEN}  -> 本地 Go 服务健康检查通过 (http://127.0.0.1:${PORT}/api/health)${NC}"
else
  echo -e "${RED}  -> [警告] 端口 ${PORT} 尚未检测到健康响应，请查看服务端输出:${NC}"
  tmux capture-pane -pt chess-native:server -S -15 2>/dev/null || true
fi

LAN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7}' | head -n 1 || true)

echo -e "\n${GREEN}==================================================================${NC}"
echo -e "${GREEN}  🎉 国粹棋牌 (纯 Go 单体全栈) 已在 Termux 部署/增量更新完成！${NC}"
echo -e "${GREEN}  📱 手机本机访问:   http://127.0.0.1:${PORT}${NC}"
echo -e "${GREEN}  🏠 局域网直连对战: http://${LAN_IP:-192.168.1.x}:${PORT}${NC}"
echo -e "${AMBER}  🛠️ 日常守护与更新指令:${NC}"
echo -e "     - 代码更新增量刷新: git pull && ./deploy_termux_native.sh"
echo -e "     - 强制重编 Go 后端: ./deploy_termux_native.sh --force-build"
echo -e "     - 强制重拉前端包:   ./deploy_termux_native.sh --update-dist"
echo -e "     - 进入实时控制台:   tmux attach -t chess-native"
echo -e "     - 切换窗口(服务/隧道): Ctrl+b 后按 n"
echo -e "     - 退出面板保持后台: Ctrl+b 后按 d"
echo -e "     - 查看隧道连线机房: tmux capture-pane -pt chess-native:tunnel -S -50 | grep location"
echo -e "${GREEN}==================================================================${NC}"
