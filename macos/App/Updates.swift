import AppKit

struct GitHubRelease: Decodable {
    let tagName: String
    let assets: [GitHubReleaseAsset]
    // Drafts are only visible to authorised callers, but a pre-release can be
    // the newest entry returned by /releases. Do not offer either as an update.
    let prerelease: Bool?
    let draft: Bool?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
        case prerelease
        case draft
    }
}

struct GitHubReleaseAsset: Decodable {
    let name: String
    let downloadURL: URL
    // Optional so that one legacy asset without a digest does not make the
    // whole release list undecodable. A release is only offered when the asset
    // we need actually carries a digest; the privileged installer still
    // refuses to run without one.
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case downloadURL = "browser_download_url"
        case digest
    }
}

extension AppDelegate {
    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var versionTitle: String {
        "Версия \(currentVersion)"
    }

    func displayVersion(_ version: String) -> String {
        version.first == "v" || version.first == "V" ? String(version.dropFirst()) : version
    }

    // A tag may carry a suffix such as v2.0.1-beta while the bundle only ever
    // holds the numeric part, so compare against that.
    private func bundledVersion(_ releaseVersion: String) -> String {
        let shown = displayVersion(releaseVersion)
        return shown.split(separator: "-", maxSplits: 1).first.map(String.init) ?? shown
    }

    private func isNewer(_ candidate: String, than installed: String) -> Bool {
        bundledVersion(candidate).compare(displayVersion(installed),
            options: [.numeric, .caseInsensitive]) == .orderedDescending
    }

    func checkForUpdate() {
        if checkingForUpdate || updating || service.busy || service.exiting { return }
        checkingForUpdate = true
        let url = URL(string: releaseURL.absoluteString + "?per_page=1")!
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("zapret-mac", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            var release: GitHubRelease?
            var completed = false
            if let response = response as? HTTPURLResponse, response.statusCode == 200,
               let data, let decoded = try? JSONDecoder().decode([GitHubRelease].self, from: data),
               let latest = decoded.first {
                completed = true
                if latest.draft != true, latest.prerelease != true,
                   latest.assets.contains(where: { $0.name == self.releaseAssetName && $0.digest?.isEmpty == false }),
                   self.isNewer(latest.tagName, than: self.currentVersion) {
                    release = latest
                }
            }
            DispatchQueue.main.async {
                self.checkingForUpdate = false
                if completed { self.availableRelease = release }
                self.refreshMenu()
            }
        }.resume()
    }

    // Hands the release tag to the service and lets it do the downloading:
    // see update-app.sh for why the privileged side refuses to trust an
    // archive or a digest chosen by this process.
    @objc func installUpdate() {
        guard !updating, !service.busy, !service.testing, let release = availableRelease else { return }
        updating = true
        refreshMenu()
        let wasRunning = service.running
        let connection = ServiceControl.makeConnection()
        connection.resume()
        let failed: (String) -> Void = { [weak self] message in
            connection.invalidate()
            DispatchQueue.main.async {
                self?.updating = false
                self?.refreshMenu()
                self?.showError(message)
            }
        }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
            failed("Служба недоступна.\n" + error.localizedDescription)
        }) as? ZapretServiceControl else {
            failed("Служба недоступна.")
            return
        }
        proxy.installUpdate(tag: release.tagName,
                            appProcess: ProcessInfo.processInfo.processIdentifier,
                            wasRunning: wasRunning) { status, output in
            connection.invalidate()
            if status == 0 {
                // update-app.sh waits for this process to exit before it
                // replaces the bundle, then reopens the new copy.
                DispatchQueue.main.async { NSApp.terminate(nil) }
            } else {
                failed(output.isEmpty ? "Не удалось установить обновление." : output)
            }
        }
    }

    func showPendingUpdateError() {
        let file = dataRoot.appendingPathComponent("update-error")
        guard let message = try? String(contentsOf: file, encoding: .utf8), !message.isEmpty else { return }
        try? fileManager.removeItem(at: file)
        showError(message)
    }
}
