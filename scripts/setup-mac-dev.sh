#!/usr/bin/env bash
# ArcReel macOS 本地开发环境一键安装 + 启动
# Usage:
#   bash scripts/setup-mac-dev.sh
#   TARGET_DIR=/Users/liuzhe/ai/ArcReel bash scripts/setup-mac-dev.sh
set -euo pipefail

TARGET_DIR="${TARGET_DIR:-/Users/liuzhe/ai/ArcReel}"
REPO_URL="${REPO_URL:-https://github.com/ArcReel/ArcReel.git}"
BACKEND_PORT="${BACKEND_PORT:-1241}"
FRONTEND_PORT="${FRONTEND_PORT:-5173}"
LOG_DIR="${TARGET_DIR}/.local-dev-logs"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERR>\033[0m %s\n' "$*" >&2; exit 1; }

require_macos() {
  [[ "$(uname -s)" == "Darwin" ]] || die "此脚本仅适用于 macOS。Linux 请参考 README / deploy/docker compose。"
}

ensure_homebrew() {
  if command -v brew >/dev/null 2>&1; then
    return
  fi
  info "安装 Homebrew..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  # shellcheck disable=SC1091
  if [[ -x /opt/homebrew/bin/brew ]]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
  elif [[ -x /usr/local/bin/brew ]]; then
    eval "$(/usr/local/bin/brew shellenv)"
  fi
  command -v brew >/dev/null 2>&1 || die "Homebrew 安装后仍不可用，请手动安装后重试。"
}

ensure_brew_pkg() {
  local pkg="$1"
  if brew list --formula "$pkg" >/dev/null 2>&1; then
    return
  fi
  info "brew install ${pkg}"
  brew install "$pkg"
}

ensure_node() {
  if command -v node >/dev/null 2>&1; then
    local major minor
    major="$(node -p 'process.versions.node.split(".")[0]')"
    minor="$(node -p 'process.versions.node.split(".")[1]')"
    if (( major > 20 || (major == 20 && minor >= 19) )); then
      return
    fi
    warn "Node $(node -v) 过低，需要 >= 20.19.0，尝试升级..."
  fi
  ensure_brew_pkg node
  command -v node >/dev/null 2>&1 || die "未找到 node，请安装 Node.js >= 20.19.0"
}

ensure_pnpm() {
  if command -v pnpm >/dev/null 2>&1; then
    return
  fi
  if command -v corepack >/dev/null 2>&1; then
    info "通过 corepack 启用 pnpm"
    corepack enable
    corepack prepare pnpm@10.33.2 --activate
  else
    ensure_brew_pkg pnpm
  fi
  command -v pnpm >/dev/null 2>&1 || die "pnpm 安装失败"
}

ensure_uv() {
  if command -v uv >/dev/null 2>&1; then
    return
  fi
  info "安装 uv..."
  curl -LsSf https://astral.sh/uv/install.sh | sh
  export PATH="${HOME}/.local/bin:${PATH}"
  command -v uv >/dev/null 2>&1 || die "uv 安装失败"
}

ensure_ffmpeg() {
  if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
    return
  fi
  ensure_brew_pkg ffmpeg
}

clone_or_update_repo() {
  if [[ -d "${TARGET_DIR}/.git" ]]; then
    info "仓库已存在，拉取最新代码: ${TARGET_DIR}"
    git -C "${TARGET_DIR}" fetch --all --prune
    git -C "${TARGET_DIR}" pull --ff-only || warn "git pull 失败，继续使用现有代码"
    return
  fi

  info "克隆仓库到 ${TARGET_DIR}"
  mkdir -p "$(dirname "${TARGET_DIR}")"
  git clone "${REPO_URL}" "${TARGET_DIR}"
}

setup_project() {
  cd "${TARGET_DIR}"

  if [[ ! -f .env ]]; then
    info "创建 .env"
    cp .env.example .env
  fi

  info "安装 Python 依赖 (uv sync)"
  uv sync

  info "数据库迁移"
  uv run alembic upgrade head

  info "安装前端依赖 (pnpm install)"
  (cd frontend && pnpm install)
}

stop_existing() {
  if [[ -f "${LOG_DIR}/backend.pid" ]]; then
    local old_pid
    old_pid="$(cat "${LOG_DIR}/backend.pid")"
    if kill -0 "${old_pid}" 2>/dev/null; then
      info "停止旧后端进程 (pid=${old_pid})"
      kill "${old_pid}" 2>/dev/null || true
      sleep 1
    fi
  fi
  if [[ -f "${LOG_DIR}/frontend.pid" ]]; then
    local old_pid
    old_pid="$(cat "${LOG_DIR}/frontend.pid")"
    if kill -0 "${old_pid}" 2>/dev/null; then
      info "停止旧前端进程 (pid=${old_pid})"
      kill "${old_pid}" 2>/dev/null || true
      sleep 1
    fi
  fi
}

start_services() {
  mkdir -p "${LOG_DIR}"
  stop_existing

  info "启动后端 :${BACKEND_PORT}"
  nohup uv run uvicorn server.app:app \
    --reload --reload-dir server --reload-dir lib \
    --port "${BACKEND_PORT}" \
    >"${LOG_DIR}/backend.log" 2>&1 &
  echo $! >"${LOG_DIR}/backend.pid"

  info "启动前端 :${FRONTEND_PORT}"
  nohup pnpm --dir frontend dev --host 127.0.0.1 --port "${FRONTEND_PORT}" \
    >"${LOG_DIR}/frontend.log" 2>&1 &
  echo $! >"${LOG_DIR}/frontend.pid"

  info "等待服务就绪..."
  local i
  for i in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${BACKEND_PORT}/health" >/dev/null 2>&1 \
      && curl -fsS "http://127.0.0.1:${FRONTEND_PORT}/" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done

  if ! curl -fsS "http://127.0.0.1:${BACKEND_PORT}/health" >/dev/null 2>&1; then
    warn "后端未在预期时间内就绪，查看日志: ${LOG_DIR}/backend.log"
    tail -20 "${LOG_DIR}/backend.log" || true
    die "后端启动失败"
  fi
  if ! curl -fsS "http://127.0.0.1:${FRONTEND_PORT}/" >/dev/null 2>&1; then
    warn "前端未在预期时间内就绪，查看日志: ${LOG_DIR}/frontend.log"
    tail -20 "${LOG_DIR}/frontend.log" || true
    die "前端启动失败"
  fi
}

print_summary() {
  local auth_user auth_pass
  auth_user="$(grep -E '^AUTH_USERNAME=' "${TARGET_DIR}/.env" | cut -d= -f2- || echo admin)"
  auth_pass="$(grep -E '^AUTH_PASSWORD=' "${TARGET_DIR}/.env" | cut -d= -f2- || true)"

  cat <<EOF

========================================
 ArcReel 本地开发环境已启动
========================================
  前端:  http://localhost:${FRONTEND_PORT}
  后端:  http://localhost:${BACKEND_PORT}
  登录:  ${auth_user} / ${auth_pass:-<首次启动后见 .env 中 AUTH_PASSWORD>}

  日志:  ${LOG_DIR}/backend.log
         ${LOG_DIR}/frontend.log

  停止:  kill \$(cat ${LOG_DIR}/backend.pid) \$(cat ${LOG_DIR}/frontend.pid)

  设置页: http://localhost:${FRONTEND_PORT}/app/settings
========================================
EOF
}

main() {
  require_macos
  ensure_homebrew
  ensure_node
  ensure_pnpm
  ensure_uv
  ensure_ffmpeg
  clone_or_update_repo
  setup_project
  start_services
  print_summary
}

main "$@"
