"""Populate a scratch TokenStats database with artificial year-boundary rows."""
from datetime import datetime, timezone
from pathlib import Path
import sqlite3
import sys

folder = Path(sys.argv[1])
now = int(datetime.now(timezone.utc).timestamp() * 1000)
day = 86_400_000

with sqlite3.connect(folder / "usage.sqlite") as db:
    db.executemany("""
        INSERT INTO usage_event(source,session_id,record_id,timestamp_ms,provider,model,project,funding,quality,
          uncached_input,cache_read,cache_write,output,reasoning)
        VALUES ('codex','fixture-session',?,?,'openai','gpt-5.4-mini','/fixture/TokenStats','unknown','exact',900,10,0,180,4)
        """, [(f"sample-{index}", now - index * 1000) for index in range(501)]
        + [("six-months", now - 182 * day), ("beyond-year", now - 400 * day)])
