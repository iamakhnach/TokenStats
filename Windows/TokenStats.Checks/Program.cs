using TokenStats.Windows.Core;

var fixture = Directory.CreateTempSubdirectory("tokenstats-windows-checks-");
try
{
    var database = Path.Combine(fixture.FullName, "usage.sqlite");
    var codex = Path.Combine(fixture.FullName, "rollout-fixture.jsonl");
    File.WriteAllText(codex, """
        {"timestamp":"2026-10-01T10:00:00Z","type":"session_meta","payload":{"id":"fixture","model_provider":"openai"}}
        {"timestamp":"2026-10-01T10:00:00Z","type":"turn_context","payload":{"model":"gpt-6.1-sol"}}
        {"timestamp":"2026-10-01T10:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":400000,"cached_input_tokens":200000,"cache_write_input_tokens":0,"output_tokens":100000,"reasoning_output_tokens":50000},"last_token_usage":{"input_tokens":400000,"cached_input_tokens":200000,"cache_write_input_tokens":0,"output_tokens":100000,"reasoning_output_tokens":50000}}}}
        {"timestamp":"2026-10-01T10:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":400000,"cached_input_tokens":200000,"cache_write_input_tokens":0,"output_tokens":100000,"reasoning_output_tokens":50000}}}}
        """ + "\n");
    var local = Path.Combine(fixture.FullName, "ollama.json");
    File.WriteAllText(local, """
        {"model":"fixture:local","created_at":"2026-10-01T10:02:00Z","done":true,"prompt_eval_count":17,"eval_count":9,
        "message":{"content":"private fixture content","role":"assistant"}}
        """);
    var from = DateTimeOffset.Parse("2026-10-01T00:00:00Z");
    var until = from.AddDays(1);
    var backup = Path.Combine(fixture.FullName, "backup.sqlite");
    using (var store = new Store(database))
    {
        store.Import(codex, "codex");
        store.Import(codex, "codex");
        store.Import(local, "ollama");
        store.Import(local, "ollama");
        store.SaveSubscription("Codex", "Fixture", "codex", 1, "USD", from, 1);
        var report = store.Report(from.ToUnixTimeMilliseconds(), until.ToUnixTimeMilliseconds());
        Require(report.Events == 2, "Deduplicate Codex and local events");
        Require(report.Tokens == 500026 && report.LocalTokens == 26, "Separate and count local tokens");
        Require(report.Api == 2.34m && report.Incomplete == 0, "Historical tariff and long-context pricing");
        Require(report.Payments == 1m && report.Comparisons.Single().Ratio == 2.34m, "Subscription comparison");
        Require(store.History(0, long.MaxValue, "fixture:local").Single().Provider == "ollama", "Search metadata");
        var export = Path.Combine(fixture.FullName, "usage.json");
        store.Export(export, 0, long.MaxValue);
        Require(!File.ReadAllText(export).Contains("private fixture content"), "Content excluded from export");
        store.Backup(backup);
    }
    using var restored = new Store(backup);
    Require(restored.History(0, long.MaxValue, "").Count == 2, "Reopen backup");
    Console.WriteLine("Windows core checks passed.");
}
finally { fixture.Delete(true); }

static void Require(bool result, string scenario)
{
    if (!result) throw new InvalidOperationException(scenario);
}
