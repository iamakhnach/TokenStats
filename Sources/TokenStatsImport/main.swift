import Darwin
import Foundation
import TokenStatsCore

let usage = """
Usage: tokenstats-import --db PATH [--codex PATH] [--claude PATH] [--gemini PATH] [--opencode PATH]
       [--qwen PATH] [--cline PATH] [--roo PATH] [--kilo PATH]
       [--copilot PATH] [--cursor BILLING_JSON] [--ollama JSON_OR_JSONL] [--lm-studio JSON_OR_JSONL] [--watch]
Source options replace their default locations. All paths except --db and --opencode can be repeated.
"""

func run() throws -> Bool {
    var args = CommandLine.arguments.dropFirst().makeIterator()
    let home = FileManager.default.homeDirectoryForCurrentUser
    let env = ProcessInfo.processInfo.environment
    func root(_ key: String, fallback: String) -> URL {
        env[key].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(fallback)
    }
    let codexHome = root("CODEX_HOME", fallback: ".codex")
    let claudeHome = root("CLAUDE_CONFIG_DIR", fallback: ".claude")
    var database: URL?
    var codex: [URL] = []
    var claude: [URL] = []
    var gemini: [URL] = []
    var openCode: URL?
    var watch = false
    var cursorPages: [URL] = []
    var localResponses: [LocalUsageImporter.Runtime: [URL]] = [:]
    var extraPaths: [AdditionalSource: [URL]] = [:]

    while let option = args.next() {
        if option == "--help" { print(usage); return true }
        if option == "--watch" { watch = true; continue }
        let additional = option.hasPrefix("--") ? AdditionalSource(rawValue: String(option.dropFirst(2))) : nil
        let runtime = option.hasPrefix("--") ? LocalUsageImporter.Runtime(rawValue: String(option.dropFirst(2))) : nil
        guard additional != nil || runtime != nil || ["--db", "--codex", "--claude", "--gemini", "--opencode", "--cursor"].contains(option),
              let path = args.next(), !path.isEmpty, !path.hasPrefix("--") else {
            fputs(usage + "\n", stderr)
            return false
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let runtime {
            localResponses[runtime, default: []].append(url)
            continue
        }
        if let additional {
            extraPaths[additional, default: []].append(url)
            continue
        }
        switch option {
        case "--db": database = url
        case "--codex": codex.append(url)
        case "--claude": claude.append(url)
        case "--gemini": gemini.append(url)
        case "--opencode": openCode = url
        case "--cursor": cursorPages.append(url)
        default: break
        }
    }

    guard let database, database.pathExtension == "sqlite" else {
        fputs("A TokenStats destination ending in .sqlite is required.\n", stderr)
        return false
    }
    if codex.isEmpty { codex = ["sessions", "archived_sessions"].map { codexHome.appendingPathComponent($0) } }
    if claude.isEmpty { claude = [claudeHome.appendingPathComponent("projects")] }
    if gemini.isEmpty { gemini = [root("GEMINI_CLI_HOME", fallback: "").appendingPathComponent(".gemini/tmp")] }
    let openCodeDB = openCode ?? root("XDG_DATA_HOME", fallback: ".local/share")
        .appendingPathComponent("opencode/opencode.db")

    // Use a private permissions mask for a new destination and its WAL files.
    umask(0o077)
    let store = try UsageStore(url: database)
    let codexImporter = JSONLogImporter(store: store, source: .codex)
    let claudeImporter = JSONLogImporter(store: store, source: .claude)
    let geminiImporter = JSONLogImporter(store: store, source: .gemini)
    let openCodeImporter = OpenCodeImporter(store: store)
    let active = AdditionalSource.allCases.map { ($0, extraPaths[$0] ?? $0.defaultPaths) }
    let scan = {
        var reports = ["codex": codexImporter.scan(codex), "claude": claudeImporter.scan(claude),
                       "gemini": geminiImporter.scan(gemini), "opencode": openCodeImporter.scan(openCodeDB)]
        for (source, paths) in active { reports[source.rawValue] = source.scan(paths, into: store) }
        if !cursorPages.isEmpty { reports["cursor"] = CursorBillingImporter(store: store).scan(cursorPages) }
        for (runtime, paths) in localResponses {
            reports[runtime.rawValue] = LocalUsageImporter(store: store, runtime: runtime).scan(paths)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if let data = try? encoder.encode(reports) {
            print(String(decoding: data, as: UTF8.self))
            fflush(stdout)
        }
        return reports.values.allSatisfy { $0.failures == 0 }
    }
    if watch {
        let extras = active.flatMap { $0.0.watchers(for: $0.1) }
        let directories = codex + claude + gemini + [openCodeDB.deletingLastPathComponent()] + extras
        let savedResponses = cursorPages + localResponses.values.flatMap { $0 }
        try watchChanges(directories + savedResponses) {
            _ = scan()
        }
        return true
    }
    return scan()
}

do { exit(try run() ? 0 : 1) }
catch UsageStoreError.sqlite(let code) {
    fputs("TokenStats database error: \(code)\n", stderr)
    exit(1)
} catch {
    fputs("TokenStats initialization failed.\n", stderr)
    exit(1)
}
