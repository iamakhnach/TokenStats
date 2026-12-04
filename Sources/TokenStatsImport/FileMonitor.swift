import Foundation
import TokenStatsCore

func watchChanges(_ urls: [URL], refresh: @escaping () -> Void) throws {
    let monitor = try FileMonitor(paths: urls, refresh: refresh)
    withExtendedLifetime(monitor) {
        refresh()
        RunLoop.main.run()
    }
}
