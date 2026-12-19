"""Unit tests for the Telegram adapter. Run: .venv/bin/python -m unittest test_adapter"""
from contextlib import redirect_stdout
import io
import json
import os
import sqlite3
import tempfile
import unittest
from unittest.mock import AsyncMock, patch
from datetime import datetime, timezone
from types import SimpleNamespace as NS

import adapter


def dt(day, hour=12):
    return datetime(2026, 1, day, hour, tzinfo=timezone.utc)


class FakeClient:
    def __init__(self, dialogs=None, history=None):
        self.dialogs = dialogs or []
        self.history = history or {}
        self.sent = []

    async def iter_dialogs(self):
        for d in self.dialogs:
            yield d

    async def iter_messages(self, entity, limit=None):
        for m in self.history[entity][:limit]:
            yield m

    async def send_message(self, entity, text, parse_mode=()):
        self.sent.append((entity, text, parse_mode))


def msg(id, text, date, sender=None, post=False, out=False):
    return NS(id=id, message=text, date=date, sender=sender, post=post, out=out)


def dialog(id, name, date, is_user):
    return NS(id=id, name=name, date=date, is_user=is_user, entity=id)


class FetchTests(unittest.IsolatedAsyncioTestCase):
    async def test_count_mode_maps_dialogs_and_messages(self):
        client = FakeClient(
            dialogs=[dialog(42, "Ann", dt(5), True), dialog(-1001, "Team", dt(4), False)],
            history={
                42: [msg(2, "hi", dt(5), NS(first_name="Ann")), msg(1, "", dt(4), NS(first_name="Ann"))],
                -1001: [msg(9, "news", dt(4), None, post=True), msg(8, "yo", dt(3), NS(first_name=None, title="Bot Chan"))],
            },
        )
        out = await adapter.handle_fetch(client, {"mode": "count", "limit": 50})
        self.assertEqual(out, {"conversations": [
            {"id": "42", "name": "Ann", "type": "dm", "messages": [
                {"id": "2", "sender": "Ann", "text": "hi", "timestamp": "2026-01-05T12:00:00Z", "isFromMe": False}]},
            {"id": "-1001", "name": "Team", "type": "group", "messages": [
                {"id": "9", "sender": "Team", "text": "news", "timestamp": "2026-01-04T12:00:00Z", "isFromMe": False},
                {"id": "8", "sender": "Bot Chan", "text": "yo", "timestamp": "2026-01-03T12:00:00Z", "isFromMe": False}]},
        ]})

    async def test_time_mode_skips_old_dialogs_and_old_messages(self):
        client = FakeClient(
            dialogs=[dialog(1, "New", dt(10), True), dialog(2, "Old", dt(1), True)],
            history={
                1: [msg(3, "fresh", dt(10), None), msg(2, "stale", dt(2), None)],
                2: [msg(1, "ancient", dt(1), None)],
            },
        )
        out = await adapter.handle_fetch(client, {"mode": "time", "since": "2026-01-05T00:00:00Z"})
        self.assertEqual([c["id"] for c in out["conversations"]], ["1"])
        self.assertEqual([m["text"] for m in out["conversations"][0]["messages"]], ["fresh"])
        self.assertEqual(out["conversations"][0]["messages"][0]["sender"], "Unknown")

    async def test_time_mode_fetches_all_80_new_messages(self):
        client = FakeClient(
            dialogs=[dialog(1, "A", dt(10), True)],
            history={1: [msg(i, f"m{i}", dt(10)) for i in range(80, 0, -1)]},
        )
        out = await adapter.handle_fetch(client, {"mode": "time", "since": "2026-01-05T00:00:00Z"})
        self.assertEqual(len(out["conversations"][0]["messages"]), 80)

    async def test_time_mode_caps_history_at_1000_messages(self):
        client = FakeClient(
            dialogs=[dialog(1, "A", dt(10), True)],
            history={1: [msg(i, f"m{i}", dt(10)) for i in range(1200, 0, -1)]},
        )
        out = await adapter.handle_fetch(client, {"mode": "time", "since": "2026-01-05T00:00:00Z"})
        messages = out["conversations"][0]["messages"]
        self.assertEqual(len(messages), 1000)
        self.assertEqual(messages[-1]["id"], "201")

    async def test_fetch_maps_outgoing_and_incoming_direction(self):
        client = FakeClient(
            dialogs=[dialog(1, "A", dt(10), True)],
            history={1: [msg(2, "outgoing", dt(10), out=True), msg(1, "incoming", dt(9))]},
        )
        out = await adapter.handle_fetch(client, {})
        outgoing, incoming = out["conversations"][0]["messages"]
        self.assertIs(outgoing.get("isFromMe"), True)
        self.assertIs(incoming.get("isFromMe"), False)

    async def test_count_mode_respects_limit(self):
        client = FakeClient(
            dialogs=[dialog(1, "A", dt(5), True)],
            history={1: [msg(i, f"m{i}", dt(5), None) for i in range(5, 0, -1)]},
        )
        out = await adapter.handle_fetch(client, {"mode": "count", "limit": 2})
        self.assertEqual(len(out["conversations"][0]["messages"]), 2)

    async def test_nameless_dialog_falls_back_to_id(self):
        client = FakeClient(dialogs=[dialog(7, "", dt(5), True)], history={7: [msg(1, "x", dt(5), None)]})
        out = await adapter.handle_fetch(client, {})
        self.assertEqual(out["conversations"][0]["name"], "7")


class SendTests(unittest.IsolatedAsyncioTestCase):
    async def test_send_uses_int_id_and_plain_text(self):
        client = FakeClient()
        out = await adapter.handle_send(client, {"conversation_id": " -1001 ", "text": "*hi*"})
        self.assertEqual(out, {"success": True})
        self.assertEqual(client.sent, [(-1001, "*hi*", None)])

    async def test_send_rejects_non_numeric_id(self):
        with self.assertRaises(ValueError):
            await adapter.handle_send(FakeClient(), {"conversation_id": "@ann", "text": "x"})


class ResponseIDTests(unittest.IsolatedAsyncioTestCase):
    async def test_command_loop_echoes_id_and_accepts_legacy_requests(self):
        replies = await self.run_loop(adapter.command_loop, [
            {"action": "health", "id": "health-1"},
            {"action": "unknown", "id": "error-1"},
            {"action": "health"},
        ])
        self.assertEqual([reply.get("id") for reply in replies], ["health-1", "error-1", None])

    async def test_auth_loop_echoes_ids_including_final_success(self):
        for action, fields in [
            ("auth_sign_in", {"phone": "fake", "code": "123", "phone_code_hash": "fake"}),
            ("auth_check_password", {"password": "fake"}),
        ]:
            with self.subTest(action=action):
                replies = await self.run_loop(adapter.handle_auth_loop, [
                    {"action": "unknown", "id": "auth-error"},
                    {"action": action, "id": "auth-success", **fields},
                ])
                self.assertEqual([reply.get("id") for reply in replies], ["auth-error", "auth-success"])
                self.assertTrue(replies[-1]["success"])

    async def run_loop(self, loop, requests):
        async def lines():
            for request in requests:
                yield json.dumps(request)

        output = io.StringIO()
        with patch.object(adapter, "stdin_lines", lines), redirect_stdout(output):
            await loop(NS(sign_in=AsyncMock()))
        return [json.loads(line) for line in output.getvalue().splitlines()]


class LegacySessionTests(unittest.TestCase):
    def make(self, table):
        d = tempfile.mkdtemp()
        base = os.path.join(d, "session")
        con = sqlite3.connect(base + ".session")
        con.execute(f"CREATE TABLE {table} (id INTEGER)")
        con.commit()
        con.close()
        return base

    def test_pyrogram_session_is_moved_aside(self):
        base = self.make("peers")
        self.assertTrue(adapter.set_aside_pyrogram_session(base))
        self.assertFalse(os.path.exists(base + ".session"))
        self.assertTrue(os.path.exists(base + ".session.pyrogram-backup"))

    def test_telethon_session_is_left_alone(self):
        base = self.make("entities")
        self.assertFalse(adapter.set_aside_pyrogram_session(base))
        self.assertTrue(os.path.exists(base + ".session"))

    def test_missing_session_is_fine(self):
        self.assertFalse(adapter.set_aside_pyrogram_session(os.path.join(tempfile.mkdtemp(), "session")))


if __name__ == "__main__":
    unittest.main()
