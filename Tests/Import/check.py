"""Exercise the release CLI against entirely synthetic sources on macOS."""
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
from uuid import UUID

binary = Path(sys.argv[1]).resolve()

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    codex = root / "codex"
    claude = root / "claude"
    opencode = root / "opencode"
    gemini = root / "gemini"
    qwen = root / "qwen"
    cline = root / "cline"
    roo = root / "roo"
    kilo = root / "kilo"
    for folder in (codex, claude, opencode, gemini, qwen, cline, roo, kilo):
        folder.mkdir()
    rollout = codex / "rollout-fixture.jsonl"
    claude_log = claude / "fixture.jsonl"
    source_db = opencode / "source.db"
    kilo_db = kilo / "kilo.db"
    db = root / "usage.sqlite"

    def row(kind, payload, seconds=0):
        return json.dumps({
            "type": kind, "payload": payload, "timestamp": f"2026-01-01T00:00:{seconds:02d}Z"
        })

    def tokens(input_count, second):
        usage = {"input_tokens": input_count, "cached_input_tokens": 2,
                 "output_tokens": 5, "reasoning_output_tokens": 3}
        return row("event_msg", {"type": "token_count", "info": {
            "total_token_usage": usage, "last_token_usage": usage
        }}, second)

    rollout.write_text("\n".join([
        row("session_meta", {"id": "session-c", "cwd": "/fixture", "model_provider": "openai"}),
        row("turn_context", {"model": "codex-model"}), tokens(10, 1), tokens(10, 2),
        '{"payload":{"type":"token_count"',
    ]))
    def claude_row(output):
        return json.dumps({
            "type": "assistant", "timestamp": "2026-01-01T00:00:00Z", "sessionId": "session-a",
            "message": {"id": "message-a", "model": "claude-model", "content": "private-fixture-marker",
                        "usage": {"input_tokens": 6, "output_tokens": output,
                                  "cache_read_input_tokens": 0, "cache_creation_input_tokens": 2}}
        })

    claude_log.write_text("\n".join([claude_row(9), claude_row(2), ""]))
    with sqlite3.connect(source_db) as connection:
        connection.executescript("""
            CREATE TABLE session_v2(id TEXT, directory TEXT);
            CREATE TABLE session_message(
                id TEXT, session_id TEXT, type TEXT, time_created INTEGER, time_updated INTEGER, data TEXT
            );
            INSERT INTO session_v2 VALUES ('session-o', '/fixture');
            INSERT INTO session_message VALUES ('message-o','session-o','assistant',1000,1000,
              '{"model":{"id":"model-o","providerID":"example"},"tokens":{
                "input":10,"output":6,"reasoning":4,"cache":{"read":0,"write":2}}}');
        """)
    command = [str(binary), "--db", str(db), "--codex", str(codex), "--claude", str(claude),
               "--gemini", str(gemini), "--opencode", str(source_db),
               "--qwen", str(qwen), "--cline", str(cline), "--roo", str(roo), "--kilo", str(kilo_db)]

    def scan():
        return json.loads(subprocess.check_output(command, text=True))

    def counts(sql):
        with sqlite3.connect(db) as connection:
            return connection.execute(sql).fetchall()

    initial = scan()
    assert [initial[name]["events"] for name in ("codex", "claude", "opencode")] == [1, 1, 1]
    assert counts("SELECT source,uncached_input,output,reasoning FROM usage_event ORDER BY source") == [
        ("claude", 6, 9, None), ("codex", 8, 5, 3), ("opencode", 10, 10, 4)
    ]
    with rollout.open("a") as file:
        file.write("\n" + tokens(14, 3) + "\n")
    advanced = scan()
    assert advanced["codex"]["events"] == 1 and advanced["codex"]["malformed"] == 1
    assert counts("SELECT SUM(uncached_input) FROM usage_event WHERE source='codex'") == [(12,)]
    assert counts("SELECT request_input FROM usage_event WHERE source='codex' ORDER BY timestamp_ms") == [
        (10,), (None,)
    ]
    with sqlite3.connect(db) as connection:
        connection.execute("UPDATE usage_event SET request_input=NULL WHERE source='codex'")
        connection.execute("UPDATE checkpoint SET generation='prior-version' WHERE source='codex'")
    scan()
    assert counts("SELECT request_input FROM usage_event WHERE source='codex' ORDER BY timestamp_ms") == [
        (10,), (None,)
    ]
    archive = codex / "archive"
    archive.mkdir()
    rollout = rollout.rename(archive / rollout.name)
    assert scan()["codex"]["events"] == 0
    assert all(value["events"] == 0 for value in scan().values())
    gemini_log = gemini / "session-artificial.jsonl"
    gemini_log.write_text("\n".join(map(json.dumps, [
        {"sessionId": "session-g", "projectHash": "project-fixture"},
        {"type": "gemini", "id": "message-g", "timestamp": "2026-01-01T00:00:01Z", "model": "fixture",
         "tokens": {"input": 50, "cached": 10, "tool": 3, "output": 5, "thoughts": 2}},
        {"type": "gemini", "id": "message-g", "timestamp": "2026-01-01T00:00:01Z", "model": "fixture",
         "tokens": {"input": 50, "cached": 10, "tool": 3, "output": 7, "thoughts": 2}},
        {"$rewindTo": "anything"}
    ])) + "\n")
    assert scan()["gemini"]["events"] == 1
    assert counts("SELECT uncached_input,cache_read,output,reasoning FROM usage_event WHERE source='gemini'") == [
        (43, 10, 9, 2)
    ]
    assert scan()["gemini"]["events"] == 0
    legacy_gemini = gemini / "session-artificial.json"
    legacy_gemini.write_text(json.dumps({
        "sessionId": "session-g", "projectHash": "project-fixture",
        "messages": [
            {"type": "gemini", "id": "message-g", "timestamp": "2026-01-01T00:00:01Z", "model": "fixture",
             "tokens": {"input": 50, "cached": 10, "tool": 3, "output": 7, "thoughts": 2}},
            {"type": "gemini", "id": "message-g-old", "timestamp": "2026-01-01T00:00:02Z",
             "tokens": {"input": 25, "cached": 0, "output": 4}}
        ]
    }))
    qwen_chat = qwen / "project" / "chats"
    qwen_chat.mkdir(parents=True)
    (qwen_chat / "qwen-session.jsonl").write_text(json.dumps({
        "type": "assistant", "uuid": "qwen-msg", "sessionId": "qwen-session",
        "timestamp": "2026-01-01T00:00:00Z", "model": "fixture", "cwd": "/fixture",
        "usageMetadata": {"promptTokenCount": 100, "cachedContentTokenCount": 35,
                          "candidatesTokenCount": 20, "thoughtsTokenCount": 5},
        "message": {"parts": [{"text": "private-fixture-marker"}]}
    }) + "\n")

    def editor_row(ts, kind, payload):
        return {"ts": ts, "type": "say", "say": kind, "text": json.dumps(payload)}

    for tool in (cline, roo):
        task = tool / "task-1"
        task.mkdir()
        (task / "ui_messages.json").write_text(json.dumps([
            editor_row(1000, "api_req_started", {"request": "private-fixture-marker"}),
            editor_row(1001, "api_req_finished", {"tokensIn": 100, "tokensOut": 10,
                                                   "cacheReads": 15, "cacheWrites": 5, "apiProtocol": "anthropic"}),
            editor_row(1002, "deleted_api_reqs", {"tokensIn": 500, "tokensOut": 500}),
        ]))

    with sqlite3.connect(kilo_db) as connection:
        connection.executescript("""
            CREATE TABLE session(id TEXT, directory TEXT);
            CREATE TABLE session_message(
              id TEXT,session_id TEXT,type TEXT,time_created INTEGER,time_updated INTEGER,data TEXT
            );
            INSERT INTO session VALUES ('session-k','/fixture');
            INSERT INTO session_message VALUES ('message-k','session-k','assistant',1000,1000,
              '{"model":{"id":"fixture","providerID":"example"},"tokens":{
                "input":15,"output":6,"reasoning":2,"cache":{"read":1,"write":2}}}');
        """)
    extra = scan()
    assert [extra[name]["events"] for name in ("gemini", "qwen", "cline", "roo", "kilo")] == [1, 1, 1, 1, 1]
    assert counts("""
        SELECT source,uncached_input,cache_read,cache_write,output,reasoning FROM usage_event
        WHERE source IN ('qwen','cline','roo','kilo') ORDER BY source
        """) == [
        ("cline", None, 15, 5, 10, None), ("kilo", 15, 1, 2, 8, 2),
        ("qwen", 65, 35, None, 25, 5), ("roo", 80, 15, 5, 10, None),
    ]
    assert all(value["events"] == 0 for value in scan().values())
    cursor_page = root / "cursor-page.json"
    cursor_document = {
        "data": [
            {
                "billingItemId": str(UUID(int=1)), "eventTime": "2026-01-01T00:00:00.001Z",
                "product": "cursor", "chargeCategory": "usage", "usageType": "included",
                "usage": {"prompt-text-tokens": "40", "cached-prompt-text-tokens": "20",
                          "cache-write-text-tokens": "4", "completion-text-tokens": "12"},
                "pricing": {"currency": "USD", "contracted": "0.0421500000"},
                "displayExtras": {"model": "fixture-model", "userEmail": "private-fixture-marker@example.invalid"}
            },
            {
                "billingItemId": str(UUID(int=2)), "eventTime": "2026-01-01T00:00:00.001Z",
                "product": "cursor", "chargeCategory": "credit", "usageType": "credits",
                "usage": {}, "pricing": {"currency": "USD", "contracted": "-1.0"}
            }
        ]
    }
    cursor_page.write_text(json.dumps(cursor_document))
    cursor_copy = root / "cursor-overlap.json"
    cursor_copy.write_text(json.dumps(cursor_document))
    copilot_home = root / "copilot-home"
    copilot_home.mkdir()
    extension = Path(__file__).resolve().parents[2] / "Sources/TokenStatsApp/Resources/CopilotMetrics/extension.mjs"
    if len(sys.argv) > 2:
        extension = Path(sys.argv[2]).resolve()
    subprocess.run(["node", "--experimental-vm-modules", str(Path(__file__).with_name("check-copilot.mjs")),
                    str(extension), str(copilot_home)], check=True)
    copilot_path = copilot_home / "Library/Application Support/TokenStats/CopilotUsage"
    command += ["--cursor", str(cursor_page), "--cursor", str(cursor_copy), "--copilot", str(copilot_path)]
    expanded = scan()
    assert expanded["cursor"]["events"] == 1
    assert expanded["copilot"]["events"] == 2
    assert all(value["events"] == 0 for value in scan().values())
    assert counts("""
        SELECT funding,uncached_input,cache_read,cache_write,output,billing_amount,billing_currency
        FROM usage_event WHERE source='cursor'
        """) == [("subscription", 40, 20, 4, 12, "0.04215", "USD")]
    assert counts("""
        SELECT uncached_input,reported_input,cache_read,cache_write,output,reasoning
        FROM usage_event WHERE source='copilot' ORDER BY output
        """) == [(14, None, 0, 0, 3, None), (None, 85, 10, 0, 12, 4)]
    assert b"private-fixture-marker" not in db.read_bytes()
    with sqlite3.connect(source_db) as connection:
        connection.executescript("""
            DROP TABLE session_message;
            CREATE TABLE session(id TEXT, directory TEXT);
            CREATE TABLE message(id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            INSERT INTO session VALUES ('session-legacy','/fixture');
            INSERT INTO message VALUES ('message-old','session-legacy',2000,2000,
              '{"role":"assistant","modelID":"legacy","providerID":"example","tokens":{
                "input":8,"output":6,"reasoning":4,"cache":{"read":2,"write":0}}}');
        """)
    assert scan()["opencode"]["events"] == 1
    assert counts("SELECT output,reasoning FROM usage_event WHERE session_id='session-legacy'") == [(6, 4)]

    with subprocess.Popen(command + ["--watch"], stdout=subprocess.PIPE, text=True) as watcher:
        try:
            assert watcher.stdout.readline()
            with rollout.open("a") as file:
                file.write(tokens(18, 4) + "\n")
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if counts("SELECT SUM(uncached_input) FROM usage_event WHERE source='codex'") == [(16,)]:
                    break
                time.sleep(0.1)
            else:
                raise AssertionError("FSEvents did not import the appended row")
        finally:
            watcher.terminate()

print("Importer integration checks passed")
