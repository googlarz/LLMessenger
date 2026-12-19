#!/usr/bin/env python3
"""
Telegram adapter for LLMessenger.
Reads NDJSON from stdin, writes NDJSON to stdout.
"""
import os
import sys
import json
import asyncio
import sqlite3
from datetime import datetime, timezone
from telethon import TelegramClient
from telethon.errors import SessionPasswordNeededError

def ts(dt) -> str:
    """Convert datetime to ISO8601 UTC string."""
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.isoformat().replace("+00:00", "Z")

async def handle_fetch(app: TelegramClient, req: dict) -> dict:
    mode = req.get("mode", "count")
    limit = req.get("limit", 50)
    since = None
    if mode == "time":
        since = datetime.fromisoformat(req["since"].replace("Z", "+00:00")).replace(tzinfo=None)

    # Bound time-mode history scans even when every message is recent.
    per_dialog_limit = 1000 if since else limit

    conversations = []

    async for dialog in app.iter_dialogs():
        # Fast-path: skip dialogs with no activity since `since`.
        if since and dialog.date:
            top_date = dialog.date
            top_date = top_date.replace(tzinfo=None) if top_date.tzinfo else top_date
            if top_date < since:
                continue

        messages = []

        async for msg in app.iter_messages(dialog.entity, limit=per_dialog_limit):
            if since:
                msg_date = msg.date.replace(tzinfo=None) if msg.date.tzinfo else msg.date
                if msg_date < since:
                    break
            # msg.message is the plain text; msg.text would add markdown markers.
            if not msg.message:
                continue
            sender = msg.sender
            sender_name = (
                getattr(sender, "first_name", None)
                or getattr(sender, "title", None)
                or (dialog.name if msg.post else None)
                or "Unknown"
            )
            messages.append({
                "id":        str(msg.id),
                "sender":    sender_name,
                "text":      msg.message,
                "timestamp": ts(msg.date),
                "isFromMe":  bool(msg.out)
            })

        if not messages:
            continue

        conversations.append({
            "id":       str(dialog.id),
            "name":     dialog.name or str(dialog.id),
            "type":     "dm" if dialog.is_user else "group",
            "messages": messages
        })

    return {"conversations": conversations}

def set_aside_pyrogram_session(session_path: str) -> bool:
    """Earlier versions of this adapter used Pyrogram, whose session file has
    the same name but a different format. Move such a file out of the way so
    the user signs in again instead of hitting a database error."""
    path = f"{session_path}.session"
    if not os.path.exists(path):
        return False
    con = sqlite3.connect(path)
    try:
        tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    finally:
        con.close()
    if "peers" not in tables or "entities" in tables:
        return False
    os.replace(path, f"{path}.pyrogram-backup")
    return True

async def handle_send(app: TelegramClient, req: dict) -> dict:
    cid_str = str(req["conversation_id"]).strip()
    if not cid_str.lstrip("-").isdigit():
        raise ValueError(f"Invalid conversation_id format: {cid_str!r}")
    cid = int(cid_str)
    # parse_mode=None sends the text exactly as typed.
    await app.send_message(cid, req["text"], parse_mode=None)
    return {"success": True}

async def stdin_lines():
    """Yield stdin lines without blocking the event loop, so Telethon can keep
    its connection alive while the adapter waits for the next request."""
    loop = asyncio.get_running_loop()
    while True:
        line = await loop.run_in_executor(None, sys.stdin.readline)
        if not line:
            return
        yield line


def respond(req, result):
    if isinstance(req, dict) and "id" in req:
        result["id"] = req["id"]
    print(json.dumps(result), flush=True)


async def handle_auth_loop(app: TelegramClient):
    """Serve auth_* actions on a connected-but-unauthorized client, then return."""
    async for raw_line in stdin_lines():
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as e:
            print(json.dumps({"success": False, "error": f"invalid JSON: {e}"}), flush=True)
            continue

        action = req.get("action")
        try:
            if action == "auth_send_code":
                phone = req["phone"]
                sent = await app.send_code_request(phone)
                result = {"success": True, "phone_code_hash": sent.phone_code_hash}
            elif action == "auth_sign_in":
                phone          = req["phone"]
                phone_code_hash = req["phone_code_hash"]
                code           = req["code"]
                try:
                    await app.sign_in(phone, code, phone_code_hash=phone_code_hash)
                    result = {"success": True}
                    respond(req, result)
                    return  # session established — exit auth loop
                except SessionPasswordNeededError:
                    result = {"success": False, "needs_2fa": True}
            elif action == "auth_check_password":
                await app.sign_in(password=req["password"])
                result = {"success": True}
                respond(req, result)
                return  # session established — exit auth loop
            else:
                result = {"success": False, "error": f"unknown auth action: {action}"}
        except Exception as e:
            result = {"success": False, "error": str(e)}

        respond(req, result)


async def command_loop(app: TelegramClient):
    """Read newline-delimited JSON requests from stdin, dispatch, write replies."""
    async for raw_line in stdin_lines():
        line = raw_line.strip()
        if not line:
            continue
        req = {}
        try:
            req = json.loads(line)
            action = req.get("action")
            if action == "fetch":
                result = await handle_fetch(app, req)
            elif action == "send":
                result = await handle_send(app, req)
            elif action == "health":
                result = {"status": "ok"}
            else:
                result = {"error": f"unknown action: {action}"}
        except Exception as e:
            result = {"error": str(e)}

        respond(req, result)


async def main():
    # Read init line
    init_line = sys.stdin.readline().strip()
    if not init_line:
        print(json.dumps({"success": False, "error": "no init received"}), flush=True)
        return

    try:
        init = json.loads(init_line)
    except json.JSONDecodeError as e:
        print(json.dumps({"success": False, "error": f"invalid init JSON: {e}"}), flush=True)
        return
    cfg = init.get("config", {})
    api_id       = int(cfg["api_id"])
    api_hash     = cfg["api_hash"]
    session_path = cfg.get("session_path", "telegram_session")

    set_aside_pyrogram_session(session_path)

    app = TelegramClient(session_path, api_id, api_hash)
    await app.connect()
    try:
        if await app.is_user_authorized():
            print(json.dumps({"success": True}), flush=True)
        else:
            print(json.dumps({"success": True, "needs_auth": True}), flush=True)
            await handle_auth_loop(app)
        await command_loop(app)
    finally:
        await app.disconnect()

if __name__ == "__main__":
    asyncio.run(main())
