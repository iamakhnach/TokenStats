using System.Globalization;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TokenStats.Windows.Core;

public sealed class Store : IDisposable
{
    private static readonly Lazy<Pricing> Catalog = new(() => new Pricing());
    private readonly SqliteConnection connection;
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);
    public static string DefaultPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "TokenStats", "usage.sqlite");
    public IReadOnlyList<Tariff> Tariffs => Catalog.Value.Tariffs;

    public Store(string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(path))!);
        connection = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = path, Pooling = false }.ToString());
        try
        {
            connection.Open();
            using var version = Command("PRAGMA user_version");
            var schema = (long)version.ExecuteScalar()!;
            using var identity = Command("PRAGMA application_id");
            var applicationId = (long)identity.ExecuteScalar()!;
            if (schema is not (0 or 1) || (schema == 1 && applicationId != 0x54535731)
                || (schema == 0 && applicationId != 0))
                throw new InvalidDataException("Unsupported TokenStats for Windows database.");
            using var wal = Command("PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000;");
            wal.ExecuteNonQuery();
            using var transaction = connection.BeginTransaction();
            using var setup = Command("""
                CREATE TABLE IF NOT EXISTS events (
                    source TEXT NOT NULL, session TEXT NOT NULL, id TEXT NOT NULL,
                    time INTEGER NOT NULL, search TEXT NOT NULL, payload TEXT NOT NULL,
                    PRIMARY KEY(source, session, id)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS event_time ON events(time DESC, source, session, id);
                CREATE TABLE IF NOT EXISTS checkpoints (
                    source TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, stamp INTEGER NOT NULL,
                    PRIMARY KEY (source, path)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS subscriptions (id INTEGER PRIMARY KEY, payload TEXT NOT NULL);
                PRAGMA application_id=1414747953;
                PRAGMA user_version=1;
                """, transaction);
            setup.ExecuteNonQuery();
            transaction.Commit();
        }
        catch
        {
            connection.Dispose();
            throw;
        }
    }

    private SqliteCommand Command(string sql, SqliteTransaction? transaction = null)
    {
        var command = connection.CreateCommand();
        command.CommandText = sql;
        command.Transaction = transaction;
        return command;
    }

    public static IEnumerable<(string Source, string Path)> DefaultSources()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var codex = Environment.GetEnvironmentVariable("CODEX_HOME") ?? Path.Combine(home, ".codex");
        var claude = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") ?? Path.Combine(home, ".claude");
        var xdg = Environment.GetEnvironmentVariable("XDG_DATA_HOME");
        yield return ("codex", Path.Combine(codex, "sessions"));
        yield return ("codex", Path.Combine(codex, "archived_sessions"));
        yield return ("claude", Path.Combine(claude, "projects"));
        var openCode = Path.Combine(xdg ?? Path.Combine(home, ".local", "share"), "opencode", "opencode.db");
        var local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "opencode", "opencode.db");
        yield return ("opencode", !File.Exists(openCode) && File.Exists(local) ? local : openCode);
    }

    public void ScanDefault()
    {
        var failures = 0;
        foreach (var (source, path) in DefaultSources())
        {
            try { Import(path, source); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or SqliteException or JsonException or NotSupportedException or InvalidDataException)
            {
                failures++;
            }
        }
        if (failures != 0) throw new IOException($"Sources with errors: {failures}");
    }

    public void Import(string path, string source)
    {
        if (source is not ("codex" or "claude" or "opencode" or "ollama" or "lmstudio"))
            throw new ArgumentException("Unsupported source.", nameof(source));
        if (Directory.Exists(path))
        {
            var pattern = source == "codex" ? "rollout-*.jsonl*" : "*.jsonl";
            if (source is not ("codex" or "claude")) throw new ArgumentException("Select a usage file.", nameof(path));
            var options = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true,
                AttributesToSkip = FileAttributes.ReparsePoint };
            var errors = 0;
            foreach (var file in Directory.EnumerateFiles(path, pattern, options))
            {
                if (source == "codex" && !file.EndsWith(".jsonl", StringComparison.OrdinalIgnoreCase)
                    && !file.EndsWith(".jsonl.zst", StringComparison.OrdinalIgnoreCase)) continue;
                try { ImportFile(file, source); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or NotSupportedException or InvalidDataException) { errors++; }
            }
            if (errors > 0) throw new IOException($"Files with errors: {errors}");
        }
        else if (File.Exists(path)) ImportFile(path, source);
    }

    private void ImportFile(string path, string source)
    {
        path = Path.GetFullPath(path);
        var file = new FileInfo(path);
        var size = file.Length;
        var stamp = file.LastWriteTimeUtc.Ticks;
        var wal = new FileInfo(path + "-wal");
        if (source == "opencode" && wal.Exists)
        {
            size += wal.Length;
            stamp = Math.Max(stamp, wal.LastWriteTimeUtc.Ticks);
        }
        using var transaction = connection.BeginTransaction();
        using var check = Command("SELECT 1 FROM checkpoints WHERE source=$source AND path=$path AND size=$size AND stamp=$stamp", transaction);
        check.Parameters.AddWithValue("$source", source);
        check.Parameters.AddWithValue("$path", path);
        check.Parameters.AddWithValue("$size", size);
        check.Parameters.AddWithValue("$stamp", stamp);
        if (check.ExecuteScalar() is not null) return;

        using var write = Command("""
            INSERT INTO events VALUES ($source,$session,$id,$time,$search,$payload)
            ON CONFLICT(source,session,id) DO UPDATE SET time=excluded.time,search=excluded.search,payload=excluded.payload
            WHERE excluded.source IN ('claude','opencode')
            """, transaction);
        foreach (var parameter in new[] { "$source", "$session", "$id", "$time", "$search", "$payload" })
            write.Parameters.Add(new SqliteParameter(parameter, DBNull.Value));
        using var prior = Command("SELECT payload FROM events WHERE source='claude' AND session=$session AND id=$id", transaction);
        prior.Parameters.Add("$session", SqliteType.Text);
        prior.Parameters.Add("$id", SqliteType.Text);
        foreach (var imported in UsageImport.Read(path, source))
        {
            var usage = imported;
            if (source == "claude")
            {
                prior.Parameters["$session"].Value = usage.Session;
                prior.Parameters["$id"].Value = usage.Id;
                if (prior.ExecuteScalar() is string previous)
                    usage = MergeClaude(JsonSerializer.Deserialize<Usage>(previous, JsonOptions)!, usage);
            }
            write.Parameters["$source"].Value = usage.Source;
            write.Parameters["$session"].Value = usage.Session;
            write.Parameters["$id"].Value = usage.Id;
            write.Parameters["$time"].Value = usage.Timestamp;
            write.Parameters["$search"].Value = string.Join(' ', usage.Source, usage.Model, usage.Provider, usage.Project, usage.Session);
            write.Parameters["$payload"].Value = JsonSerializer.Serialize(usage, JsonOptions);
            write.ExecuteNonQuery();
        }
        using var save = Command("""
            INSERT INTO checkpoints VALUES ($source,$path,$size,$stamp)
            ON CONFLICT(source,path) DO UPDATE SET size=excluded.size,stamp=excluded.stamp
            """, transaction);
        foreach (SqliteParameter parameter in check.Parameters)
            save.Parameters.AddWithValue(parameter.ParameterName, parameter.Value);
        save.ExecuteNonQuery();
        transaction.Commit();
    }

    private static Usage MergeClaude(Usage old, Usage current)
    {
        static long? Max(long? first, long? second) =>
            first is long a && second is long b ? Math.Max(a, b) : first ?? second;
        return old with
        {
            Timestamp = Math.Min(old.Timestamp, current.Timestamp),
            Provider = old.Provider ?? current.Provider,
            Model = old.Model ?? current.Model,
            Project = old.Project ?? current.Project,
            Input = Max(old.Input, current.Input),
            Cached = Max(old.Cached, current.Cached),
            CacheWrite = Max(old.CacheWrite, current.CacheWrite),
            Output = Max(old.Output, current.Output),
            Reasoning = Max(old.Reasoning, current.Reasoning),
            CacheWrite5m = Max(old.CacheWrite5m, current.CacheWrite5m),
            CacheWrite1h = Max(old.CacheWrite1h, current.CacheWrite1h),
            WebSearch = Max(old.WebSearch, current.WebSearch),
            WebFetch = Max(old.WebFetch, current.WebFetch)
        };
    }

    public IReadOnlyList<Usage> History(long from, long until, string filter, int offset = 0, int limit = 500) =>
        Read(from, until, filter, Math.Max(0, offset), Math.Clamp(limit, 1, 2000)).ToArray();

    private IEnumerable<Usage> Read(long from, long until, string filter = "", int offset = 0, int limit = -1)
    {
        using var command = Command("""
            SELECT payload FROM events WHERE time >= $from AND time < $until
            AND ($filter='' OR instr(lower(search),lower($filter))>0)
            ORDER BY time DESC,source,session,id LIMIT $limit OFFSET $offset
            """);
        command.Parameters.AddWithValue("$from", from);
        command.Parameters.AddWithValue("$until", until);
        command.Parameters.AddWithValue("$filter", filter.Trim());
        command.Parameters.AddWithValue("$offset", offset);
        command.Parameters.AddWithValue("$limit", limit);
        using var rows = command.ExecuteReader();
        while (rows.Read())
            yield return JsonSerializer.Deserialize<Usage>(rows.GetString(0), JsonOptions)!;
    }

    private IEnumerable<Subscription> Subscriptions()
    {
        using var command = Command("SELECT payload FROM subscriptions ORDER BY id");
        using var rows = command.ExecuteReader();
        while (rows.Read())
            yield return JsonSerializer.Deserialize<Subscription>(rows.GetString(0), JsonOptions)!;
    }

    public void SaveSubscription(string service, string plan, string source, decimal amount,
        string currency, DateTimeOffset start, int months)
    {
        if (string.IsNullOrWhiteSpace(service) || string.IsNullOrWhiteSpace(plan) || string.IsNullOrWhiteSpace(source)
            || amount < 0 || amount > 1_000_000_000_000 || months is < 1 or > 120
            || currency.Length is < 3 or > 8 || currency.Any(c => c is < 'A' or > 'Z'))
            throw new ArgumentException("Invalid subscription.");
        using var command = Command("INSERT INTO subscriptions (payload) VALUES ($payload)");
        command.Parameters.AddWithValue("$payload", JsonSerializer.Serialize(
            new Subscription(service.Trim(), plan.Trim(), source.Trim(), amount, currency, start, months), JsonOptions));
        command.ExecuteNonQuery();
    }

    public Report Report(long from, long until)
    {
        var plans = Subscriptions().Where(p => p.Start.ToUnixTimeMilliseconds() < until).ToArray();
        var owners = plans.GroupBy(p => p.Source).ToDictionary(g => g.Key, g => g.Select(x => x.Service).Distinct().ToArray());
        var costs = new Dictionary<string, (decimal? Api, long Incomplete)>();
        long tokens = 0, events = 0, incomplete = 0, local = 0;
        decimal? api = null;
        foreach (var usage in Read(from, until))
        {
            tokens += usage.Tokens;
            events++;
            if (usage.IsLocal)
            {
                local += usage.Tokens;
                continue;
            }
            var (cost, complete) = Catalog.Value.Estimate(usage);
            if (!complete) incomplete++;
            if (cost is not null) api = (api ?? 0) + cost;
            if (usage.Funding is "subscription" or "unknown" &&
                owners.TryGetValue(usage.Source, out var services) && services.Length == 1)
            {
                var old = costs.GetValueOrDefault(services[0]);
                costs[services[0]] = (cost is null ? old.Api : (old.Api ?? 0) + cost, old.Incomplete + (complete ? 0 : 1));
            }
        }
        var result = new List<Comparison>();
        decimal? payments = null;
        foreach (var service in plans.GroupBy(p => p.Service))
        {
            var fees = 0m;
            var missingRate = false;
            foreach (var plan in service)
            {
                var lower = DateTimeOffset.FromUnixTimeMilliseconds(from);
                var elapsed = (lower.Year - plan.Start.Year) * 12 + lower.Month - plan.Start.Month;
                for (var month = Math.Max(0, elapsed / plan.Months * plan.Months);
                     month <= (9999 - plan.Start.Year) * 12 + 12 - plan.Start.Month; month += plan.Months)
                {
                    var payment = plan.Start.AddMonths(month).ToUnixTimeMilliseconds();
                    if (payment >= until) break;
                    if (payment < from) continue;
                    if (plan.Currency == "USD" || plan.Amount == 0) fees += plan.Amount;
                    else missingRate = true;
                }
            }
            if (!missingRate || fees > 0) payments = (payments ?? 0) + fees;
            var cost = costs.GetValueOrDefault(service.Key);
            var shared = service.Any(plan => owners[plan.Source].Length != 1);
            result.Add(new Comparison(service.Key, cost.Api, missingRate && fees == 0 ? null : fees,
                shared || missingRate ? null : cost.Api - fees,
                shared || missingRate || fees == 0 ? null : cost.Api / fees, cost.Incomplete));
        }
        return new Report(tokens, events, incomplete, api, payments,
            result.OrderByDescending(row => row.Ratio).ThenBy(row => row.Service).ToArray(), local);
    }

    public void Export(string path, long from, long until)
    {
        using var file = new StreamWriter(path, false, new UTF8Encoding(false));
        if (Path.GetExtension(path).Equals(".json", StringComparison.OrdinalIgnoreCase))
        {
            file.WriteLine("[");
            var first = true;
            foreach (var record in Read(from, until))
            {
                if (!first) file.WriteLine(",");
                file.Write(JsonSerializer.Serialize(record, JsonOptions));
                first = false;
            }
            file.WriteLine("\n]");
        }
        else
        {
            file.WriteLine("source,session,id,timestamp,provider,model,project,input,cached,cacheWrite,output,reasoning,reportedInput,funding");
            foreach (var r in Read(from, until))
                file.WriteLine(string.Join(',', new object?[] { r.Source, r.Session, r.Id, r.Timestamp, r.Provider,
                    r.Model, r.Project, r.Input, r.Cached, r.CacheWrite, r.Output, r.Reasoning, r.ReportedInput, r.Funding }
                    .Select(x => CsvCell(Convert.ToString(x, CultureInfo.InvariantCulture) ?? ""))));
        }
    }

    private static string CsvCell(string value) =>
        "\"" + (value.Length > 0 && "=+-@\t\r".Contains(value[0]) ? "'" : "") + value.Replace("\"", "\"\"") + "\"";

    public void Backup(string path)
    {
        if (File.Exists(path)) throw new IOException("Backup destination already exists.");
        using var destination = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = path, Pooling = false }.ToString());
        destination.Open();
        connection.BackupDatabase(destination);
    }

    public void Dispose() => connection.Dispose();
}
