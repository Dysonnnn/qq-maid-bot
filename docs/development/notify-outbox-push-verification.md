# notify-outbox-push 功能验证记录

> 分支：`feat/notify-outbox-push`
> 需求文档：`docs/design/notification-outbox-push.md`
> 验证日期：2026-07-19
> 运行时：`runtime-bot2`（启动后 pid 19477，healthz `127.0.0.1:8797`，`NotificationWorker` 已启用）

## 背景

本分支实现「统一通知外接入与主动异常上报」：外部 / 运维通过一个独立 Python 脚本
`scripts/qq-maid-notify-push.py` 向 `notification_outbox` 表写一行，由运行中的 bot 经
`NotificationWorker` → `GatewayPushSink` 投递到 QQ。

Rust 侧**无需改动**即可端到端投递：

- `claim_due`（`storage/notification.rs:252-262`）只按 `status='pending' AND scheduled_at <= now` 筛选，不过滤 `source_type` / `kind` / `channel`。
- `GatewayPushSink::validate_qq_official_target`（`push.rs:247-271`）只校验 `platform=='qq_official'` 与 `account_id` 匹配；空 `account_id` 放行（用绑定账号）。
- `notification_outbox` 表（V1+V2）随 `APP_DB_FILE` 统一 migrate；脚本 `OUTBOX_COLUMNS` 与表列一致。

## 验证结果（端到端，真实 bot 运行）

| 需求 | 命令 | Outbox id | 终态 |
| --- | --- | --- | --- |
| R1 手动发消息 | `push --target-type private` | 19 | `sent` |
| R2 异常上报 · llm | `report --category llm --level error` | 20 | `sent`（`llm_alert`） |
| R2 异常上报 · anomaly | `report --category anomaly --level warn` | 21 | `sent`（`anomaly_report`） |

- Worker 周期日志均 `claimed=N sent=N failed=0 invalid_payload=0`。
- `scheduled_at` 均为 `+08:00` 整秒 RFC3339（claim 字典序比较要求，见需求文档 3.2）。
- `account_id` 留空即走绑定账号，投递成功。

## 如何获取私聊 openid（即 `--target-id`）

本地 `sessions` 表：`scope='private'` 的会话 → `user_id`（群聊在 `group_id`）。
当前 `runtime-bot2` 仅 1 条私聊会话，openid 即其 `user_id`。

> 注意：日志因网关 `mask_openid` 脱敏，**不含完整 openid**；`config/` 下只有
> `member_id_mapping.example.json`，无真实映射文件。因此群 openid 只能由用户直接提供。

## 本次会话另做的改动（本地，未提交）

`scripts/qq-maid-switch.sh` 的 `pull` 子命令新增两项（用户明确：仅本地使用，不提 PR）：

1. `validate_version_arg`：版本号格式校验，接受
   `v0.18.0` / `0.18.0` / `v0.16.0-linux-aarch64` / `qq-maid-bot-v0.18.0-linux-x86_64`；
   非法输入（`foobar`、`v0.20`）在联网前即 `die`。
   - 实现中曾踩坑：字符类漏写连字符导致 `linux-aarch64` 形式校验失败，已修正为 `[-0-9A-Za-z.]+`。
2. 下载前预检：`curl -fsSL --max-time 30 -r 0-0 -o /dev/null "${url}"` 只取首字节确认资产存在，
   404 时 `curl -f` 返回非 0 → `die "asset not found (404?)"`。避免无谓下载大文件后才发现链接不存在。
- 已用 `bash -n` 校验，并实测格式矩阵（非法版本联网前报错，合法版本进入预检）。

## 待跟进（未验证 / 待决策）

- [ ] **群推送** `--target-type group`：需用户提供群 openid（本地无群会话、日志脱敏、无映射文件）。
- [ ] **markdown 推送** `--message-type markdown --fallback-text ...`。
- [ ] **qq-maid-switch.sh 改动是否最终提交 / 提 PR**（当前本地保留，按用户要求不提）。
- [ ] 是否补 **Rust 侧 manual push 专用单测 / 集成测试**（当前仅 `todo` 来源测试，无 manual 专用测试）。

## 复现要点（脱敏）

```bash
cd /root/qq-maid-bot/runtime-bot2
set -a && . config/.env && set +a
# 取私聊 openid（不回显）
OPENID=$(python3 -c "import os,sqlite3;p=os.environ['APP_DB_FILE'];c=sqlite3.connect(p);\
r=c.execute(\"SELECT user_id FROM sessions WHERE scope='private' ORDER BY updated_at DESC LIMIT 1\").fetchone();\
print(r[0] if r else '')")
# push / report 示例
python3 /root/qq-maid-bot/scripts/qq-maid-notify-push.py push --target-type private --target-id "$OPENID" --text "hi" --message-type text
python3 /root/qq-maid-bot/scripts/qq-maid-notify-push.py report --target-type private --target-id "$OPENID" --category llm --level error --text "LLM 超时"
# 核对投递：worker 周期日志 claimed/sent，或查 notification_outbox 行 status
```
