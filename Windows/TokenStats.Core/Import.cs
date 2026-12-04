using System.Diagnostics;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TokenStats.Windows.Core;

public static class UsageImport
{
    private const int MaxRecordBytes = 8 * 1024 * 1024;
    private static readonly JsonDocumentOptions JsonOptions = new() { MaxDepth = 64 };

    public static IEnumerable<Usage> Read(string path, string source, CancellationToken cancellation = default) =>
        source switch
        {
            "codex" or "claude" => ReadLog(path, source, cancellation),
            "opencode" => ReadOpenCode(path, cancellation),
            "ollama" or "lmstudio" => ReadLocal(path, source, cancellation),
            _ => throw new ArgumentOutOfRangeException(nameof(source))
        };

    private static FileStream OpenLog(string path) => new(path, FileMode.Open, FileAccess.Read,
        FileShare.ReadWrite | FileShare.Delete, 64 * 1024, FileOptions.SequentialScan);

    private static IEnumerable<Usage> ReadLog(string path, string source, CancellationToken cancellation)
    {
        if (source == "codex" && Path.GetExtension(path).Equals(".zst", StringComparison.OrdinalIgnoreCase))
        {
            using var decoder = StartArchiveDecoder(path);
            try
            {
                foreach (var item in ReadLogStream(decoder.StandardOutput.BaseStream, source, true, cancellation))
                    yield return item;
                decoder.WaitForExit();
                if (decoder.ExitCode != 0) throw new InvalidDataException("Unable to read the compressed rollout.");
            }
            finally
            {
                if (!decoder.HasExited) decoder.Kill(entireProcessTree: true);
            }
            yield break;
        }

        using var stream = OpenLog(path);
        foreach (var item in ReadLogStream(stream, source, false, cancellation))
            yield return item;
    }

    private static Process StartArchiveDecoder(string path)
    {
        var name = OperatingSystem.IsWindows() ? "zstd.exe" : "zstd";
        var directories = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator);
        var executable = directories.Select(x => x.Trim('"'))
            .Where(Path.IsPathFullyQualified).Select(x => Path.Combine(x, name)).FirstOrDefault(File.Exists);
        if (executable is null) throw new NotSupportedException("Install zstd to read compressed Codex archives.");
        var start = new ProcessStartInfo(executable) { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
        start.ArgumentList.Add("-qdc");
        start.ArgumentList.Add("--");
        start.ArgumentList.Add(Path.GetFullPath(path));
        var decoder = Process.Start(start) ?? throw new IOException("Unable to open the compressed rollout.");
        decoder.BeginErrorReadLine();
        return decoder;
    }

    private static IEnumerable<Usage> ReadLogStream(Stream stream, string source, bool complete,
        CancellationToken cancellation)
    {
        var state = new CodexState();
        foreach (var bytes in ReadLines(stream, complete, cancellation))
        {
            using var json = Parse(bytes);
            if (json is null) continue;
            var row = json.RootElement;
            var entry = source == "codex" ? Codex(row, state) : Claude(row);
            if (entry is not null) yield return entry;
        }
    }

    private static IEnumerable<ReadOnlyMemory<byte>> ReadLines(Stream stream, bool complete, CancellationToken cancellation)
    {
        var buffer = new byte[64 * 1024];
        using var line = new MemoryStream();
        var overflow = false;
        int length;
        while ((length = stream.Read(buffer, 0, buffer.Length)) > 0)
        {
            cancellation.ThrowIfCancellationRequested();
            for (var start = 0; start < length;)
            {
                var end = Array.IndexOf(buffer, (byte)'\n', start, length - start);
                var count = (end < 0 ? length : end) - start;
                if (!overflow && line.Length + count <= MaxRecordBytes) line.Write(buffer, start, count);
                else overflow = true;
                if (end < 0) break;
                if (!overflow && line.Length > 0)
                    yield return line.GetBuffer().AsMemory(0, (int)line.Length);
                line.SetLength(0);
                overflow = false;
                start = end + 1;
            }
        }
        if (complete && !overflow && line.Length > 0) yield return line.GetBuffer().AsMemory(0, (int)line.Length);
    }

    private static JsonDocument? Parse(ReadOnlyMemory<byte> bytes)
    {
        // JsonDocument doesn't accept an optional UTF-8 BOM.
        if (bytes.Span.StartsWith("\uFEFF"u8)) bytes = bytes[3..];
        try { return JsonDocument.Parse(bytes, JsonOptions); }
        catch (JsonException) { return null; }
    }

    private sealed class CodexState
    {
        internal string? Session;
        internal string? Provider;
        internal string? Model;
        internal string? Project;
        internal long?[]? Total;
    }

    private static long?[] Counters(JsonElement usage) =>
        [Count(usage, "input_tokens"), Count(usage, "cached_input_tokens"),
            Count(usage, "cache_write_input_tokens"), Count(usage, "output_tokens"),
            Count(usage, "reasoning_output_tokens")];

    private static Usage? Codex(JsonElement row, CodexState state)
    {
        var payload = Field(row, "payload");
        switch (Text(row, "type"))
        {
            case "session_meta":
                var session = Text(payload, "id");
                if (session is not null && state.Session != session)
                {
                    state.Session = session;
                    state.Total = null;
                    state.Model = null;
                    state.Provider = null;
                    state.Project = null;
                }
                state.Provider = Text(payload, "model_provider") ?? state.Provider;
                state.Project = Text(payload, "cwd") ?? state.Project;
                return null;
            case "turn_context":
                state.Model = Text(payload, "model") ?? state.Model;
                state.Project = Text(payload, "cwd") ?? state.Project;
                return null;
            case "event_msg":
                break;
            default:
                return null;
        }

        if (Text(payload, "type") != "token_count" || state.Session is null ||
            Time(Text(row, "timestamp")) is not long timestamp) return null;
        var info = Field(payload, "info");
        var current = Counters(Field(info, "total_token_usage"));
        if (current.All(x => x is null)) return null;
        var prior = state.Total;
        state.Total = current;
        var delta = new long?[current.Length];
        for (var index = 0; index < current.Length; index++)
        {
            var previous = prior is null ? 0 : prior[index];
            if (current[index] < previous) return null;
            delta[index] = current[index] - previous;
        }
        if (!delta.Any(x => x > 0)) return null;
        long? uncached = delta[0] >= delta[1] ? delta[0] - delta[1] : null;
        var last = Counters(Field(info, "last_token_usage"));
        var requestInput = uncached.HasValue && delta[3].HasValue && last.SequenceEqual(delta) ? last[0] : null;
        var identity = string.Join(",", current.Select(x => x?.ToString(CultureInfo.InvariantCulture) ?? "-"));
        return new Usage("codex", state.Session, FormattableString.Invariant($"{timestamp}:{identity}"),
            timestamp, state.Provider, state.Model, state.Project, uncached, delta[1], delta[2], delta[3],
            Reasoning(delta[4], delta[3]), requestInput);
    }

    private static Usage? Claude(JsonElement row)
    {
        if (Text(row, "type") != "assistant" || Text(row, "sessionId") is not string session ||
            Time(Text(row, "timestamp")) is not long timestamp) return null;
        var message = Field(row, "message");
        var id = Text(message, "id") ?? Text(row, "requestId");
        var model = Text(message, "model");
        if (id is null || model is null || model == "<synthetic>") return null;
        var usage = Field(message, "usage");
        var input = Count(usage, "input_tokens");
        var cached = Count(usage, "cache_read_input_tokens");
        var written = Count(usage, "cache_creation_input_tokens");
        var output = Count(usage, "output_tokens");
        if (input is null && cached is null && written is null && output is null) return null;
        var reasoning = Count(Field(usage, "output_tokens_details"), "thinking_tokens");
        var cache = Field(usage, "cache_creation");
        var tools = Field(usage, "server_tool_use");
        return new Usage("claude", session, id, timestamp, "anthropic", model, Text(row, "cwd"),
            input, cached, written, output, Reasoning(reasoning, output))
        {
            CacheWrite5m = Count(cache, "ephemeral_5m_input_tokens"),
            CacheWrite1h = Count(cache, "ephemeral_1h_input_tokens"),
            WebSearch = Count(tools, "web_search_requests"),
            WebFetch = Count(tools, "web_fetch_requests")
        };
    }

    private static IEnumerable<Usage> ReadLocal(string path, string source, CancellationToken cancellation)
    {
        using var stream = OpenLog(path);
        var extension = Path.GetExtension(path);
        if (extension.Equals(".jsonl", StringComparison.OrdinalIgnoreCase) ||
            extension.Equals(".ndjson", StringComparison.OrdinalIgnoreCase))
        {
            foreach (var line in ReadLines(stream, true, cancellation))
            {
                using var record = Parse(line);
                if (record is null) continue;
                var entry = Local(record.RootElement, source);
                if (entry is not null) yield return entry;
            }
            yield break;
        }

        if (stream.Length > MaxRecordBytes) throw new InvalidDataException("Local JSON file exceeds 8 MiB.");
        var bytes = new byte[stream.Length];
        stream.ReadExactly(bytes);
        using var json = Parse(bytes) ?? throw new InvalidDataException("Invalid local response JSON.");
        if (json.RootElement.ValueKind == JsonValueKind.Array)
        {
            foreach (var record in json.RootElement.EnumerateArray())
            {
                cancellation.ThrowIfCancellationRequested();
                var entry = Local(record, source);
                if (entry is not null) yield return entry;
            }
        }
        else if (Local(json.RootElement, source) is { } entry) yield return entry;
    }

    private static Usage? Local(JsonElement row, string source)
    {
        if (Text(row, "model") is not string model || Encoding.UTF8.GetByteCount(model) > 256) return null;
        long? input, cached, output, reasoning;
        long timestamp;
        string identity;
        if (source == "ollama")
        {
            if (Field(row, "done").ValueKind != JsonValueKind.True ||
                Text(row, "created_at") is not string rawDate || Time(rawDate) is not long time)
                return null;
            timestamp = time;
            identity = model + "\0" + rawDate;
            input = Count(row, "prompt_eval_count");
            cached = Count(row, "prompt_eval_cached_count");
            output = Count(row, "eval_count");
            reasoning = null;
        }
        else
        {
            if (Text(row, "id") is not string id ||
                Count(row, "created") is not long seconds || seconds > 253_402_300_799)
                return null;
            timestamp = seconds * 1000;
            identity = id;
            var usage = Field(row, "usage");
            input = Count(usage, "prompt_tokens");
            cached = Count(Field(usage, "prompt_tokens_details"), "cached_tokens");
            output = Count(usage, "completion_tokens");
            reasoning = Count(Field(usage, "completion_tokens_details"), "reasoning_tokens");
        }

        if ((input is null && output is null) || timestamp >= 253_402_300_800_000) return null;
        var ordinary = input >= cached ? input - cached : null;
        if (ordinary is null) cached = null;
        var key = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(identity)));
        return new Usage(source, "saved-responses", key, timestamp, source, model, null, ordinary, cached, null, output,
            Reasoning(reasoning, output), input) { Funding = "local", ReportedInput = ordinary is null ? input : null };
    }

    private static IEnumerable<Usage> ReadOpenCode(string path, CancellationToken cancellation)
    {
        using var database = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = Path.GetFullPath(path),
            Mode = SqliteOpenMode.ReadOnly,
            Pooling = false,
            DefaultTimeout = 5
        }.ToString());
        database.Open();
        using var command = database.CreateCommand();
        command.CommandText = "PRAGMA trusted_schema = OFF;";
        command.ExecuteNonQuery();
        command.CommandText = """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('session_message', 'message')
            ORDER BY name DESC LIMIT 1
            """;
        var messageTable = command.ExecuteScalar() as string;
        if (messageTable is null) throw new InvalidDataException("Unsupported OpenCode database schema.");
        var current = messageTable == "session_message";
        var sessionTable = current ? "session_v2" : "session";
        var typeFilter = current ? "m.type IN ('assistant','compaction')" : "json_extract(clean, '$.role') = 'assistant'";
        command.CommandText = $"""
            WITH entries AS (
                SELECT m.id, m.session_id, m.time_created, m.time_updated, s.directory,
                    CASE WHEN json_valid(m.data) THEN m.data ELSE json_object() END AS clean
                FROM {messageTable} m LEFT JOIN {sessionTable} s ON s.id = m.session_id
                WHERE {typeFilter}
            )
            SELECT id, session_id, time_created, directory,
                coalesce(json_extract(clean, '$.model.id'), json_extract(clean, '$.modelID')),
                coalesce(json_extract(clean, '$.model.providerID'), json_extract(clean, '$.providerID')),
                json_extract(clean, '$.tokens.input'), json_extract(clean, '$.tokens.cache.read'),
                json_extract(clean, '$.tokens.cache.write'), json_extract(clean, '$.tokens.output'),
                json_extract(clean, '$.tokens.reasoning')
            FROM entries WHERE json_type(clean, '$.tokens') = 'object'
            ORDER BY time_updated, id
            """;
        using var rows = command.ExecuteReader();
        while (rows.Read())
        {
            cancellation.ThrowIfCancellationRequested();
            if (DatabaseText(rows, 0) is not string id || DatabaseText(rows, 1) is not string session ||
                DatabaseCount(rows, 2) is not long time) continue;
            var input = DatabaseCount(rows, 6);
            var cached = DatabaseCount(rows, 7);
            var written = DatabaseCount(rows, 8);
            var visible = DatabaseCount(rows, 9);
            var reasoning = DatabaseCount(rows, 10);
            long? output = current
                ? visible is long value && reasoning is long thought && value <= long.MaxValue - thought ? value + thought : null
                : visible;
            if (input is null && cached is null && written is null && output is null && reasoning is null) continue;
            yield return new Usage("opencode", session, id, time, DatabaseText(rows, 5), DatabaseText(rows, 4),
                DatabaseText(rows, 3), input, cached, written, output, Reasoning(reasoning, output));
        }
    }

    private static JsonElement Field(JsonElement element, string key) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value) ? value : default;

    private static string? Text(JsonElement element, string key) =>
        Field(element, key) is { ValueKind: JsonValueKind.String } value ? ValidText(value.GetString()) : null;

    private static long? Count(JsonElement element, string key) =>
        Field(element, key) is { ValueKind: JsonValueKind.Number } value && value.TryGetInt64(out var number) && number >= 0
            ? number : null;

    private static long? Time(string? value) =>
        DateTimeOffset.TryParse(value, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var date) &&
        date >= DateTimeOffset.UnixEpoch
            ? (date.UtcTicks - DateTimeOffset.UnixEpoch.UtcTicks + TimeSpan.TicksPerMillisecond / 2) / TimeSpan.TicksPerMillisecond
            : null;

    private static long? Reasoning(long? value, long? output) => value > output ? null : value;
    private static string? ValidText(string? value) =>
        !string.IsNullOrEmpty(value) && Encoding.UTF8.GetByteCount(value) <= 4096 && !value.Contains('\0') ? value : null;
    private static string? DatabaseText(SqliteDataReader row, int field) => ValidText(row.GetValue(field) as string);
    private static long? DatabaseCount(SqliteDataReader row, int field) => row.GetValue(field) is long value && value >= 0 ? value : null;
}
