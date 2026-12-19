import AppKit

/// Display name and icon for an audio source's bundle ID (the mixer keys stay bundle IDs).
/// Helpers inside an app bundle resolve to the outer app (Chrome Helper → Google Chrome). WebKit's shared media
/// process is one ID for several apps, so it is labelled with the apps currently using it. Daemons get a readable
/// name and a generic icon. Main thread only; results are cached per ID.
enum AppIdentity {
    struct Info { let name: String; let icon: NSImage; let detail: String }
    private static var cache: [String: Info] = [:]

    static func info(_ bundleID: String) -> Info {
        if let hit = cache[bundleID] { return hit }
        let info = resolve(bundleID)
        cache[bundleID] = info
        return info
    }

    /// Forget cached entries (e.g. after apps launch or quit, so shared WebKit labels stay current).
    static func refresh() { cache.removeAll(); systemCache.removeAll() }

    // Only a presentation filter. WebKit can carry audio from third-party apps.
    private static var systemCache: [String:Bool] = [:]
    static func isSystemSource(_ id:String) -> Bool {
        if let cached = systemCache[id] { return cached }
        if ["systemsoundserverd", "coreaudiod", "audiomxd", "SystemUIServer"].contains(id) { return true }
        guard id.hasPrefix("com.apple."), !id.hasPrefix("com.apple.WebKit.") else { return false }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)
            ?? NSRunningApplication.runningApplications(withBundleIdentifier:id).first?.bundleURL
        let path = url.flatMap(outermostApp)?.path ?? ""
        // Don't hide actual apps such as Music, Safari, FaceTime or QuickTime.
        // Safari can be mounted under Preboot/Cryptexes rather than /Applications.
        let hidden = !path.contains("/Applications/") && !["com.apple.Music", "com.apple.Safari", "com.apple.QuickTimePlayerX", "com.apple.FaceTime", "com.apple.TV", "com.apple.podcasts"].contains(id)
        systemCache[id] = hidden
        return hidden
    }

    static func mixerIDs(_ ids:Set<String>, showSystem:Bool) -> Set<String> {
        showSystem ? ids : ids.filter { !isSystemSource($0) }
    }

    private static func resolve(_ id: String) -> Info {
        let ws = NSWorkspace.shared
        if id.hasPrefix("com.apple.WebKit.") {
            // "Safari Graphics and Media", "Mail Web Content" … → the owning apps' names.
            let owners = NSRunningApplication.runningApplications(withBundleIdentifier: id).compactMap { app -> String? in
                guard let n = app.localizedName else { return nil }
                for suffix in [" Graphics and Media", " Web Content", " Networking"] where n.hasSuffix(suffix) { return String(n.dropLast(suffix.count)) }
                return nil
            }
            // Keep owners that are Dock or menu-bar apps; background agents like WebThumbnailExtension are noise.
            let regular = Set(ws.runningApplications.filter { $0.activationPolicy != .prohibited }.compactMap(\.localizedName))
            let names = Array(Set(owners).intersection(regular)).sorted()
            let safari = ws.urlForApplication(withBundleIdentifier: "com.apple.Safari")
            let icon = names.contains("Safari") || names.isEmpty ? safari.map { ws.icon(forFile: $0.path) } : nil
            return Info(name: names.isEmpty ? "Web audio" : "Web audio · " + names.joined(separator: ", "),
                        icon: icon ?? generic, detail: id)
        }
        if let url = ws.urlForApplication(withBundleIdentifier: id) ?? NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.bundleURL {
            let app = outermostApp(url) ?? url
            if app.pathExtension == "app" {
                let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
                // A helper inside the app (Chrome renderer, Electron GPU) is a separate audio source: say so.
                let helper = app != url || Bundle(url: app)?.bundleIdentifier.map { $0 != id } == true
                return Info(name: helper ? name + " · helper" : name, icon: ws.icon(forFile: app.path), detail: id)
            }
        }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first, let n = running.localizedName {
            return Info(name: n, icon: running.icon ?? generic, detail: id)
        }
        return Info(name: readable(id), icon: generic, detail: id)
    }

    /// `/Applications/Google Chrome.app/Contents/…/Helper.app` → `/Applications/Google Chrome.app`.
    private static func outermostApp(_ url: URL) -> URL? {
        var path = ""
        for part in url.pathComponents {
            path = path.isEmpty ? part : (path as NSString).appendingPathComponent(part)
            if part.hasSuffix(".app") { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// `com.apple.CoreSpeech` → "CoreSpeech", `systemsoundserverd` → "systemsoundserverd".
    private static func readable(_ id: String) -> String { id.split(separator: ".").last.map(String.init) ?? id }

    private static var generic: NSImage {
        NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
    }
}
