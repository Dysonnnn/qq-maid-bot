#!/usr/bin/env bash
# qq-maid-bot 巡检守护脚本 —— 进程掉了就重新拉起。
#
# 场景：PRoot / Termux / 容器等无 systemd 的环境，无法用
# scripts/qq-maid-systemd.sh 生成的 `Restart=on-failure` 兜底；
# 此脚本作为最小可运行的替代方案。
#
# 两种运行模式：
#   1) daemon 模式（推荐，无外部依赖）：脚本自身作为长期进程，每 30s 巡检一次
#      ./bot-watchdog.sh daemon-start
#      ./bot-watchdog.sh daemon-stop
#      ./bot-watchdog.sh daemon-status
#   2) cron 模式（需要系统有 crontab）：每分钟 cron 触发 check
#      ./bot-watchdog.sh cron-install
#      ./bot-watchdog.sh cron-uninstall
#
# 通用子命令：
#   ./bot-watchdog.sh check    单次巡检（cron 模式下 cron 调这个）
#   ./bot-watchdog.sh status   打印当前状态和最近日志
#
# 环境变量：
#   QQ_MAID_INSTALL_DIR  安装目录，默认自动探测 runtime-bot2/release/qq-maid-bot-v*-linux-*
#   WATCHDOG_LOG         日志路径，默认 $INSTALL_DIR/logs/bot-watchdog.log
#   WATCHDOG_INTERVAL    daemon 模式的巡检间隔秒数，默认 30
#   WATCHDOG_COOLDOWN    两次重启之间的最小间隔秒数（防抖），默认 45
#   WATCHDOG_MAX_RESTARTS_10MIN  10 分钟内最多重启次数超过就冷却，默认 5
#   WATCHDOG_BACKOFF_MIN 触发冷却后暂停多少分钟，默认 15

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

detect_install_dir() {
    if [[ -n "${QQ_MAID_INSTALL_DIR:-}" ]]; then
        echo "$QQ_MAID_INSTALL_DIR"
        return
    fi
    find /root/qq-maid-bot/runtime-bot2/release -mindepth 1 -maxdepth 1 -type d \
        -name 'qq-maid-bot-v*-linux-*' 2>/dev/null | sort -V | tail -n1
}

INSTALL_DIR="$(detect_install_dir)"
if [[ -z "$INSTALL_DIR" || ! -d "$INSTALL_DIR" ]]; then
    echo "[watchdog] 找不到 install dir，退出" >&2
    exit 1
fi

BOTCTL="$INSTALL_DIR/botctl.sh"
PID_FILE="$INSTALL_DIR/run/qq-maid-bot.pid"
LOG_FILE="${WATCHDOG_LOG:-$INSTALL_DIR/logs/bot-watchdog.log}"
STATE_DIR="$INSTALL_DIR/run"
LAST_RESTART_FILE="$STATE_DIR/watchdog-last-restart"
RESTART_HISTORY_FILE="$STATE_DIR/watchdog-restart-history"
BACKOFF_UNTIL_FILE="$STATE_DIR/watchdog-backoff-until"

COOLDOWN="${WATCHDOG_COOLDOWN:-45}"
MAX_10MIN="${WATCHDOG_MAX_RESTARTS_10MIN:-5}"
BACKOFF_MIN="${WATCHDOG_BACKOFF_MIN:-15}"
INTERVAL="${WATCHDOG_INTERVAL:-30}"
DAEMON_PID_FILE="$STATE_DIR/watchdog-daemon.pid"

log() {
    local msg="$*"
    mkdir -p "$(dirname "$LOG_FILE")"
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg" >> "$LOG_FILE"
}

bot_running() {
    [[ -f "$PID_FILE" ]] || return 1
    local pid
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]] || return 1
    [[ -d "/proc/$pid" ]] || return 1
    # 校验是 qq-maid-bot 进程，不是 pid 复用
    local cmd
    cmd="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
    [[ "$cmd" == "qq-maid-bot" ]]
}

now_epoch() { date +%s; }

within_cooldown() {
    [[ -f "$LAST_RESTART_FILE" ]] || return 1
    local last
    last="$(cat "$LAST_RESTART_FILE" 2>/dev/null || echo 0)"
    local now delta
    now="$(now_epoch)"
    delta=$((now - last))
    [[ $delta -lt $COOLDOWN ]]
}

in_backoff() {
    [[ -f "$BACKOFF_UNTIL_FILE" ]] || return 1
    local until now
    until="$(cat "$BACKOFF_UNTIL_FILE" 2>/dev/null || echo 0)"
    now="$(now_epoch)"
    [[ $now -lt $until ]]
}

record_restart() {
    local now
    now="$(now_epoch)"
    echo "$now" > "$LAST_RESTART_FILE"
    echo "$now" >> "$RESTART_HISTORY_FILE"
    # 只保留最近 20 条历史
    if [[ -f "$RESTART_HISTORY_FILE" ]]; then
        tail -n 20 "$RESTART_HISTORY_FILE" > "$RESTART_HISTORY_FILE.tmp"
        mv "$RESTART_HISTORY_FILE.tmp" "$RESTART_HISTORY_FILE"
    fi
}

restart_count_last_10min() {
    [[ -f "$RESTART_HISTORY_FILE" ]] || { echo 0; return; }
    local now cutoff count=0
    now="$(now_epoch)"
    cutoff=$((now - 600))
    while IFS= read -r ts; do
        [[ -n "$ts" && "$ts" =~ ^[0-9]+$ ]] || continue
        [[ $ts -ge $cutoff ]] && count=$((count + 1))
    done < "$RESTART_HISTORY_FILE"
    echo "$count"
}

cmd_check() {
    mkdir -p "$STATE_DIR"
    if bot_running; then
        return 0
    fi

    if in_backoff; then
        local until
        until="$(cat "$BACKOFF_UNTIL_FILE" 2>/dev/null || echo 0)"
        log "bot down 但在 backoff 期内（until=$(date -d "@$until" '+%H:%M:%S' 2>/dev/null || echo "$until")），跳过"
        return 0
    fi

    if within_cooldown; then
        log "bot down 但距离上次重启不足 ${COOLDOWN}s，跳过"
        return 0
    fi

    local count
    count="$(restart_count_last_10min)"
    if [[ $count -ge $MAX_10MIN ]]; then
        local backoff_until=$(( $(now_epoch) + BACKOFF_MIN * 60 ))
        echo "$backoff_until" > "$BACKOFF_UNTIL_FILE"
        log "10 分钟内重启 $count 次超阈值 $MAX_10MIN，进入 ${BACKOFF_MIN}min backoff"
        return 0
    fi

    log "bot down，尝试拉起（10min 内已重启 $count 次）"
    if "$BOTCTL" start >> "$LOG_FILE" 2>&1; then
        record_restart
        log "botctl.sh start 返回 0"
    else
        record_restart
        log "botctl.sh start 失败（exit $?）"
    fi
}

cmd_status() {
    echo "install_dir : $INSTALL_DIR"
    echo "pid file    : $PID_FILE"
    echo "log         : $LOG_FILE"
    if bot_running; then
        local pid
        pid="$(cat "$PID_FILE")"
        echo "bot state   : running (pid $pid)"
    else
        echo "bot state   : DOWN"
    fi
    if [[ -f "$LAST_RESTART_FILE" ]]; then
        local last
        last="$(cat "$LAST_RESTART_FILE")"
        echo "last restart: $(date -d "@$last" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$last")"
    fi
    if in_backoff; then
        local until
        until="$(cat "$BACKOFF_UNTIL_FILE")"
        echo "backoff     : until $(date -d "@$until" '+%H:%M:%S' 2>/dev/null || echo "$until")"
    fi
    echo "restarts/10min: $(restart_count_last_10min)"
    echo
    echo '--- last 15 log lines ---'
    tail -n 15 "$LOG_FILE" 2>/dev/null || echo '(no log yet)'
}

CRON_TAG="# qq-maid-bot-watchdog"
CRON_LINE="* * * * * $SCRIPT_DIR/bot-watchdog.sh check >/dev/null 2>&1 $CRON_TAG"

cmd_cron_install() {
    if ! command -v crontab >/dev/null 2>&1; then
        echo "系统没有 crontab 命令，请改用 daemon 模式：$0 daemon-start" >&2
        exit 1
    fi
    local existing
    existing="$(crontab -l 2>/dev/null || true)"
    if echo "$existing" | grep -Fq "$CRON_TAG"; then
        echo "已安装过 watchdog crontab，跳过"
        crontab -l | grep -F "$CRON_TAG"
        return
    fi
    { echo "$existing"; echo "$CRON_LINE"; } | crontab -
    echo "已装入 crontab：$CRON_LINE"
}

cmd_cron_uninstall() {
    if ! command -v crontab >/dev/null 2>&1; then
        echo "系统没有 crontab 命令" >&2
        return
    fi
    local existing
    existing="$(crontab -l 2>/dev/null || true)"
    if ! echo "$existing" | grep -Fq "$CRON_TAG"; then
        echo "没有 watchdog crontab，无需卸载"
        return
    fi
    echo "$existing" | grep -Fv "$CRON_TAG" | crontab -
    echo "已从 crontab 移除"
}

daemon_alive() {
    [[ -f "$DAEMON_PID_FILE" ]] || return 1
    local pid
    pid="$(cat "$DAEMON_PID_FILE" 2>/dev/null || true)"
    [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]] || return 1
    [[ -d "/proc/$pid" ]]
}

cmd_daemon_run() {
    # 长期运行的巡检循环。通常由 daemon-start 通过 nohup 后台化调用，不直接执行。
    mkdir -p "$STATE_DIR"
    echo "$$" > "$DAEMON_PID_FILE"
    log "watchdog daemon started pid=$$ interval=${INTERVAL}s"
    trap 'log "watchdog daemon exit sig"; rm -f "$DAEMON_PID_FILE"; exit 0' TERM INT
    while true; do
        cmd_check || log "check 异常 exit=$?"
        sleep "$INTERVAL"
    done
}

cmd_daemon_start() {
    mkdir -p "$STATE_DIR"
    if daemon_alive; then
        echo "watchdog daemon 已在运行 pid=$(cat "$DAEMON_PID_FILE")"
        return
    fi
    # 起后台进程；nohup + setsid 保证脱离父终端
    nohup setsid "$SCRIPT_DIR/bot-watchdog.sh" daemon-run \
        >> "$LOG_FILE" 2>&1 < /dev/null &
    disown
    sleep 1
    if daemon_alive; then
        echo "watchdog daemon 已启动 pid=$(cat "$DAEMON_PID_FILE") interval=${INTERVAL}s"
        echo "日志：$LOG_FILE"
    else
        echo "watchdog daemon 启动失败，看 $LOG_FILE" >&2
        exit 1
    fi
}

cmd_daemon_stop() {
    if ! daemon_alive; then
        echo "watchdog daemon 未运行"
        rm -f "$DAEMON_PID_FILE"
        return
    fi
    local pid
    pid="$(cat "$DAEMON_PID_FILE")"
    kill "$pid" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
        [[ -d "/proc/$pid" ]] || break
        sleep 1
    done
    if [[ -d "/proc/$pid" ]]; then
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$DAEMON_PID_FILE"
    echo "watchdog daemon 已停止 (pid=$pid)"
}

cmd_daemon_status() {
    if daemon_alive; then
        echo "watchdog daemon : running (pid=$(cat "$DAEMON_PID_FILE"), interval=${INTERVAL}s)"
    else
        echo "watchdog daemon : NOT RUNNING"
    fi
}

case "${1:-check}" in
    check)           cmd_check ;;
    status)          cmd_status; echo; cmd_daemon_status ;;
    daemon-run)      cmd_daemon_run ;;
    daemon-start)    cmd_daemon_start ;;
    daemon-stop)     cmd_daemon_stop ;;
    daemon-status)   cmd_daemon_status ;;
    cron-install)    cmd_cron_install ;;
    cron-uninstall)  cmd_cron_uninstall ;;
    *)
        echo "用法: $0 {check|status|daemon-start|daemon-stop|daemon-status|cron-install|cron-uninstall}" >&2
        exit 2
        ;;
esac
