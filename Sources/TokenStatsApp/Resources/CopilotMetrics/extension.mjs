import { joinSession } from "@github/copilot-sdk/extension";
import { createHash, randomUUID } from "node:crypto";
import { appendFileSync, constants, mkdirSync, openSync, closeSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const session = await joinSession({});
const target = join(homedir(), "Library", "Application Support", "TokenStats", "CopilotUsage");
const instance = randomUUID();
const filename = join(target, `copilot-usage-${instance}.jsonl`);
const digest = value => createHash("sha256").update(value).digest("hex");
const safeText = value => typeof value === "string" && value.length > 0 &&
    value.length <= 256 && !/[\x00-\x1f]/.test(value) ? value : undefined;
const safeCount = value => Number.isSafeInteger(value) && value >= 0 ? value : undefined;
let initialized = false;
let counter = 0;
let warningReported = false;

session.on("assistant.usage", event => {
    const data = event.data;
    if (!data || typeof data !== "object") return;
    const id = safeText(event.id);
    const sessionId = safeText(session.sessionId);
    const inputTokens = safeCount(data.inputTokens);
    const outputTokens = safeCount(data.outputTokens);
    const cacheReadTokens = safeCount(data.cacheReadTokens);
    const cacheWriteTokens = safeCount(data.cacheWriteTokens);
    const reasoningTokens = safeCount(data.reasoningTokens);
    if ([inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, reasoningTokens].every(value => value === undefined)) {
        return;
    }
    const timestamp = typeof event.timestamp === "string" ? Date.parse(event.timestamp) : Number.NaN;
    const row = {
        type: "tokenstats_copilot_usage_v1",
        sessionId: digest(sessionId ?? instance),
        eventId: digest(id ?? `${instance}:${++counter}`),
        timestamp: new Date(Number.isFinite(timestamp) ? timestamp : Date.now()).toISOString(),
        model: safeText(data.model),
        inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, reasoningTokens
    };
    try {
        if (!initialized) {
            mkdirSync(target, { recursive: true, mode: 0o700 });
            const fd = openSync(filename, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600);
            closeSync(fd);
            initialized = true;
        }
        appendFileSync(filename, JSON.stringify(row) + "\n", {
            flag: constants.O_WRONLY | constants.O_APPEND | constants.O_NOFOLLOW
        });
    } catch {
        if (!warningReported) {
            warningReported = true;
            process.stderr.write("TokenStats could not write local Copilot usage metrics.\n");
        }
    }
});
