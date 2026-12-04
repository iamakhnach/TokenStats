import assert from "node:assert/strict";
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { SourceTextModule, SyntheticModule, createContext } from "node:vm";

const [extension, home] = process.argv.slice(2);
assert.ok(extension && home);
const callbacks = new Map();
const runtime = createContext({ process });
const sdk = {
    joinSession: async options => {
        assert.equal(Object.keys(options).length, 0);
        return {
            sessionId: "private-session",
            on: (name, callback) => callbacks.set(name, callback)
        };
    }
};
const program = new SourceTextModule(readFileSync(extension, "utf8"), { context: runtime });
await program.link(async name => {
    assert.ok(["@github/copilot-sdk/extension", "node:crypto", "node:fs", "node:os", "node:path"].includes(name));
    const library = name === "@github/copilot-sdk/extension" ? sdk
        : name === "node:os" ? { homedir: () => home } : await import(name);
    return new SyntheticModule(Object.keys(library), function () {
        for (const [key, value] of Object.entries(library)) this.setExport(key, value);
    }, { context: runtime });
});
await program.evaluate();
assert.deepEqual([...callbacks.keys()], ["assistant.usage"]);

const usage = callbacks.get("assistant.usage");
usage({ id: "ignored", data: { prompt: "private-prompt" } });
const event = {
    id: "private-event",
    timestamp: "2026-01-02T03:04:05.100Z",
    data: {
        model: "fixture-model", inputTokens: 85, outputTokens: 12, cacheReadTokens: 10,
        cacheWriteTokens: 0, reasoningTokens: 4, prompt: "private-prompt", cost: 222.5
    }
};
usage(event);
usage(event);
usage({ data: { model: "fixture-model", inputTokens: 14, outputTokens: 3, cacheReadTokens: 0, cacheWriteTokens: 0 } });

const folder = join(home, "Library", "Application Support", "TokenStats", "CopilotUsage");
const files = readdirSync(folder);
assert.equal(files.length, 1);
const path = join(folder, files[0]);
assert.equal(statSync(path).mode & 0o777, 0o600);
const raw = readFileSync(path, "utf8");
assert.ok(!/private-|222\.5|prompt/.test(raw));
const rows = raw.trim().split("\n").map(JSON.parse);
assert.equal(rows.length, 3);
assert.equal(rows[0].eventId, rows[1].eventId);
assert.notEqual(rows[1].eventId, rows[2].eventId);
assert.equal(rows[0].cacheWriteTokens, 0);
assert.equal(rows[1].timestamp, event.timestamp);
