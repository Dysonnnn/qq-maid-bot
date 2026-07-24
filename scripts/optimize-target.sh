#!/usr/bin/env bash
# 一键优化 Cargo target/ 构建目录体积。
# 主要依赖 cargo-sweep 清理不再需要的缓存产物；未安装时会提示自动安装。
#
# 用法：
#   bash scripts/optimize-target.sh            # 默认一键优化（清理已卸载依赖产物 + 展示前后体积）
#   bash scripts/optimize-target.sh size       # 仅展示 target/ 各层占用
#   bash scripts/optimize-target.sh sweep      # 清理当前 lockfile 中已不再安装的依赖产物
#   bash scripts/optimize-target.sh sweep-time 30   # 清理 30 天前的产物
#   bash scripts/optimize-target.sh clean      # 全量 cargo clean（下次编译需重头来）
#   bash scripts/optimize-target.sh clean-dev  # 只清 debug 产物，保留 release
#   bash scripts/optimize-target.sh clean-release  # 只清 release 产物，保留 debug
#   bash scripts/optimize-target.sh --install  # 自动安装 cargo-sweep 后执行默认优化
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_DIR}"

AUTO_INSTALL=0
if [[ "${1:-}" == "--install" ]]; then
    AUTO_INSTALL=1
    shift || true
fi

ACTION="${1:-optimize}"
SWEEP_DAYS="${2:-30}"

# 展示 target/ 体积分布，便于判断优化效果。
show_size() {
    if [[ ! -d target ]]; then
        echo "target/ 目录不存在，无需清理。"
        return 0
    fi
    echo "== target/ 体积分布 =="
    du -sh target 2>/dev/null || true
    for p in target/*; do
        [[ -d "${p}" ]] || continue
        printf '  %-28s %s\n' "$(basename "${p}")" "$(du -sh "${p}" 2>/dev/null | cut -f1)"
    done
    if [[ -d target/debug/deps ]]; then
        echo "== 占用最大的 10 个 debug 依赖产物 =="
        du -sh target/debug/deps/* 2>/dev/null | sort -rh | head -10 || true
    fi
}

# 确保 cargo-sweep 可用；缺失时按 AUTO_INSTALL 决定是否自动安装。
ensure_sweep() {
    if command -v cargo-sweep >/dev/null 2>&1; then
        return 0
    fi
    if cargo sweep --help >/dev/null 2>&1; then
        return 0
    fi
    echo "未检测到 cargo-sweep。"
    if [[ "${AUTO_INSTALL}" -eq 1 ]]; then
        echo "正在安装 cargo-sweep ..."
        cargo install cargo-sweep
    else
        echo "请先安装：cargo install cargo-sweep"
        echo "或重新运行：bash scripts/optimize-target.sh --install"
        return 1
    fi
}

run_sweep() {
    ensure_sweep || return 1
    echo "== 执行 cargo sweep：$* =="
    # cargo sweep 必须在 cargo 项目根目录运行，已在脚本开头 cd 到 REPO_DIR。
    cargo sweep "$@"
}

case "${ACTION}" in
    size)
        show_size
        ;;
    sweep)
        run_sweep --installed
        ;;
    sweep-time)
        run_sweep --time "${SWEEP_DAYS}"
        ;;
    clean)
        echo "== 全量 cargo clean =="
        cargo clean
        ;;
    clean-dev)
        echo "== cargo clean --profile dev =="
        cargo clean --profile dev
        ;;
    clean-release)
        echo "== cargo clean --profile release =="
        cargo clean --profile release
        ;;
    optimize)
        echo "== 优化前 =="
        show_size
        if run_sweep --installed; then
            echo "== 优化后 =="
            show_size
            echo "提示：日常开发用 'cargo check' 替代 'cargo build' 可显著减少产物；"
            echo "      如需进一步压缩，可配置 sccache 或调整 [profile.dev] 的 debug 级别。"
        fi
        ;;
    *)
        echo "未知动作：${ACTION}"
        echo "可用：size | sweep | sweep-time <days> | clean | clean-dev | clean-release | optimize"
        exit 1
        ;;
esac
