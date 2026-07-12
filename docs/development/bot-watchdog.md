# bot-watchdog：无 systemd 环境的进程守护

`scripts/bot-watchdog.sh` 是一个**外挂式**的巡检守护脚本，在 PRoot / Termux / 容器等**没有 systemd**的环境里替代 `Restart=on-failure`，把 bot 崩了自动拉起来这件事补齐。

## 为什么需要这个脚本

仓库里已经有几种"让 bot 常驻"相关的东西，但都有各自的边界：

| 方案 | 覆盖的事情 | 用不了的场景 |
|---|---|---|
| `scripts/qq-maid-systemd.sh` / `runtime-bot2/autostart-install.sh` | 生成 systemd unit，`Restart=on-failure` + `RestartSec=5s` | **PRoot / Termux 里 `/proc/1` 不是 systemd**，unit 装了没人拉起 |
| `botctl.sh start` | `nohup ... &` 后台启动，写 pid 文件 | 自身不带 respawn 循环，进程退出就是退出 |
| `botmon.sh` | 每 5min 采样 uptime / rss / heartbeat 指标 | 只观测不干预，不会重启 |
| `qq-maid-healthcheck.sh` | 读日志判断健康 | 只读，不重启 |

结果就是：**任何"gateway 收到 5xx / DNS 失败 / TCP reset 时被外层错误处理判定为 fatal"（见 issue #2）的场景下，进程 exit 之后完全没人管。** bot-watchdog.sh 填这个坑。

## 两种运行模式

### daemon 模式（推荐，零外部依赖）

脚本自己作为一个长期存活的进程，每 `WATCHDOG_INTERVAL`（默认 30s）巡检一次。

```bash
scripts/bot-watchdog.sh daemon-start    # 起一次
scripts/bot-watchdog.sh daemon-status
scripts/bot-watchdog.sh daemon-stop
```

优点：不依赖 systemd / cron / 任何系统级服务，PRoot / Termux 直通。
限制：watchdog 自己**不会跨机器重启存活**——Android 重启、Termux 被杀之后需要重新 `daemon-start`。可以挂进 `~/.bashrc` 或 `botctl.sh start` 之类的固定入口。

### cron 模式（有 crontab 的环境）

```bash
scripts/bot-watchdog.sh cron-install     # 装 * * * * * check
scripts/bot-watchdog.sh cron-uninstall
```

crontab 每分钟触发一次 `check` 子命令。**PRoot 里默认没有 `crontab` 二进制**，脚本会检测并提示改用 daemon 模式。

两种模式**互斥使用**即可，都跑没意义。

## 通用子命令

- `check` —— 单次巡检；bot 掉了就调 `botctl.sh start`
- `status` —— 打印 bot 和 daemon 双状态 + 最近 15 行日志
- `daemon-run` —— 内部实现，通常不直接调用，`daemon-start` 通过 nohup+setsid 调它

## 防抖与冷却

生产上"崩了就拉"最怕死循环。脚本内置三级保护：

1. **两次重启之间强制 `WATCHDOG_COOLDOWN`（默认 45s）间隔**——避免拉起还没起稳就又判死
2. **10 分钟内重启次数 ≥ `WATCHDOG_MAX_RESTARTS_10MIN`（默认 5）时进入 backoff**——认为 bot 处于持续崩溃状态，短期拉起无意义
3. **backoff 期 `WATCHDOG_BACKOFF_MIN` 分钟（默认 15）内跳过所有重启**，让日志保留崩溃现场供人工排查

冷却期间 `status` 会显示 `backoff: until HH:MM:SS`。

## 环境变量参考

| 变量 | 默认 | 说明 |
|---|---|---|
| `QQ_MAID_INSTALL_DIR` | 自动探测 `runtime-bot2/release/qq-maid-bot-v*-linux-*` 里最新的目录 | 安装目录（含 `botctl.sh`、`run/qq-maid-bot.pid`、`logs/`） |
| `WATCHDOG_LOG` | `$INSTALL_DIR/logs/bot-watchdog.log` | 巡检日志路径 |
| `WATCHDOG_INTERVAL` | `30` | daemon 模式的巡检间隔秒数 |
| `WATCHDOG_COOLDOWN` | `45` | 两次重启之间的最小间隔（秒） |
| `WATCHDOG_MAX_RESTARTS_10MIN` | `5` | 触发 backoff 的重启次数阈值 |
| `WATCHDOG_BACKOFF_MIN` | `15` | 触发 backoff 后暂停巡检的分钟数 |

## 状态文件

daemon / 巡检状态存放在 `$INSTALL_DIR/run/` 下，都是纯文本：

- `watchdog-daemon.pid` —— daemon 模式当前 pid
- `watchdog-last-restart` —— 最近一次重启的 unix epoch
- `watchdog-restart-history` —— 最近 20 次重启的 epoch（用于 10min 计数）
- `watchdog-backoff-until` —— 处于 backoff 时的解冻 epoch，不 backoff 时不存在

`daemon-stop` 时不会清 last-restart / history 文件，方便下次启动继承冷却窗口。

## 什么时候不该用这个脚本

- 环境有可用的 systemd（Linux 服务器 / WSL2 systemd 启用）—— 直接跑 `scripts/qq-maid-systemd.sh install`，用 `Restart=on-failure` 是更标准的做法
- 已有外部编排（k8s / docker restart 策略 / supervisord / pm2）—— 让编排层负责重启

**bot-watchdog.sh 是"没得选的时候能兜底"的方案，不是"随处都用"的方案。**

## 关联 issue

- **#2**（gateway 遇到瞬时故障 fatal 退出）—— 本脚本是外部规避方案；真正的修复应该是 gateway 层加通用重试兜底，让进程根本不因为上游 5xx / DNS 失败而退出
- **`scripts/qq-maid-systemd.sh`** —— 有 systemd 环境下的对照实现，两者互补
