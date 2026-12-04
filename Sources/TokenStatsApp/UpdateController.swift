import AppKit

final class UpdateController {
    private let defaults: UserDefaults
    private let tr: (String, String) -> String
    private let worker = DispatchQueue(label: "TokenStats.updates", qos: .utility)
    private var timer: Timer?
    private var lastAttempt = Date.distantPast
    private var checking = false
    private var downloading = false
    private var pending: AppRelease?
    private var seenVersion: String?
    var onChange: (() -> Void)?

    init(defaults: UserDefaults, translate: @escaping (String, String) -> String) {
        self.defaults = defaults
        self.tr = translate
        defaults.register(defaults: [AppUpdates.automaticKey: true, AppUpdates.intervalKey: 24])
    }

    var hasUpdate: Bool { pending != nil }

    func schedule() {
        timer?.invalidate()
        guard defaults.bool(forKey: AppUpdates.automaticKey) else { timer = nil; return }
        check(interactive: false)
        timer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in
            self?.check(interactive: false)
        }
        timer?.tolerance = 300
    }

    func stop() { timer?.invalidate(); timer = nil }

    func check(interactive: Bool) {
        guard !checking else {
            if interactive { info(tr("Проверка уже идёт", "Update check in progress")) }
            return
        }
        let now = Date()
        if !interactive {
            let lastSuccess = defaults.object(forKey: "lastSuccessfulAppUpdateCheck") as? Date ?? .distantPast
            let interval = Double(defaults.integer(forKey: AppUpdates.intervalKey)) * 3_600
            guard !(0..<interval).contains(now.timeIntervalSince(lastSuccess)),
                  !(0..<3_600).contains(now.timeIntervalSince(lastAttempt)) else { return }
        }
        lastAttempt = now
        checking = true
        worker.async { [weak self] in
            let release = Result { try AppUpdates.latest() }
            DispatchQueue.main.async { self?.finished(release, interactive: interactive) }
        }
    }

    private func finished(_ result: Result<AppRelease, Error>, interactive: Bool) {
        checking = false
        switch result {
        case .success(let release):
            defaults.set(Date(), forKey: "lastSuccessfulAppUpdateCheck")
            guard let current = ReleaseVersion(AppUpdates.version), let latest = ReleaseVersion(release.tag_name)
            else { return }
            if current < latest {
                pending = release
                if interactive || (seenVersion != release.tag_name && NSApp.keyWindow?.isVisible == true) {
                    seenVersion = release.tag_name
                    offer(release)
                }
            } else {
                pending = nil
                if interactive { info(tr("Установлена последняя версия", "You have the latest version") + " · " + AppUpdates.version) }
            }
        case .failure(let error):
            guard interactive else { break }
            let message: String
            if case UpdateError.noGitHubCLI = error {
                message = tr("Для этого приватного репозитория требуется GitHub CLI.", "This private repository requires GitHub CLI.")
            } else {
                message = tr("Не удалось проверить релиз. Проверьте сеть и вход в GitHub CLI.",
                             "Unable to check the release. Check connectivity and GitHub CLI sign-in.")
            }
            info(message)
        }
        onChange?()
    }

    func showPending() {
        if let pending { offer(pending) }
        else { check(interactive: true) }
    }

    func settings() {
        let dialog = NSAlert()
        dialog.messageText = tr("Обновления TokenStats", "TokenStats updates")
        dialog.informativeText = tr("Установленная версия ", "Installed version ") + AppUpdates.version
            + "\n" + AppUpdates.repository
            + "\n" + tr("Приватный репозиторий использует вход через GitHub CLI.", "A private repository uses your GitHub CLI sign-in.")
        let enabled = NSButton(checkboxWithTitle: tr("Проверять автоматически", "Check automatically"), target: nil, action: nil)
        enabled.state = defaults.bool(forKey: AppUpdates.automaticKey) ? .on : .off
        let frequency = NSPopUpButton()
        let hours = [24, 72, 168]
        frequency.addItems(withTitles: [tr("Раз в день", "Daily"), tr("Раз в три дня", "Every three days"), tr("Раз в неделю", "Weekly")])
        frequency.selectItem(at: hours.firstIndex(of: defaults.integer(forKey: AppUpdates.intervalKey)) ?? 0)
        let content = NSStackView(views: [enabled, frequency])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.frame.size = content.fittingSize
        dialog.accessoryView = content
        dialog.addButton(withTitle: tr("Сохранить", "Save"))
        dialog.addButton(withTitle: tr("Отмена", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        defaults.set(enabled.state == .on, forKey: AppUpdates.automaticKey)
        defaults.set(hours[max(0, frequency.indexOfSelectedItem)], forKey: AppUpdates.intervalKey)
        schedule()
    }

    private func offer(_ release: AppRelease) {
        guard !downloading else { return }
        let dialog = NSAlert()
        dialog.messageText = tr("Доступна версия ", "Version available ") + release.tag_name
        dialog.informativeText = tr("Скачайте проверенный ZIP из GitHub Releases. После распаковки замените TokenStats.app.",
                                    "Download the verified ZIP from GitHub Releases. Replace TokenStats.app after extracting it.")
        dialog.addButton(withTitle: tr("Скачать…", "Download…"))
        dialog.addButton(withTitle: tr("Позже", "Later"))
        NSApp.activate(ignoringOtherApps: true)
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        let picker = NSSavePanel()
        picker.nameFieldStringValue = "TokenStats-\(release.tag_name)-macOS.zip"
        picker.begin { [weak self] response in
            guard let self, response == .OK, let url = picker.url else { return }
            downloading = true
            worker.async {
                let result = Result { try AppUpdates.download(release, to: url) }
                DispatchQueue.main.async {
                    self.downloading = false
                    switch result {
                    case .success: NSWorkspace.shared.activateFileViewerSelecting([url])
                    case .failure: self.info(self.tr("Не удалось скачать или проверить ZIP.", "Could not download or verify the ZIP."))
                    }
                }
            }
        }
    }

    private func info(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.keyWindow, window.attachedSheet == nil { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }
}
