using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Win32;
using TokenStats.Windows.Core;
using Forms = System.Windows.Forms;

namespace TokenStats.Windows;

internal sealed class Dashboard : Window, IDisposable
{
    private sealed record Settings(string Language = "system", string Theme = "system");
    private sealed record UsageRow(DateTime Date, string Source, string? Provider, string? Model, string? Project,
        string Session, long? Input, long? Cached, long? CacheWrite, long? Output, long? Reasoning);
    private sealed record PriceRow(string Provider, string Model, DateTime Effective, string Currency,
        decimal Input, decimal Output, decimal? Cached, string Source);
    private sealed record SubscriptionRow(string Service, decimal? Payments, decimal? Api, decimal? Difference,
        decimal? Ratio, long Incomplete);

    private readonly string storagePath;
    private readonly string settingsPath;
    private readonly SemaphoreSlim database = new(1, 1);
    private readonly Dictionary<string, (FileSystemWatcher Watcher, bool IsDirectory)> watchers = [];
    private readonly DispatcherTimer watcherTimer;
    private readonly DispatcherTimer searchTimer;
    private Settings settings;
    private Brush canvas = Brushes.White;
    private Brush surface = Brushes.White;
    private Brush border = Brushes.LightGray;
    private Brush ink = Brushes.Black;
    private Brush secondary = Brushes.DimGray;
    private Brush accent = Brushes.RoyalBlue;

    private Grid layout = null!;
    private ComboBox period = null!;
    private TabControl tabs = null!;
    private TextBlock status = null!;
    private TextBlock tokenValue = null!;
    private TextBlock apiValue = null!;
    private TextBlock paymentValue = null!;
    private TextBlock localValue = null!;
    private TextBlock counts = null!;
    private TextBlock benchMark = null!;
    private StackPanel chart = null!;
    private TextBox search = null!;
    private TextBox priceSearch = null!;
    private DataGrid usageTable = null!;
    private DataGrid comparisons = null!;
    private DataGrid tariffTable = null!;
    private TextBlock pageLabel = null!;
    private Button previousPage = null!;
    private Button nextPage = null!;
    private IReadOnlyList<PriceRow> prices = [];
    private const int PageSize = 250;
    private int page, refreshRevision;
    private DateTime customStart = DateTime.Today.AddDays(-6);
    private DateTime customEnd = DateTime.Today;
    private int lastPeriod = 1;
    private bool ready, scanning, scanAgain, disposed;
    private int watcherScheduled;

    internal event Action? StatsChanged;
    internal string? TraySummary { get; private set; }

    internal Dashboard(string? path = null)
    {
        storagePath = path ?? Store.DefaultPath;
        settingsPath = Path.Combine(Path.GetDirectoryName(storagePath)!, "interface.json");
        settings = ReadSettings();
        Width = 1040;
        Height = 680;
        MinWidth = 740;
        MinHeight = 490;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Closing += (_, args) =>
        {
            if (disposed || Application.Current.Dispatcher.HasShutdownStarted) return;
            args.Cancel = true;
            Hide();
        };
        watcherTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        watcherTimer.Tick += async (_, _) =>
        {
            watcherTimer.Stop();
            await ScanAsync();
        };
        searchTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(220) };
        searchTimer.Tick += async (_, _) =>
        {
            searchTimer.Stop();
            page = 0;
            await RefreshAsync();
        };
        Build();
    }

    private CultureInfo Culture => settings.Language == "ru" ? CultureInfo.GetCultureInfo("ru-RU") :
        settings.Language == "en" ? CultureInfo.GetCultureInfo("en-US") : CultureInfo.CurrentUICulture;

    internal string Text(string ru, string en) => Culture.TwoLetterISOLanguageName == "ru" ? ru : en;
    private string Number(long? value) => value?.ToString("N0", Culture) ?? "—";
    private string Money(decimal? value) => value is { } amount ? amount.ToString("N2", Culture) + " USD" : "—";

    internal void Open()
    {
        if (disposed) return;
        Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
        _ = RefreshAsync();
    }

    internal async Task<bool> SmokeAsync()
    {
        lastPeriod = 3;
        Show();
        await RefreshAsync();
        if (usageTable.ItemsSource is null || comparisons.ItemsSource is null || tariffTable.Items.Count == 0)
            return false;
        foreach (var index in Enumerable.Range(0, tabs.Items.Count))
        {
            tabs.SelectedIndex = index;
            UpdateLayout();
        }
        Hide();
        return true;
    }

    private Settings ReadSettings()
    {
        try { return JsonSerializer.Deserialize<Settings>(File.ReadAllText(settingsPath)) ?? new(); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return new(); }
    }

    private void ApplySettings(Settings next)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(settingsPath)!);
            File.WriteAllText(settingsPath, JsonSerializer.Serialize(next));
            int tab = tabs.SelectedIndex;
            settings = next;
            Build();
            tabs.SelectedIndex = tab;
            _ = RefreshAsync();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            status.Text = Text("Не удалось сохранить настройки.", "Could not save settings.");
        }
    }

    private void Build()
    {
        ready = false;
        bool dark = settings.Theme == "dark" || (settings.Theme == "system" && UseDarkTheme());
        canvas = ColorBrush(dark ? "#151923" : "#F2F5FB");
        surface = ColorBrush(dark ? "#1D2330" : "#FFFFFF");
        border = ColorBrush(dark ? "#343E51" : "#DFE6F3");
        ink = ColorBrush(dark ? "#F0F4FF" : "#172035");
        secondary = ColorBrush(dark ? "#B3BDD2" : "#4D5C76");
        accent = ColorBrush(dark ? "#8DB2FF" : "#255BC9");
        Background = canvas;
        Foreground = ink;
        FontFamily = new FontFamily("Segoe UI");
        Language = System.Windows.Markup.XmlLanguage.GetLanguage(Culture.IetfLanguageTag);
        Title = "TokenStats " + typeof(Dashboard).Assembly.GetName().Version!.ToString(3);

        layout = new Grid { Margin = new Thickness(22) };
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Content = layout;

        var header = new DockPanel { LastChildFill = true, Margin = new Thickness(0, 0, 0, 18) };
        var controls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        DockPanel.SetDock(controls, Dock.Right);
        header.Children.Add(controls);
        period = new ComboBox { Width = 175, Margin = new Thickness(8, 0, 8, 0), Padding = new Thickness(8, 4, 8, 4) };
        foreach (var option in new[]
        {
            Text("Сегодня", "Today"), Text("Последние 7 дней", "Last 7 days"), Text("Последние 30 дней", "Last 30 days"),
            Text("Последний год", "Last year"), Text("Выбрать даты…", "Custom dates…")
        }) period.Items.Add(option);
        period.SelectedIndex = lastPeriod;
        period.SelectionChanged += async (_, _) =>
        {
            if (!ready || period.SelectedIndex < 0) return;
            if (period.SelectedIndex == 4 && !PickDates())
            {
                ready = false;
                period.SelectedIndex = lastPeriod;
                ready = true;
                return;
            }
            lastPeriod = period.SelectedIndex;
            page = 0;
            await RefreshAsync();
        };
        controls.Children.Add(period);

        var actions = Button(Text("Действия", "Actions"));
        actions.ContextMenu = ActionsMenu();
        actions.Click += (_, _) =>
        {
            actions.ContextMenu.PlacementTarget = actions;
            actions.ContextMenu.Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom;
            actions.ContextMenu.IsOpen = true;
        };
        controls.Children.Add(actions);
        var name = new StackPanel();
        name.Children.Add(Label("TokenStats", 31, FontWeights.SemiBold));
        name.Children.Add(Label(Text("Локальная статистика использования", "Local usage statistics"), 13, color: secondary));
        header.Children.Add(name);
        layout.Children.Add(header);

        tabs = new TabControl { Background = surface, BorderBrush = border,
            Padding = new Thickness(12), Foreground = ink };
        tabs.Items.Add(Tab(Text("Обзор", "Overview"), MakeOverview()));
        tabs.Items.Add(Tab(Text("Использование", "Usage"), MakeUsage()));
        tabs.Items.Add(Tab(Text("Подписки", "Subscriptions"), MakeSubscriptions()));
        tabs.Items.Add(Tab(Text("Тарифы", "Tariffs"), MakeTariffs()));
        Grid.SetRow(tabs, 1);
        layout.Children.Add(tabs);
        status = Label(Text("Данные хранятся на этом компьютере", "Data is stored on this computer"), 12, color: secondary);
        status.Margin = new Thickness(0, 12, 0, 0);
        Grid.SetRow(status, 2);
        layout.Children.Add(status);
        ready = true;
    }

    private ContextMenu ActionsMenu()
    {
        var menu = new ContextMenu();
        AddMenu(menu, Text("Импортировать сейчас", "Import now"), ScanAsync);
        var choose = new MenuItem { Header = Text("Выбрать источник…", "Choose source…") };
        AddMenu(choose, "Codex", () => ChooseFolder("codex"));
        AddMenu(choose, "Claude Code", () => ChooseFolder("claude"));
        AddMenu(choose, "OpenCode", () => ChooseFile("opencode"));
        AddMenu(choose, "Ollama", () => ChooseFile("ollama"));
        AddMenu(choose, "LM Studio", () => ChooseFile("lmstudio"));
        menu.Items.Add(choose);
        AddMenu(menu, Text("Выбрать даты…", "Custom dates…"), async () =>
        {
            if (!PickDates()) return;
            ready = false;
            period.SelectedIndex = lastPeriod = 4;
            ready = true;
            page = 0;
            await RefreshAsync();
        });
        menu.Items.Add(new Separator());
        AddMenu(menu, Text("Добавить подписку…", "Add subscription…"), AddSubscriptionAsync);
        AddMenu(menu, Text("Экспортировать период…", "Export period…"), ExportAsync);
        AddMenu(menu, Text("Сохранить резервную копию…", "Save backup…"), BackupAsync);
        menu.Items.Add(new Separator());

        var language = new MenuItem { Header = Text("Язык", "Language") };
        foreach (var (value, label) in new[] { ("system", Text("Системный", "System")), ("ru", "Русский"), ("en", "English") })
        {
            var item = new MenuItem { Header = label, IsCheckable = true, IsChecked = settings.Language == value };
            item.Click += (_, _) => ApplySettings(settings with { Language = value });
            language.Items.Add(item);
        }
        menu.Items.Add(language);
        var theme = new MenuItem { Header = Text("Тема", "Appearance") };
        foreach (var (value, label) in new[] { ("system", Text("Системная", "System")), ("light", Text("Светлая", "Light")),
                     ("dark", Text("Тёмная", "Dark")) })
        {
            var item = new MenuItem { Header = label, IsCheckable = true, IsChecked = settings.Theme == value };
            item.Click += (_, _) => ApplySettings(settings with { Theme = value });
            theme.Items.Add(item);
        }
        menu.Items.Add(theme);
        return menu;
    }

    private FrameworkElement MakeOverview()
    {
        var overview = new StackPanel { Margin = new Thickness(4) };
        var cards = new System.Windows.Controls.Primitives.UniformGrid { Columns = 3 };
        cards.Children.Add(Card(Text("Потрачено токенов", "Tokens used"), out tokenValue));
        cards.Children.Add(Card(Text("Оценка по API", "API estimate"), out apiValue));
        cards.Children.Add(Card(Text("Платежи по подпискам", "Subscription payments"), out paymentValue));
        overview.Children.Add(cards);
        counts = Label("—", 13, color: secondary);
        counts.Margin = new Thickness(5, 8, 0, 2);
        overview.Children.Add(counts);
        localValue = Label("—", 13, color: secondary);
        localValue.Margin = new Thickness(5, 2, 0, 15);
        overview.Children.Add(localValue);
        benchMark = Label(Text("Подписка и API", "Subscription and API"), 17, FontWeights.SemiBold);
        overview.Children.Add(benchMark);
        chart = new StackPanel { Margin = new Thickness(0, 10, 0, 0) };
        overview.Children.Add(chart);
        return new ScrollViewer { Content = overview, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private FrameworkElement MakeUsage()
    {
        var pane = new DockPanel();
        var tools = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var pages = new StackPanel { Orientation = Orientation.Horizontal };
        DockPanel.SetDock(pages, Dock.Right);
        tools.Children.Add(pages);
        previousPage = Button(Text("Назад", "Previous"));
        nextPage = Button(Text("Дальше", "Next"));
        pageLabel = Label("", 12, color: secondary);
        pageLabel.Margin = new Thickness(8, 0, 8, 0);
        pageLabel.VerticalAlignment = VerticalAlignment.Center;
        previousPage.Click += async (_, _) => { if (page > 0) { page--; await RefreshAsync(); } };
        nextPage.Click += async (_, _) => { page++; await RefreshAsync(); };
        pages.Children.Add(previousPage);
        pages.Children.Add(pageLabel);
        pages.Children.Add(nextPage);
        search = SearchBox(Text("Поиск по инструментам, моделям и проектам", "Search tools, models and projects"));
        search.TextChanged += (_, _) => { searchTimer.Stop(); searchTimer.Start(); };
        tools.Children.Add(search);
        DockPanel.SetDock(tools, Dock.Top);
        pane.Children.Add(tools);
        usageTable = Table();
        Column(usageTable, Text("Дата", "Date"), nameof(UsageRow.Date), 145, "{}{0:g}");
        Column(usageTable, Text("Инструмент", "Tool"), nameof(UsageRow.Source), 90);
        Column(usageTable, Text("Провайдер", "Provider"), nameof(UsageRow.Provider), 95);
        Column(usageTable, Text("Модель", "Model"), nameof(UsageRow.Model), 150);
        Column(usageTable, Text("Проект", "Project"), nameof(UsageRow.Project), 140);
        Column(usageTable, Text("Сессия", "Session"), nameof(UsageRow.Session), 100);
        Column(usageTable, Text("Вход", "Input"), nameof(UsageRow.Input), 80, "{}{0:N0}");
        Column(usageTable, Text("Кэш", "Cache read"), nameof(UsageRow.Cached), 80, "{}{0:N0}");
        Column(usageTable, Text("Запись кэша", "Cache writes"), nameof(UsageRow.CacheWrite), 90, "{}{0:N0}");
        Column(usageTable, Text("Выход", "Output"), nameof(UsageRow.Output), 80, "{}{0:N0}");
        Column(usageTable, Text("Рассуждения", "Reasoning"), nameof(UsageRow.Reasoning), 95, "{}{0:N0}");
        pane.Children.Add(usageTable);
        return pane;
    }

    private FrameworkElement MakeSubscriptions()
    {
        var panel = new DockPanel();
        var detail = Label(Text("Платежи и оценка API за один период в USD. 100 % — точка окупаемости.",
                                "Payments and API estimate in the same range, in USD. 100% is break-even."), 13, color: secondary);
        detail.TextWrapping = TextWrapping.Wrap;
        detail.Margin = new Thickness(0, 0, 0, 12);
        DockPanel.SetDock(detail, Dock.Top);
        panel.Children.Add(detail);
        comparisons = Table();
        Column(comparisons, Text("Сервис", "Service"), nameof(SubscriptionRow.Service), 140);
        Column(comparisons, Text("Платежи", "Payments"), nameof(SubscriptionRow.Payments), 120, "{}{0:N2}");
        Column(comparisons, Text("По API", "Via API"), nameof(SubscriptionRow.Api), 120, "{}{0:N2}");
        Column(comparisons, Text("Разница", "Difference"), nameof(SubscriptionRow.Difference), 120, "{}{0:N2}");
        Column(comparisons, Text("Окупаемость", "Break-even"), nameof(SubscriptionRow.Ratio), 120, "{}{0:P1}");
        Column(comparisons, Text("Неполная оценка", "Incomplete"), nameof(SubscriptionRow.Incomplete), 140, "{}{0:N0}");
        panel.Children.Add(comparisons);
        return panel;
    }

    private FrameworkElement MakeTariffs()
    {
        var panel = new DockPanel();
        priceSearch = SearchBox(Text("Поиск по модели или провайдеру", "Search models or providers"));
        priceSearch.Margin = new Thickness(0, 0, 0, 10);
        priceSearch.TextChanged += (_, _) => ApplyPriceFilter();
        DockPanel.SetDock(priceSearch, Dock.Top);
        panel.Children.Add(priceSearch);
        tariffTable = Table();
        Column(tariffTable, Text("Провайдер", "Provider"), nameof(PriceRow.Provider), 100);
        Column(tariffTable, Text("Модель", "Model"), nameof(PriceRow.Model), 175);
        Column(tariffTable, Text("Действует с", "Effective from"), nameof(PriceRow.Effective), 95, "{}{0:d}");
        Column(tariffTable, Text("Валюта", "Currency"), nameof(PriceRow.Currency), 75);
        Column(tariffTable, Text("Вход / 1 млн", "Input / 1M"), nameof(PriceRow.Input), 100, "{}{0:0.#####}");
        Column(tariffTable, Text("Выход / 1 млн", "Output / 1M"), nameof(PriceRow.Output), 105, "{}{0:0.#####}");
        Column(tariffTable, Text("Кэш / 1 млн", "Cache / 1M"), nameof(PriceRow.Cached), 100, "{}{0:0.#####}");
        Column(tariffTable, Text("Источник", "Source"), nameof(PriceRow.Source), 190);
        panel.Children.Add(tariffTable);
        return panel;
    }

    private void ApplyPriceFilter()
    {
        if (tariffTable is null) return;
        string query = priceSearch.Text.Trim();
        tariffTable.ItemsSource = prices.Where(price => price.Model.Contains(query, StringComparison.OrdinalIgnoreCase) ||
            price.Provider.Contains(query, StringComparison.OrdinalIgnoreCase)).ToArray();
    }

    private (long From, long Until) Range()
    {
        DateTime from = lastPeriod switch
        {
            0 => DateTime.Today,
            1 => DateTime.Today.AddDays(-6),
            2 => DateTime.Today.AddDays(-29),
            3 => DateTime.Now.AddYears(-1),
            _ => customStart
        };
        DateTime end = lastPeriod == 4 ? customEnd.AddDays(1) : DateTime.Now.AddMilliseconds(1);
        return (new DateTimeOffset(from).ToUnixTimeMilliseconds(), new DateTimeOffset(end).ToUnixTimeMilliseconds());
    }

    private bool PickDates()
    {
        var start = new DatePicker { SelectedDate = customStart };
        var end = new DatePicker { SelectedDate = customEnd, DisplayDateEnd = DateTime.MaxValue.AddDays(-1) };
        var fields = new (string Label, Control Field)[] {
            (Text("С", "From"), start), (Text("По включительно", "Through"), end)
        };
        return ShowForm(Text("Выбрать период", "Choose date range"), fields, () =>
        {
            if (start.SelectedDate is not { } from || end.SelectedDate is not { } until ||
                from.Year < 1970 || from > until || until >= DateTime.MaxValue.Date)
                return false;
            customStart = from;
            customEnd = until;
            return true;
        });
    }

    internal async Task ScanAsync()
    {
        if (disposed) return;
        if (scanning) { scanAgain = true; return; }
        scanning = true;
        do
        {
            scanAgain = false;
            status.Text = Text("Чтение локальных журналов…", "Reading local logs…");
            try
            {
                await RunStore(store => { store.ScanDefault(); return true; });
                status.Text = Text("Сбор активен", "Collection active");
                await RefreshTrayAsync();
                if (IsVisible) await RefreshAsync();
            }
            catch (Exception error) { SetError(Text("Не удалось прочитать все источники.", "Could not read all sources."), error); }
        } while (scanAgain && !disposed);
        scanning = false;
        WatchSources();
    }

    private async Task RefreshTrayAsync()
    {
        long today = new DateTimeOffset(DateTime.Today).ToUnixTimeMilliseconds();
        long now = DateTimeOffset.Now.ToUnixTimeMilliseconds() + 1;
        var report = await RunStore(store => store.Report(today, now));
        TraySummary = Text("TokenStats · сегодня ", "TokenStats · today ") + Number(report.Tokens)
            + Text(" токенов", " tokens");
        StatsChanged?.Invoke();
    }

    private async Task RefreshAsync()
    {
        if (!IsVisible || disposed) return;
        var (from, until) = Range();
        int request = ++refreshRevision;
        int offset = page * PageSize;
        string filter = search.Text.Trim();
        try
        {
            var result = await RunStore(store => (
                Report: store.Report(from, until),
                Usage: store.History(from, until, filter, offset, PageSize + 1),
                Prices: store.Tariffs
            ));
            if (disposed || request != refreshRevision) return;
            tokenValue.Text = Number(result.Report.Tokens);
            apiValue.Text = Money(result.Report.Api);
            paymentValue.Text = Money(result.Report.Payments);
            counts.Text = Text("События ", "Events ") + Number(result.Report.Events)
                + Text("  ·  Без полной оценки ", "  ·  Incomplete estimates ") + Number(result.Report.Incomplete);
            localValue.Text = Text("Токены локальных моделей ", "Local model tokens ") + Number(result.Report.LocalTokens);
            usageTable.ItemsSource = result.Usage.Take(PageSize).Select(usage => new UsageRow(
                DateTimeOffset.FromUnixTimeMilliseconds(usage.Timestamp).LocalDateTime,
                usage.Source, usage.Provider, usage.Model, usage.Project, usage.Session,
                usage.Input, usage.Cached, usage.CacheWrite, usage.Output, usage.Reasoning)).ToArray();
            previousPage.IsEnabled = page > 0;
            nextPage.IsEnabled = result.Usage.Count > PageSize;
            pageLabel.Text = Text("Стр. ", "Page ") + Number(page + 1);
            prices = result.Prices.Select(tariff => new PriceRow(tariff.Provider, tariff.Model,
                DateTimeOffset.FromUnixTimeMilliseconds(tariff.EffectiveAt).LocalDateTime, tariff.Currency,
                tariff.Input, tariff.Output, tariff.Cached, tariff.Source)).ToArray();
            ApplyPriceFilter();
            var entries = result.Report.Comparisons.Select(row => new SubscriptionRow(
                row.Service, row.Payments, row.Api, row.Difference, row.Ratio, row.Incomplete)).ToArray();
            comparisons.ItemsSource = entries;
            UpdateChart(entries);
        }
        catch (Exception error) { SetError(Text("Не удалось загрузить отчёт.", "Could not load the report."), error); }
    }

    private void UpdateChart(IReadOnlyList<SubscriptionRow> entries)
    {
        chart.Children.Clear();
        benchMark.Visibility = entries.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (entries.Count == 0) return;
        decimal maximum = entries.Max(row => Math.Max(row.Payments ?? 0, row.Api ?? 0));
        foreach (var row in entries.Take(5))
        {
            var group = new StackPanel();
            group.Children.Add(Label(row.Service, 14, FontWeights.SemiBold));
            group.Children.Add(Bar(Text("API", "API"), row.Api, maximum, accent));
            group.Children.Add(Bar(Text("Платежи", "Payments"), row.Payments, maximum,
                ColorBrush(settings.Theme == "dark" ? "#56C2A8" : "#128471")));
            chart.Children.Add(new Border { Background = surface, BorderBrush = border, BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10), Padding = new Thickness(12, 8, 12, 8),
                Margin = new Thickness(0, 0, 0, 6), Child = group });
        }
    }

    private FrameworkElement Bar(string title, decimal? value, decimal maximum, Brush fill)
    {
        var row = new Grid { Margin = new Thickness(0, 5, 0, 0) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(105) });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(135) });
        row.Children.Add(Label(title, 12, color: secondary));
        var track = new Grid { Height = 6, VerticalAlignment = VerticalAlignment.Center, Background = border };
        Grid.SetColumn(track, 1);
        var stripe = new Border { Background = fill, CornerRadius = new CornerRadius(3), HorizontalAlignment = HorizontalAlignment.Left };
        double ratio = maximum > 0 ? (double)((value ?? 0) / maximum) : 0;
        track.SizeChanged += (_, _) => stripe.Width = track.ActualWidth * ratio;
        track.Children.Add(stripe);
        row.Children.Add(track);
        var amount = Label(Money(value), 12, color: secondary);
        amount.HorizontalAlignment = HorizontalAlignment.Right;
        Grid.SetColumn(amount, 2);
        row.Children.Add(amount);
        return row;
    }

    private async Task<T> RunStore<T>(Func<Store, T> operation)
    {
        await database.WaitAsync();
        try
        {
            return await Task.Run(() =>
            {
                using var store = new Store(storagePath);
                return operation(store);
            });
        }
        finally { database.Release(); }
    }

    internal void WatchSources()
    {
        if (disposed) return;
        foreach (var (_, path) in Store.DefaultSources())
        {
            bool directory = Directory.Exists(path);
            string? parent = directory ? path : Path.GetDirectoryName(path);
            if (parent is null || !Directory.Exists(parent)) continue;
            if (watchers.TryGetValue(path, out var existing))
            {
                if (existing.IsDirectory == directory) continue;
                existing.Watcher.Dispose();
                watchers.Remove(path);
            }
            try
            {
                var watcher = new FileSystemWatcher(parent, directory ? "*" : Path.GetFileName(path) + "*")
                {
                    IncludeSubdirectories = directory,
                    NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite
                };
                watcher.Changed += (_, _) => ScheduleScan();
                watcher.Created += (_, _) => ScheduleScan();
                watcher.Deleted += (_, _) => ScheduleScan();
                watcher.Renamed += (_, _) => ScheduleScan();
                watcher.Error += (_, _) => ScheduleScan();
                watcher.EnableRaisingEvents = true;
                watchers.Add(path, (watcher, directory));
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            { SetError(Text("Часть источников доступна только при ручном импорте.", "Some sources require manual import."), error); }
        }
    }

    private void ScheduleScan()
    {
        if (Dispatcher.HasShutdownStarted || Interlocked.Exchange(ref watcherScheduled, 1) != 0) return;
        _ = Dispatcher.BeginInvoke(() =>
        {
            Interlocked.Exchange(ref watcherScheduled, 0);
            if (disposed) return;
            watcherTimer.Stop();
            watcherTimer.Start();
        });
    }

    private async Task ChooseFolder(string source)
    {
        var picker = new OpenFolderDialog { Title = Text("Выбрать папку с журналами", "Choose a log folder") };
        if (picker.ShowDialog(this) == true) await ImportAsync(picker.FolderName, source);
    }

    private async Task ChooseFile(string source)
    {
        bool local = source is "ollama" or "lmstudio";
        var picker = new OpenFileDialog
        {
            CheckFileExists = true,
            Title = local ? Text("Выбрать сохранённый ответ модели", "Choose a saved model response") :
                Text("Выбрать файл источника", "Choose a source file"),
            Filter = source == "opencode" ? "SQLite|*.db;*.sqlite;*.sqlite3|*.*|*.*" : "JSON / JSONL|*.json;*.jsonl;*.ndjson"
        };
        if (picker.ShowDialog(this) == true) await ImportAsync(picker.FileName, source);
    }

    private async Task ImportAsync(string path, string source)
    {
        try
        {
            status.Text = Text("Импорт…", "Importing…");
            await RunStore(store => { store.Import(path, source); return true; });
            status.Text = Text("Импорт завершён", "Import complete");
            await RefreshTrayAsync();
            await RefreshAsync();
        }
        catch (Exception error) { SetError(Text("Не удалось импортировать источник.", "Could not import the source."), error); }
    }

    private async Task AddSubscriptionAsync()
    {
        var service = SearchBox("");
        var plan = SearchBox("");
        var source = new ComboBox { IsEditable = true, ItemsSource = new[] { "codex", "claude", "opencode" }, SelectedIndex = 0 };
        var fee = SearchBox("");
        var currency = SearchBox("");
        currency.Text = "USD";
        var start = new DatePicker { SelectedDate = DateTime.Today };
        var months = SearchBox("");
        months.Text = "1";
        var fields = new (string Label, Control Field)[]
        {
            (Text("Сервис", "Service"), service), (Text("План", "Plan"), plan), (Text("Инструмент", "Tool"), source),
            (Text("Стоимость", "Fee"), fee), (Text("Валюта", "Currency"), currency),
            (Text("Начало", "Starts"), start), (Text("Период, месяцев", "Period, months"), months)
        };
        decimal cost = 0;
        int cycle = 0;
        if (!ShowForm(Text("Добавить подписку", "Add subscription"), fields, () =>
                !string.IsNullOrWhiteSpace(service.Text) && !string.IsNullOrWhiteSpace(plan.Text) &&
                !string.IsNullOrWhiteSpace(source.Text) && start.SelectedDate is { Year: >= 1970 } &&
                currency.Text.Trim().Length == 3 && decimal.TryParse(fee.Text.Trim().Replace(',', '.'),
                    NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out cost) && cost >= 0 &&
                int.TryParse(months.Text, out cycle) && cycle is >= 1 and <= 120))
            return;
        // Snapshot control values on the dispatcher before using the store worker.
        string serviceName = service.Text.Trim(), planName = plan.Text.Trim(), tool = source.Text.Trim();
        string code = currency.Text.Trim().ToUpperInvariant();
        DateTimeOffset beginning = new(start.SelectedDate!.Value);
        try
        {
            await RunStore(store =>
            {
                store.SaveSubscription(serviceName, planName, tool, cost, code, beginning, cycle);
                return true;
            });
            tabs.SelectedIndex = 2;
            await RefreshAsync();
        }
        catch (Exception error) { SetError(Text("Не удалось сохранить подписку.", "Could not save subscription."), error); }
    }

    private async Task ExportAsync()
    {
        var dialog = new SaveFileDialog { Filter = "JSON|*.json|CSV|*.csv", FileName = "TokenStats", AddExtension = true };
        if (dialog.ShowDialog(this) != true) return;
        var (from, until) = Range();
        try
        {
            string path = dialog.FileName;
            await RunStore(store => { store.Export(path, from, until); return true; });
            status.Text = Text("Экспорт готов", "Export complete");
        }
        catch (Exception error) { SetError(Text("Экспорт не удался.", "Export failed."), error); }
    }

    private async Task BackupAsync()
    {
        var dialog = new SaveFileDialog { Filter = "SQLite|*.sqlite", FileName = "TokenStats-backup", AddExtension = true };
        if (dialog.ShowDialog(this) != true) return;
        try
        {
            string path = dialog.FileName;
            await RunStore(store => { store.Backup(path); return true; });
            status.Text = Text("Резервная копия сохранена", "Backup saved");
        }
        catch (Exception error) { SetError(Text("Резервное копирование не удалось.", "Backup failed."), error); }
    }

    private bool ShowForm(string title, IEnumerable<(string Label, Control Field)> fields, Func<bool> validate)
    {
        var dialog = new Window
        {
            Owner = this, Title = title, ShowInTaskbar = false, ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterOwner, Width = 430,
            SizeToContent = SizeToContent.Height, Background = canvas, Foreground = ink, Language = Language
        };
        var content = new StackPanel { Margin = new Thickness(20) };
        foreach (var (label, input) in fields)
        {
            var line = new Grid { Margin = new Thickness(0, 0, 0, 10) };
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(132) });
            line.ColumnDefinitions.Add(new ColumnDefinition());
            var caption = Label(label, 13);
            caption.VerticalAlignment = VerticalAlignment.Center;
            line.Children.Add(caption);
            Grid.SetColumn(input, 1);
            System.Windows.Automation.AutomationProperties.SetName(input, label);
            line.Children.Add(input);
            content.Children.Add(line);
        }
        var error = Label("", 12, color: ColorBrush("#CA4B44"));
        error.TextWrapping = TextWrapping.Wrap;
        content.Children.Add(error);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        var cancel = Button(Text("Отмена", "Cancel"));
        var apply = Button(Text("Сохранить", "Save"));
        cancel.IsCancel = true;
        apply.IsDefault = true;
        apply.Margin = new Thickness(8, 0, 0, 0);
        apply.Click += (_, _) =>
        {
            if (validate()) dialog.DialogResult = true;
            else error.Text = Text("Проверьте значения полей.", "Check the entered values.");
        };
        buttons.Children.Add(cancel);
        buttons.Children.Add(apply);
        content.Children.Add(buttons);
        dialog.Content = content;
        return dialog.ShowDialog() == true;
    }

    private void SetError(string message, Exception error) => status.Text = message + " (" + error.GetType().Name + ")";

    private Border Card(string title, out TextBlock value)
    {
        var panel = new StackPanel();
        panel.Children.Add(Label(title, 13, color: secondary));
        value = Label("—", 23, FontWeights.SemiBold);
        value.Margin = new Thickness(0, 5, 0, 0);
        panel.Children.Add(value);
        return new Border { Background = surface, BorderBrush = border, BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12), Padding = new Thickness(14), Margin = new Thickness(5), Child = panel };
    }

    private TextBlock Label(string title, double size, FontWeight? weight = null, Brush? color = null) =>
        new() { Text = title, FontSize = size, FontWeight = weight ?? FontWeights.Normal, Foreground = color ?? ink,
            TextTrimming = TextTrimming.CharacterEllipsis };

    private static Button Button(string title) => new() { Content = title, Padding = new Thickness(12, 5, 12, 5) };
    private TabItem Tab(string title, FrameworkElement content) =>
        new() { Header = title, Content = content, Padding = new Thickness(12, 7, 12, 7), Foreground = SystemColors.ControlTextBrush };

    private TextBox SearchBox(string label)
    {
        var box = new TextBox { Padding = new Thickness(9, 5, 9, 5), MinWidth = 100,
            Background = surface, Foreground = ink, BorderBrush = border, CaretBrush = ink };
        if (!string.IsNullOrEmpty(label))
        {
            box.ToolTip = label;
            System.Windows.Automation.AutomationProperties.SetName(box, label);
        }
        return box;
    }

    private DataGrid Table() => new()
    {
        AutoGenerateColumns = false, IsReadOnly = true, EnableRowVirtualization = true, EnableColumnVirtualization = true,
        GridLinesVisibility = DataGridGridLinesVisibility.Horizontal, HeadersVisibility = DataGridHeadersVisibility.Column,
        SelectionMode = DataGridSelectionMode.Single, MinRowHeight = 28, Background = surface, Foreground = ink,
        RowBackground = surface, AlternatingRowBackground = canvas, HorizontalGridLinesBrush = border, BorderBrush = border
    };

    private void Column(DataGrid target, string header, string path, double width, string? format = null)
    {
        var binding = new Binding(path) { StringFormat = format, ConverterCulture = Culture, TargetNullValue = "—" };
        target.Columns.Add(new DataGridTextColumn { Header = header, Binding = binding, Width = new DataGridLength(width) });
    }

    private static void AddMenu(ItemsControl parent, string title, Func<Task> command)
    {
        var item = new MenuItem { Header = title };
        item.Click += async (_, _) => await command();
        parent.Items.Add(item);
    }

    private static bool UseDarkTheme()
    {
        const string key = @"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize";
        return Registry.GetValue(key, "AppsUseLightTheme", 1) is 0;
    }

    private static SolidColorBrush ColorBrush(string value)
    {
        var brush = new SolidColorBrush((Color)ColorConverter.ConvertFromString(value)!);
        brush.Freeze();
        return brush;
    }

    public void Dispose()
    {
        disposed = true;
        watcherTimer.Stop();
        searchTimer.Stop();
        foreach (var watcher in watchers.Values) watcher.Watcher.Dispose();
        watchers.Clear();
    }
}
