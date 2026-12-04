using System.Globalization;
using System.Text.Json;

namespace TokenStats.Windows.Core;

public sealed record Usage(string Source, string Session, string Id, long Timestamp, string? Provider,
    string? Model, string? Project, long? Input, long? Cached, long? CacheWrite, long? Output,
    long? Reasoning, long? RequestInput = null)
{
    public string Funding { get; init; } = "unknown";
    public long? CacheWrite5m { get; init; }
    public long? CacheWrite1h { get; init; }
    public long? WebSearch { get; init; }
    public long? WebFetch { get; init; }
    public long? ReportedInput { get; init; }
    public bool IsLocal => Source is "ollama" or "lmstudio";
    public long Tokens => (ReportedInput ?? ((Input ?? 0) + (Cached ?? 0) + (CacheWrite ?? 0))) + (Output ?? 0);
}

public sealed record Tariff(string Provider, string Model, long EffectiveAt, string Currency,
    decimal Input, decimal Output, decimal? Cached, string Source);
public sealed record Comparison(string Service, decimal? Api, decimal? Payments, decimal? Difference, decimal? Ratio, long Incomplete);
public sealed record Report(long Tokens, long Events, long Incomplete, decimal? Api,
    decimal? Payments, IReadOnlyList<Comparison> Comparisons, long LocalTokens);
public sealed record Subscription(string Service, string Plan, string Source, decimal Amount,
    string Currency, DateTimeOffset Start, int Months);

internal sealed class Pricing
{
    private sealed record Tier(long Minimum, Dictionary<string, decimal> Rates);
    private sealed record Version(Tariff Tariff, Tier[] Tiers);
    private readonly Dictionary<(string Provider, string Model), List<Version>> versions = new();
    public IReadOnlyList<Tariff> Tariffs { get; }

    public Pricing()
    {
        using var stream = typeof(Pricing).Assembly.GetManifestResourceStream("TokenStats.prices.json")!;
        using var json = JsonDocument.Parse(stream);
        var all = new List<Tariff>();
        foreach (var item in json.RootElement.GetProperty("prices").EnumerateArray())
        {
            var tiers = item.GetProperty("tiers").EnumerateArray().Select(tier =>
                new Tier(tier.GetProperty("minimumInput").GetInt64(), tier.GetProperty("rates").EnumerateObject()
                    .ToDictionary(rate => rate.Name, rate => decimal.Parse(rate.Value.GetProperty("amount").GetString()!,
                        CultureInfo.InvariantCulture) / rate.Value.GetProperty("units").GetInt64()))).ToArray();
            var rates = tiers[0].Rates;
            var tariff = new Tariff(item.GetProperty("provider").GetString()!, item.GetProperty("model").GetString()!,
                item.GetProperty("effectiveAt").GetInt64(), item.GetProperty("currency").GetString()!,
                rates["input"] * 1_000_000, rates["output"] * 1_000_000,
                rates.TryGetValue("cacheRead", out var cached) ? cached * 1_000_000 : null,
                item.GetProperty("source").GetString()!);
            all.Add(tariff);
            foreach (var name in item.GetProperty("aliases").EnumerateArray().Select(x => x.GetString()!).Append(tariff.Model))
            {
                var key = (tariff.Provider, name);
                if (!versions.TryGetValue(key, out var list)) versions[key] = list = new();
                list.Add(new Version(tariff, tiers));
            }
        }
        foreach (var group in versions.Values) group.Sort((a, b) => b.Tariff.EffectiveAt.CompareTo(a.Tariff.EffectiveAt));
        Tariffs = all.OrderBy(x => x.Provider).ThenBy(x => x.Model).ThenByDescending(x => x.EffectiveAt).ToArray();
    }

    public (decimal? Cost, bool Complete) Estimate(Usage usage)
    {
        if (usage.IsLocal) return (null, true);
        if (usage.Provider is null || usage.Model is null ||
            !versions.TryGetValue((usage.Provider, usage.Model), out var matches)) return (null, false);
        var version = matches.FirstOrDefault(x => x.Tariff.EffectiveAt <= usage.Timestamp);
        if (version is null || version.Tariff.Currency != "USD") return (null, false);
        long? context = usage.Source == "codex" ? usage.RequestInput : usage.Input + usage.Cached + usage.CacheWrite;
        if (version.Tiers.Length > 1 && context is null && usage.Source != "codex") return (null, false);
        var rates = version.Tiers.Last(x => x.Minimum <= (context ?? 0)).Rates;
        var complete = version.Tiers.Length == 1 || context is not null;
        decimal total = 0;
        var hasValue = false;
        void Bill(string key, long? count, bool required = false)
        {
            var hasRate = rates.TryGetValue(key, out var rate);
            if (count is null)
            {
                if (required || hasRate) complete = false;
                return;
            }
            if (count > 0 && !hasRate) complete = false;
            if (hasRate && count > 0) hasValue = true;
            if (hasRate) total += count.Value * rate;
        }
        Bill("input", usage.Input, true);
        Bill("output", usage.Output, true);
        Bill("cacheRead", usage.Cached);
        if (rates.ContainsKey("cacheWrite5m") || rates.ContainsKey("cacheWrite1h"))
        {
            if (usage.CacheWrite != 0)
            {
                if (usage.CacheWrite5m is not null && usage.CacheWrite1h is not null &&
                    usage.CacheWrite5m + usage.CacheWrite1h == usage.CacheWrite)
                {
                    Bill("cacheWrite5m", usage.CacheWrite5m);
                    Bill("cacheWrite1h", usage.CacheWrite1h);
                }
                else complete = false;
            }
        }
        else Bill("cacheWrite", usage.CacheWrite);
        Bill("webSearch", usage.WebSearch);
        Bill("webFetch", usage.WebFetch);
        return (hasValue || complete ? total : null, complete);
    }
}
