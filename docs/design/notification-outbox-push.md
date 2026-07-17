# 需求文档：统一通知外接入与主动异常上报

> 状态：草稿（需求跟进中）
> 关联 PR：[#349 refactor(notification): 收敛统一通知接入边界](https://github.com/kuliantnt/qq-maid-bot/pull/349)
> 权威设计入口：`qq-maid-core/README.md` → `### 统一通知接入`
> 落地脚本：`scripts/qq-maid-notify-push.py`

## 1. 背景

Notification Outbox 已经是业务生产者与平台投递之间的**唯一主动推送边界**（见 PR #349 收敛结果）。业务模块只负责判断是否通知、生成内容快照并调用 `NotificationOutboxStore::upsert` / `cancel_by_source`；通知层（`NotificationWorker`）按 `scheduled_at` 领取、`PushSink` 投递、记录重试与终态，不反查任何业务表。

PR #349 只改了 4 个文件，把 RSS、Todo 单次提醒、Todo 每日提醒统一收敛到这套 Outbox 模型：

- `README.md`（+1/−1）：根 README 主动推送说明
- `qq-maid-core/README.md`（+19/−1）：`统一通知接入` 段落，明确字段语义、状态流转、去重键、新业务接入示例与非目标
- `qq-maid-core/src/app/workers.rs`（+1/−3）：Worker 接线
- `qq-maid-core/src/runtime/todo_reminder.rs`（+159/−257）：每日提醒改为入队而非直投

`notification_outbox` 表（V1 建表 + V2 平台/账号列）已在 `qq-maid-core/src/storage/notification.rs` 落地，随 `APP_DB_FILE` 在进程启动时统一 migrate。

## 2. 需求

### R1 — 独立的推送接口（让机器人发消息）

**问题**：当前没有可供外部直接调用、让机器人发消息的接口。HTTP 层只注册了 `/healthz`、`/console/`、`/api/v1/markdown/render`（见 `qq-maid-core/src/http/routes.rs`），`/v1/respond` 等历史路由已移除（返回 404）。业务生产者（RSS/Todo）是在进程内直接 `upsert` 到 Outbox，外部无法复用。

**结论**：唯一可行的「独立接口」就是**直接写 `notification_outbox` 表的一行**，由运行中的 `NotificationWorker` 经 `GatewayPushSink` → QQ 官方 HTTP API 投递。因此本需求的交付物是一个**独立的 Python 脚本**，作为外部/运维统一调用入口。

**验收**：
- 运行中的 bot（且网关已 bind）能在数十秒内把该行投递出去；
- bot 未运行或网关未绑定时，行停留在 `pending`，待 worker 领取后补投（不丢）。

### R2 — LLM / 其他异常的主动上报

**问题**：LLM 调用失败、上游 429/5xx、provider 协议错误、本地请求构造错误、进程 panic、磁盘/迁移异常等，目前只进日志，不会主动推送给 owner。

**方案**：脚本提供 `report` 子命令，把异常以 `source_type=system`、`kind=llm_alert` / `anomaly_report` 写入 Outbox，复用同一投递链路推给 owner 的私聊/群。Rust 侧后续可在异常捕获点直接 `upsert` 同一张表（或调用本脚本），本需求先交付脚本侧入口。

**验收**：
- 一条 `report` 调用能生成一条 owner 可收到的异常推送；
- 同一异常在短时间内重复上报命中同一 `dedupe_key`，不刷屏（幂等）。

### R3 — 独立的 SQLite 表

**问题**：通知是否需要独立存储，而不是塞进业务表或另起一套立即发送系统？

**结论**：PR #349 已落地 `notification_outbox`（独立表，V1+V2）。本需求**不新建表**，所有外部推送与异常上报都写这张表，`scheduled_at` 一律走统一任务模型（立即通知也写成「当前时间附近」的任务，不拆第二套系统）。

## 3. 设计

### 3.1 脚本：`scripts/qq-maid-notify-push.py`

单一入口、子命令式，所有外部推送都走它：

- `push`：让机器人发一条消息。
  - 必填：`--target-type`（`private`/`group`）、`--target-id`（QQ openid / group openid）、`--text`。
  - 可选：`--platform`（默认 `qq_official`）、`--account-id`、`--message-type`（`text`/`markdown`，默认 `text`）、`--fallback-text`、`--source-type`（默认 `manual`）、`--kind`（默认 `manual_push`）、`--scheduled-at`（RFC3339 `+08:00`，默认现在）、`--max-attempts`（默认 5）、`--dedupe-key`（不传则按内容+时间生成）。
- `report`：主动上报异常。
  - 必填：`--target-type`、`--target-id`、`--text`。
  - 可选：`--category`（`llm`/`anomaly`，决定 `kind`）、`--level`（`info`/`warn`/`error`，进 payload 标题）、`--source-type`（默认 `system`）。

### 3.2 字段映射（与 `validate_upsert` 对齐）

| Outbox 列 | 来源 |
| --- | --- |
| `source_type` | `push`→`manual`；`report`→`system`（可覆盖） |
| `source_id` | `{target_type}:{target_id}` 或异常类别 |
| `dedupe_key` | 不传时：`push`→`manual:{target_type}:{target_id}:{sha1(text+now)}`；`report`→`system:{category}:{sha1(text+now)}`（UNIQUE 约束，幂等） |
| `target_type` | `private` / `group` |
| `target_id` | QQ openid / group openid |
| `platform` | `qq_official`（V2 列，必填非空） |
| `account_id` | 可选；与网关绑定账号一致 |
| `channel` | `push` |
| `kind` | `push`→`manual_push`；`report`→`llm_alert` / `anomaly_report` |
| `payload_json` | `{"message_type","text","fallback_text?"}`（worker `deliver` 要求 `message_type` 与 `text` 非空） |
| `scheduled_at` | `+08:00` RFC3339 整秒，如 `2026-07-17T14:30:00+08:00` |
| `status` | `pending` |
| `attempts` / `max_attempts` | `0` / 默认 `5` |
| `created_at` / `updated_at` | 同 `scheduled_at` 时区格式 |

> 时区必须为 `+08:00`：`claim_due` 对 `scheduled_at` 做**字典序**比较，非 `+08:00` 的时间串会导致领取/排序错乱。

### 3.3 并发与一致性

- 写库前 `PRAGMA busy_timeout=5000`，用单条事务 `INSERT`；与 bot 进程内的 SQLx 连接池共享同一 SQLite 文件，靠 SQLite 锁而非应用层协调。
- 默认库路径：环境变量 `APP_DB_FILE`；缺失时回退 `data/storage/app.db`（相对 `runtime/` 工作目录）。脚本应在 `runtime/` 目录下或显式传 `--db` 绝对路径执行。
- 不依赖、不修改 bot 进程；bot 停机时行自然停留在 `pending`。

## 4. 边界 / 非目标

- **不新增 HTTP 路由**：保持 `qq-maid-core/README.md` 的约束（Rust HTTP 只保留运维/控制台/Markdown 预览）。外部推送通过写 Outbox 表实现，而非暴露推送 API。
- **不修改 `NotificationWorker`**：不往 worker 里加业务分支；新来源只生产 Outbox 任务，投递/重试/终态由既有 worker 负责。
- **平台限制**：`GatewayPushSink` 当前只接受 `qq_official`，`wechat_service` 与其他 platform 被硬拒，OneBot 尚无生产 sink。本脚本只产出 `qq_official` 行；多平台/多渠道路由留待真实需求。
- **不做用户级推送偏好 / 重复提醒 / 历史归档策略中心**：这些只在 `target/channel/kind/payload` 周围留扩展边界（见 README）。

## 5. 风险

| 风险 | 缓解 |
| --- | --- |
| 与 bot 进程并发写同一 SQLite 文件 | `busy_timeout` + 事务；SQLite 原生锁 |
| bot 未运行 / 网关未 bind | 行停留 `pending`，worker 领取后补投；脚本退出码不依赖投递成功 |
| `dedupe_key` 冲突 | 默认按内容+时间生成稳定键；UNIQUE 冲突时脚本报错退出，不静默吞 |
| 时区写错导致领取错乱 | 强制 `+08:00` 整秒格式 |
| payload 缺 `message_type`/`text` | 脚本构造时强制非空，缺失即报错 |

## 6. 后续（待真实需求立项）

- Rust 侧异常捕获点（LLM crate、Core 启动/migrate、panic hook）直接 `upsert` 同一张表，或复用本脚本作为进程外入口。
- 用户级推送偏好、多渠道路由、历史归档按 README 边界扩展。
- 若需定时执行 Tool/命令类主动推送，单独立项设计执行模型、权限与限流（README 已声明非目标）。
