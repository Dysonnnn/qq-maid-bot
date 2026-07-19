# CLAUDE.md（Claude Code 个人/进度入口）

本文件供 Claude Code 自动加载，承载跨 Agent 的进度上下文；项目级硬约束见 `AGENTS.md`，请勿在本文件写入项目规则。

## 进度跟随方式（跨 Agent 共享）

任务进度统一用 **GitHub Issue** 跟踪，双方 Agent（CodeBuddy / Claude）都通过 `gh` 读写，是唯一的 Agent 中立存储：

```bash
gh issue view 7 --repo Dysonnnn/qq-maid-bot      # 查看 notify-outbox-push 跟进
gh issue edit 7 --repo Dysonnnn/qq-maid-bot ...  # 更新勾选框 / 正文
```

> 私人仓库：`Dysonnnn/qq-maid-bot`（`origin` 远程）。`gh` 已登录账号 `Dysonnnn`，有 `repo` scope。
> 注意 GitHub API 直连偶发 TLS 超时，建/改 issue 优先用 `gh api` REST 端点（如 `gh api -X PATCH /repos/Dysonnnn/qq-maid-bot/issues/7 -f body=...`）。

## 当前进行中：notify-outbox-push（分支 feat/notify-outbox-push）

需求文档 `docs/design/notification-outbox-push.md`。外部脚本 `scripts/qq-maid-notify-push.py` 向 `notification_outbox` 写行，bot 经 Worker→Sink 投递到 QQ。

- ✅ 已验证（真实 bot 运行于 runtime-bot2）：R1 手动发消息、R2 异常上报 llm、R2 异常上报 anomaly，均 `sent`。
- ⬜ 待补：群推送 `--target-type group`（需群 openid）、markdown 推送、switch.sh 改动是否提交、Rust manual push 测试。
- 详细记录：`docs/development/notify-outbox-push-verification.md`（已提交到本分支）。
- 跟进 Issue：`Dysonnnn/qq-maid-bot` **#7**。

## 其他本地约定

- `scripts/qq-maid-switch.sh` 的 `pull` 改动（版本号格式校验 + 下载前首字节预检）按用户要求仅本地保留，未提交。
- 日志脱敏：网关不记录完整 openid；私聊 openid 来自本地 `sessions` 表 `scope='private' → user_id`。
