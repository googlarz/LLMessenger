"""Unit tests for the Telegram adapter. Run: .venv/bin/python -m unittest test_adapter"""
import os
import sqlite3
import tempfile
import unittest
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


def msg(id, text, date, sender=None, post=False):
    return NS(id=id, message=text, date=date, sender=sender, post=post)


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
                {"id": "2", "sender": "Ann", "text": "hi", "timestamp": "2026-01-05T12:00:00Z"}]},
            {"id": "-1001", "name": "Team", "type": "group", "messages": [
                {"id": "9", "sender": "Team", "text": "news", "timestamp": "2026-01-04T12:00:00Z"},
                {"id": "8", "sender": "Bot Chan", "text": "yo", "timestamp": "2026-01-03T12:00:00Z"}]},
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
