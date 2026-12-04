import Foundation

public enum AdditionalSource: String, CaseIterable, Sendable {
    case qwen, cline, roo, kilo, copilot

    public var name: String {
        switch self {
        case .qwen: return "Qwen Code"
        case .cline: return "Cline"
        case .roo: return "Roo Code"
        case .kilo: return "Kilo Code"
        case .copilot: return "GitHub Copilot CLI"
        }
    }

    public var settingKey: String { "additionalSource_" + rawValue }

    public var defaultPaths: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        func root(_ variable: String, _ fallback: String) -> URL {
            if let value = environment[variable], !value.isEmpty { return URL(fileURLWithPath: value) }
            return home.appendingPathComponent(fallback)
        }
        switch self {
        case .qwen: return [root("QWEN_HOME", ".qwen").appendingPathComponent("projects")]
        case .copilot: return [home.appendingPathComponent("Library/Application Support/TokenStats/CopilotUsage")]
        case .kilo: return [root("XDG_DATA_HOME", ".local/share").appendingPathComponent("kilo/kilo.db")]
        case .cline, .roo:
            let identifier = self == .cline ? "saoudrizwan.claude-dev" : "rooveterinaryinc.roo-cline"
            let support = home.appendingPathComponent("Library/Application Support")
            return ["Code", "Code - Insiders", "VSCodium", "Cursor"].map {
                support.appendingPathComponent("\($0)/User/globalStorage/\(identifier)/tasks")
            }
        }
    }

    public func scan(_ paths: [URL], into store: UsageStore) -> ImportReport {
        switch self {
        case .qwen: return JSONLogImporter(store: store, source: .qwen).scan(paths)
        case .cline: return JSONLogImporter(store: store, source: .cline).scan(paths)
        case .copilot: return JSONLogImporter(store: store, source: .copilot).scan(paths)
        case .roo: return JSONLogImporter(store: store, source: .roo).scan(paths)
        case .kilo:
            var total = ImportReport()
            for path in Set(paths.map(\.standardizedFileURL)) {
                let report = OpenCodeImporter(store: store, flavor: .kilo).scan(path)
                total.files += report.files
                total.events += report.events
                total.failures += report.failures
                total.malformed += report.malformed
                for (error, count) in report.errors { total.errors[error, default: 0] += count }
            }
            return total
        }
    }

    public func watchers(for paths: [URL]) -> [URL] {
        self == .kilo ? paths.map { $0.deletingLastPathComponent() } : paths
    }
}
