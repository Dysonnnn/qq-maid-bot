#!/usr/bin/env python3
"""qq-maid-notify-push.py —— 统一通知外接入的独立推送接口。

所有外部 / 运维侧「让机器人发消息」「主动上报异常」都走本脚本：
它直接向 Notification Outbox 表写一行，由运行中的 bot 进程内
NotificationWorker 经 GatewayPushSink 投递到 QQ。当前不存在可让外部直接
触发推送的 HTTP 接口，写 Outbox 表是唯一路径。

权威设计：qq-maid-core/README.md ### 统一通知接入
需求文档：docs/design/notification-outbox-push.md

子命令：
  push    让机器人发一条消息
  report  主动上报 LLM / 其他异常（推给 owner）

依赖：仅标准库 + sqlite3，无需第三方包。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sqlite3
import sys
from datetime import datetime, timedelta, timezone

# 统一时区：与 Rust 侧 now_iso_cn() 一致，+08:00、整秒、RFC3339。
CST = timezone(timedelta(hours=8))

DEFAULT_PLATFORM = "qq_official"
DEFAULT_CHANNEL = "push"
DEFAULT_DB = "data/storage/app.db"  # 相对 runtime/ 工作目录；可被 APP_DB_FILE 覆盖

# 表列（含 V2 平台/账号列）。INSERT 时这些列必须非空。
OUTBOX_COLUMNS = (
    "source_type", "source_id", "dedupe_key", "target_type", "target_id",
    "platform", "channel", "kind", "payload_json", "scheduled_at",
    "status", "attempts", "max_attempts", "created_at", "updated_at",
    "account_id",
)


def now_iso_cn() -> str:
    """生成 +08:00 整秒 RFC3339 时间戳，与 Rust now_iso_cn() 同格式。"""
    return datetime.now(CST).strftime("%Y-%m-%dT%H:%M:%S+08:00")


def resolve_db_path(cli_db: str | None) -> str:
    """库路径优先级：--db > APP_DB_FILE 环境变量 > 默认相对路径。"""
    if cli_db:
        return cli_db
    return os.environ.get("APP_DB_FILE", DEFAULT_DB)


def sha1_short(*parts: str) -> str:
    h = hashlib.sha1()
    for p in parts:
        h.update(p.encode("utf-8"))
    return h.hexdigest()[:16]


def require_non_empty(value: str | None, flag: str) -> str:
    if not value:
        sys.exit(f"error: {flag} 不能为空")
    return value


def build_payload(message_type: str, text: str, fallback_text: str | None) -> str:
    """构造 worker 识别的 payload：要求 message_type 与 text 非空。"""
    message_type = require_non_empty(message_type, "--message-type")
    text = require_non_empty(text, "--text")
    payload: dict[str, str] = {"message_type": message_type, "text": text}
    if fallback_text:
        payload["fallback_text"] = fallback_text
    return json.dumps(payload, ensure_ascii=False)


def insert_task(db_path: str, row: dict[str, str]) -> int:
    """写一行 Outbox 任务。返回新行 id；并发冲突靠 busy_timeout 退避。"""
    conn = sqlite3.connect(db_path)
    try:
        conn.execute("PRAGMA busy_timeout=5000")
        placeholders = ", ".join("?" for _ in OUTBOX_COLUMNS)
        cols = ", ".join(OUTBOX_COLUMNS)
        values = [row[c] for c in OUTBOX_COLUMNS]
        cur = conn.execute(
            f"INSERT INTO notification_outbox ({cols}) VALUES ({placeholders})",
            values,
        )
        conn.commit()
        return int(cur.lastrowid)
    except sqlite3.IntegrityError as exc:
        sys.exit(f"error: 写入 Outbox 失败（dedupe_key 冲突或字段约束）: {exc}")
    except sqlite3.OperationalError as exc:
        sys.exit(f"error: 打开/写入数据库失败（路径或表不存在？）: {db_path}: {exc}")
    finally:
        conn.close()


def make_row(
    *,
    source_type: str,
    source_id: str,
    dedupe_key: str,
    target_type: str,
    target_id: str,
    platform: str,
    account_id: str | None,
    channel: str,
    kind: str,
    payload_json: str,
    scheduled_at: str,
    max_attempts: int,
) -> dict[str, str]:
    ts = now_iso_cn()
    return {
        "source_type": source_type,
        "source_id": source_id,
        "dedupe_key": dedupe_key,
        "target_type": target_type,
        "target_id": target_id,
        "platform": platform,
        "account_id": account_id or "",
        "channel": channel,
        "kind": kind,
        "payload_json": payload_json,
        "scheduled_at": scheduled_at,
        "status": "pending",
        "attempts": "0",
        "max_attempts": str(max_attempts),
        "created_at": ts,
        "updated_at": ts,
    }


def add_target_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("--platform", default=DEFAULT_PLATFORM,
                   help="投递平台，默认 qq_official（当前仅此值被网关接受）")
    p.add_argument("--account-id", default=None,
                   help="账号 openid，需与网关绑定账号一致；可空")
    p.add_argument("--target-type", required=True, choices=("private", "group"),
                   help="目标类型：private=私聊，group=群")
    p.add_argument("--target-id", required=True,
                   help="QQ 用户 openid 或群 openid")
    p.add_argument("--db", default=None,
                   help="APP_DB_FILE 路径；默认取环境变量 APP_DB_FILE 或 data/storage/app.db")
    p.add_argument("--max-attempts", type=int, default=5,
                   help="最大投递重试次数，默认 5")


def cmd_push(args: argparse.Namespace) -> None:
    target_type = require_non_empty(args.target_type, "--target-type")
    target_id = require_non_empty(args.target_id, "--target-id")
    text = require_non_empty(args.text, "--text")
    scheduled_at = args.scheduled_at or now_iso_cn()
    payload_json = build_payload(args.message_type, text, args.fallback_text)

    dedupe_key = args.dedupe_key or (
        f"manual:{target_type}:{target_id}:"
        f"{sha1_short(text, scheduled_at, args.message_type)}"
    )
    row = make_row(
        source_type=args.source_type,
        source_id=f"{target_type}:{target_id}",
        dedupe_key=dedupe_key,
        target_type=target_type,
        target_id=target_id,
        platform=args.platform,
        account_id=args.account_id,
        channel=DEFAULT_CHANNEL,
        kind=args.kind,
        payload_json=payload_json,
        scheduled_at=scheduled_at,
        max_attempts=args.max_attempts,
    )
    row_id = insert_task(resolve_db_path(args.db), row)
    print(json.dumps(
        {"ok": True, "id": row_id, "dedupe_key": dedupe_key,
         "kind": args.kind, "target": f"{target_type}:{target_id}"},
        ensure_ascii=False,
    ))


def cmd_report(args: argparse.Namespace) -> None:
    target_type = require_non_empty(args.target_type, "--target-type")
    target_id = require_non_empty(args.target_id, "--target_id")
    text = require_non_empty(args.text, "--text")

    kind = "llm_alert" if args.category == "llm" else "anomaly_report"
    # 异常上报的 payload：把级别与类别带进标题，便于 owner 一眼分辨。
    title = f"[{args.level.upper()}] {args.category} 异常"
    payload_text = f"{title}\n{text}"
    payload_json = build_payload("text", payload_text, None)

    dedupe_key = args.dedupe_key or (
        f"system:{args.category}:{sha1_short(text, now_iso_cn())}"
    )
    row = make_row(
        source_type=args.source_type,
        source_id=f"{args.category}",
        dedupe_key=dedupe_key,
        target_type=target_type,
        target_id=target_id,
        platform=args.platform,
        account_id=args.account_id,
        channel=DEFAULT_CHANNEL,
        kind=kind,
        payload_json=payload_json,
        scheduled_at=now_iso_cn(),
        max_attempts=args.max_attempts,
    )
    row_id = insert_task(resolve_db_path(args.db), row)
    print(json.dumps(
        {"ok": True, "id": row_id, "dedupe_key": dedupe_key,
         "kind": kind, "target": f"{target_type}:{target_id}"},
        ensure_ascii=False,
    ))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="统一通知外接入：向 notification_outbox 写推送任务，"
                    "由运行中的 bot 经 QQ 网关投递。",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_push = sub.add_parser("push", help="让机器人发一条消息")
    add_target_args(p_push)
    p_push.add_argument("--message-type", default="text",
                        choices=("text", "markdown"), help="消息类型，默认 text")
    p_push.add_argument("--text", required=True, help="消息正文")
    p_push.add_argument("--fallback-text", default=None, help="markdown 失败时的纯文本兜底")
    p_push.add_argument("--source-type", default="manual", help="业务来源，默认 manual")
    p_push.add_argument("--kind", default="manual_push", help="通知类型标签，默认 manual_push")
    p_push.add_argument("--scheduled-at", default=None,
                        help="计划投递时间，RFC3339 +08:00；默认现在")
    p_push.add_argument("--dedupe-key", default=None, help="幂等键；不传则按内容生成")
    p_push.set_defaults(func=cmd_push)

    p_report = sub.add_parser("report", help="主动上报 LLM / 其他异常")
    add_target_args(p_report)
    p_report.add_argument("--category", default="anomaly",
                          choices=("llm", "anomaly"),
                          help="异常类别：llm / anomaly，决定 kind")
    p_report.add_argument("--level", default="error",
                          choices=("info", "warn", "error"), help="级别，默认 error")
    p_report.add_argument("--text", required=True, help="异常描述")
    p_report.add_argument("--source-type", default="system", help="业务来源，默认 system")
    p_report.add_argument("--dedupe-key", default=None, help="幂等键；不传则按内容生成")
    p_report.set_defaults(func=cmd_report)

    return parser


def main() -> None:
    args = build_parser().parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
