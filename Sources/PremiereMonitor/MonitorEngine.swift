import Foundation
import Darwin
import SwiftUI
import AppKit
import IOKit.pwr_mgt
import UserNotifications

@MainActor
final class MonitorEngine: ObservableObject {
    static let shared = MonitorEngine()

    @Published var videos: [MonitoredVideo]
    @Published var channels: [TrackedChannel]
    @Published var discoveredVideos: [DiscoveredVideo]
    @Published var logLines: [String] = []
    @Published var downloadProgress: [UUID: String] = [:]
    @Published var settings: AppSettings {
        didSet { Store.saveSettings(settings) }
    }
    /// Active "something's wrong" warnings, shown as a banner at the top of the main
    /// window — originally just missing permissions, now anything that could quietly
    /// wreck a download (e.g. "disk-space"). Keyed by a stable id per check (e.g.
    /// "cookie-access") so a check can add/remove just its own line without touching
    /// anyone else's — meant to grow as more checks get added, not stay a single
    /// hardcoded message. Added 26-09-2026 after a TCC block on Chrome's cookie folder
    /// ran silently for over an hour with nothing but a log line to show for it.
    @Published var permissionWarnings: [String: String] = [:]

    private var loopTask: Task<Void, Never>?

    /// Checks the usual Homebrew locations (Apple Silicon and Intel) plus a couple of
    /// other common install prefixes — was hardcoded to the Apple Silicon Homebrew path
    /// only, which would have silently broken on an Intel Mac using /usr/local instead.
    private static func findExecutable(_ name: String) -> String? {
        let candidates = ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)",
                          "/opt/local/bin/\(name)", "/usr/bin/\(name)"]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// Falls back to the Apple Silicon Homebrew path even when not found, so existing
    /// error paths (which already report a clear "couldn't run yt-dlp" failure) still have
    /// *some* path to try and fail against, rather than an empty string.
    private var ytDlpPath: String {
        MonitorEngine.findExecutable("yt-dlp") ?? "/opt/homebrew/bin/yt-dlp"
    }
    private var ffmpegPath: String? { MonitorEngine.findExecutable("ffmpeg") }
    private var ffprobePath: String? { MonitorEngine.findExecutable("ffprobe") }
    private var brewPath: String? { MonitorEngine.findExecutable("brew") }
    // Reprise.app is launched by LaunchServices, not a shell, so its PATH is
    // just /usr/bin:/bin:/usr/sbin:/sbin — confirmed 04-10-2026 via `ps eww`.
    // yt-dlp needs a JS runtime (deno/node/bun) to solve YouTube's
    // "n-signature" anti-bot challenge; without one it's not just the cookie
    // fallback that misfires (see cookieFoutmelding) — formats can go missing
    // outright, including the higher-bitrate variant YouTube Premium accounts
    // get on some videos. Passing deno's absolute path explicitly means it
    // doesn't matter that it's not on this process's PATH.
    private var denoPath: String? { MonitorEngine.findExecutable("deno") }

    private let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko)"

    var downloadRoot: URL {
        if let custom = settings.customDownloadPath, !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let downloadsBase = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        return downloadsBase.appendingPathComponent("Reprise", isDirectory: true)
    }

    private var checkLeadTime: TimeInterval { settings.checkLeadMinutes * 60 }
    private var vodWaitInterval: TimeInterval { settings.vodWaitMinutes * 60 }
    private var failureNotifyCooldown: TimeInterval { settings.failureCooldownMinutes * 60 }

    init() {
        self.settings = Store.loadSettings()
        self.videos = Store.load()
        let savedChannels = Store.loadChannels()
        self.channels = savedChannels
        let dismissedIDs = Set(savedChannels.flatMap { $0.dismissedIncomingIDs ?? [] })
        self.discoveredVideos = Store.loadDiscovered().filter { !dismissedIDs.contains($0.id) }
        log("Reprise started. Download folder: \(downloadRoot.path)")
        trashOldAppBackups()
        checkDownloadFolderWritable()
        checkCookieBrowserAccess()
        checkDiskSpace()
        checkExternalTools()
        for v in videos {
            log("Loaded: [\(v.label)] scheduled \(v.scheduledDate.formatted(date: .abbreviated, time: .standard)), status=\(v.status.displayName)")
        }
        if Store.loadFailed {
            permissionWarnings["schedule-storage"] = Store.loadedBackup
                ? "Reprise loaded the recovery copy. Save it to restore the schedule on disk."
                : "Reprise could not read the schedule. Check the files in Application Support."
        }
        restoreInterruptedDownloads()
        startLoop()
    }

    /// Application Support/Reprise/Backups holds whole "Reprise.app.backup-<date>" copies
    /// left by the self-updater that Sparkle replaced. Nothing uses them anymore, and
    /// Spotlight listed them as two folders above the real app when searching "Reprise"
    /// (28-10-2026). Moved to the Trash rather than deleted, so they're still recoverable.
    private func trashOldAppBackups() {
        let backups = Store.appSupportDir.appendingPathComponent("Backups")
        guard FileManager.default.fileExists(atPath: backups.path) else { return }
        do {
            try FileManager.default.trashItem(at: backups, resultingItemURL: nil)
            log("Moved old app backups (\(backups.path)) to the Trash — no longer used since Sparkle.")
        } catch {
            log("· Could not move old app backups to the Trash: \(error.localizedDescription)")
        }
    }

    /// Eén keer bij het opstarten, en daarna hooguit één keer per dag.
    ///
    /// Bewust géén "yt-dlp -U": die vlag is niet alleen een check — vindt hij
    /// een nieuwere versie, dan installeert hij die meteen zelf. Op
    /// 19-08-2026 gemeten in de broncode van yt-dlp zelf (update.py): zonder
    /// update volgt de regel "yt-dlp is up to date", mét update volgt "Updating
    /// to ... / Updated yt-dlp to ...". Zo'n zelf-update gaat buiten Homebrew's
    /// boekhouding om, en dat soort uit-de-pas-lopen tussen wat een
    /// pakketbeheerder denkt dat er staat en wat er werkelijk staat kostte op
    /// 19-09-2026 al een hele avond (de Homebrew-verhuizing en de node-
    /// symlink). Bijwerken blijft dus een bewuste actie van de gebruiker:
    /// `brew upgrade yt-dlp` bij een Homebrew-installatie, `yt-dlp -U` bij een
    /// losse binary van GitHub. Homebrew loopt soms
    /// weken achter op GitHub (22-10-2026: 2026.8.19 vs 2026.10.21), dus een
    /// losse binary die zichzelf bijwerkt is dan de praktische keuze.
    ///
    /// In plaats daarvan alleen de eigen versie naast GitHub's laatste release
    /// leggen — dat raakt yt-dlp zelf helemaal niet aan.
    private var lastYtDlpVersionCheck: Date?
    /// Result of the last successful version comparison, so the pre-flight check
    /// (sendReadinessCheck) can report on it without hitting GitHub's rate-limited API
    /// again itself — nil means "up to date" or "couldn't tell", never "outdated".
    private var ytDlpOutdatedVersions: (current: String, latest: String)?

    func checkYtDlpVersion(force: Bool = false, silent: Bool = false) async {
        if !force, let last = lastYtDlpVersionCheck, Date().timeIntervalSince(last) < 86400 { return }
        lastYtDlpVersionCheck = Date()

        let (huidigRC, huidigOut, _) = await runProcess(ytDlpPath, ["--version"])
        let huidig = huidigOut.trimmingCharacters(in: .whitespacesAndNewlines)
        guard huidigRC == 0, !huidig.isEmpty else {
            log("⚠️ Could not read yt-dlp's version.")
            return
        }

        guard let url = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        // Distinguishes *why* the check failed instead of lumping everything under "unreachable" —
        // a rate limit, a real network outage, and GitHub returning something unexpected all need
        // a different reaction, and "unreachable" was actively misleading on 26-09-2026 when the
        // real cause was an exhausted GitHub API rate limit (60 req/hour, shared by everything on
        // this network) with the network itself working fine.
        let (nieuwste, reden): (String?, String?) = await withCheckedContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(returning: (nil, "no network connection (\(error.localizedDescription))"))
                    return
                }
                guard let http = response as? HTTPURLResponse, let data else {
                    continuation.resume(returning: (nil, "no response from GitHub"))
                    return
                }
                if http.statusCode == 403, http.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0" {
                    var reset = "within the hour"
                    if let resetHeader = http.value(forHTTPHeaderField: "x-ratelimit-reset"),
                       let resetEpoch = TimeInterval(resetHeader) {
                        reset = Date(timeIntervalSince1970: resetEpoch).formatted(date: .omitted, time: .shortened)
                    }
                    continuation.resume(returning: (nil, "GitHub's public API rate limit (60 requests/hour, shared by "
                        + "everything on this network) is used up for now — resets \(reset)"))
                    return
                }
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String else {
                    continuation.resume(returning: (nil, "unexpected response from GitHub (HTTP \(http.statusCode))"))
                    return
                }
                continuation.resume(returning: (tag, nil))
            }.resume()
        }

        guard let nieuwste else {
            // Nooit fataal: morgen proberen we het gewoon opnieuw.
            log("· Could not check whether yt-dlp is up to date — \(reden ?? "unknown reason").")
            return
        }

        if nieuwste == huidig {
            log("✅ yt-dlp is up to date (\(huidig)).")
            ytDlpOutdatedVersions = nil
            permissionWarnings["ytdlp-outdated"] = nil
            return
        }
        // Homebrew can lag GitHub by weeks (22-10-2026). Then `brew upgrade` has nothing to
        // install, and a warning with an Update button would just stay up after every
        // "Test again" — so for a Homebrew install, only warn once brew itself has the
        // newer version. Asks formulae.brew.sh, not the local `brew info` cache, which is
        // only as fresh as the last `brew update`.
        if isHomebrewYtDlp, let brewStable = await homebrewStableYtDlpVersion(), brewStable == huidig {
            log("✅ yt-dlp \(huidig) is the newest Homebrew has — GitHub already has \(nieuwste), "
               + "Homebrew usually follows within days.")
            ytDlpOutdatedVersions = nil
            permissionWarnings["ytdlp-outdated"] = nil
            return
        }
        ytDlpOutdatedVersions = (huidig, nieuwste)
        permissionWarnings["ytdlp-outdated"] = "yt-dlp is outdated (\(huidig) → \(nieuwste)) — YouTube changes "
            + "often break older versions silently."
        log("⚠️ yt-dlp is outdated: \(huidig), latest is \(nieuwste). "
           + "Choose Update yt-dlp in Reprise.")
        if !silent {
            notify(title: "Reprise — yt-dlp is outdated",
                  message: "\(huidig) → \(nieuwste) available. Choose Update yt-dlp in Reprise.")
        }
    }

    private var isHomebrewYtDlp: Bool {
        URL(fileURLWithPath: ytDlpPath).resolvingSymlinksInPath().path.contains("/Cellar/")
    }

    /// Current stable yt-dlp version in Homebrew, or nil if that couldn't be fetched.
    private func homebrewStableYtDlpVersion() async -> String? {
        guard let url = URL(string: "https://formulae.brew.sh/api/formula/yt-dlp.json") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let versions = json["versions"] as? [String: Any] else { return nil }
        return versions["stable"] as? String
    }

    @Published private(set) var isUpdatingYtDlp = false
    @Published private(set) var ytDlpUpdateStatus: String?

    func updateYtDlp() {
        guard !isUpdatingYtDlp else { return }
        guard activeDownloadCount == 0, checkingNow.isEmpty else {
            ytDlpUpdateStatus = "Wait for the current video check or download to finish, then try again."
            return
        }

        let executable: String
        let arguments: [String]
        if isHomebrewYtDlp {
            guard let brewPath else {
                ytDlpUpdateStatus = "Homebrew could not be found."
                return
            }
            executable = brewPath
            arguments = ["upgrade", "yt-dlp"]
        } else {
            executable = ytDlpPath
            arguments = ["--ignore-config", "-U"]
        }

        isUpdatingYtDlp = true
        ytDlpUpdateStatus = "Updating yt-dlp…"
        Task {
            defer { isUpdatingYtDlp = false }
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:"
                + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            environment["NONINTERACTIVE"] = "1"
            let (code, output, error) = await runProcess(
                executable, arguments, timeout: 600, environment: environment
            )
            guard code == 0 else {
                let detail = tail(error.isEmpty ? output : error, lines: 3)
                let message = "Could not update yt-dlp. \(detail)"
                ytDlpUpdateStatus = message
                log(message)
                return
            }
            let (status, versionOutput, _) = await runProcess(ytDlpPath, ["--version"])
            let version = versionOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard status == 0, !version.isEmpty else {
                let message = "The update finished, but Reprise could not verify yt-dlp."
                ytDlpUpdateStatus = message
                log(message)
                return
            }
            await checkYtDlpVersion(force: true, silent: true)
            let message = "yt-dlp \(version) is ready."
            ytDlpUpdateStatus = message
            log(message)
        }
    }

    /// Opens Terminal and runs `command` there, visibly.
    private func runInTerminal(_ command: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        log("Opening Terminal to run: \(command)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        try? process.run()
    }

    /// Actually tests whether we can write to the download folder (macOS protects Downloads
    /// with TCC permission; a silently failing creation would otherwise only surface on the
    /// day itself). Result is logged clearly.
    private func checkDownloadFolderWritable(silent: Bool = false) {
        do {
            try FileManager.default.createDirectory(at: downloadRoot, withIntermediateDirectories: true)
            let testFile = downloadRoot.appendingPathComponent(".writetest")
            try "test".write(to: testFile, atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: testFile)
            log("✅ Download folder write test passed — file permissions are fine.")
            permissionWarnings["download-folder"] = nil
        } catch {
            log("❌ WRITE TEST FAILED: cannot write to \(downloadRoot.path) — \(error.localizedDescription). macOS probably needs to grant access to the Downloads folder (System Settings → Privacy & Security → Files and Folders).")
            permissionWarnings["download-folder"] = "Can't write to the download folder — grant access in "
                + "System Settings → Privacy & Security → Files and Folders → Reprise → Downloads Folder, then restart Reprise."
            if !silent {
                notify(title: "Reprise: write problem!", message: "Cannot write to the download folder. Check System Settings → Privacy & Security → Files and Folders.")
            }
        }
    }

    /// Chrome first (best-tested), Safari as a fallback for Macs without Chrome — yt-dlp
    /// supports both via --cookies-from-browser. nil means neither is available, in which
    /// case cookie-gated premieres just won't work; public videos are unaffected either
    /// way. Re-evaluated on every check rather than cached once, so installing Chrome
    /// later while Reprise is already running gets picked up without a restart.
    ///
    /// Added 27-09-2026: this used to be hardcoded to Chrome everywhere, so a Mac with
    /// only Safari installed got a single quiet log line ("Chrome not found") and nothing
    /// else — no banner, no push, and yt-dlp kept getting passed "--cookies-from-browser
    /// chrome" regardless, failing and silently retrying without cookies every single time.
    private enum CookieBrowser {
        case chrome, safari

        var ytdlpName: String {
            switch self {
            case .chrome: return "chrome"
            case .safari: return "safari"
            }
        }

        var displayName: String {
            switch self {
            case .chrome: return "Chrome"
            case .safari: return "Safari"
            }
        }

        /// Just an "is it there at all" probe for our own permission banner — not
        /// necessarily the exact path yt-dlp itself reads cookies from, which it locates
        /// internally per browser.
        var probePath: String {
            switch self {
            case .chrome: return ("~/Library/Application Support/Google/Chrome" as NSString).expandingTildeInPath
            case .safari: return ("~/Library/Cookies" as NSString).expandingTildeInPath
            }
        }
    }

    private var cookieBrowser: CookieBrowser? {
        // An explicit choice in Settings always wins — auto-detection prefers Chrome
        // unconditionally, which is the wrong guess on a Mac that has both installed but
        // is only actually logged into YouTube in Safari.
        switch settings.cookieBrowserPreference {
        case "chrome":
            return FileManager.default.fileExists(atPath: CookieBrowser.chrome.probePath) ? .chrome : nil
        case "safari":
            return FileManager.default.fileExists(atPath: CookieBrowser.safari.probePath) ? .safari : nil
        default:
            if FileManager.default.fileExists(atPath: CookieBrowser.chrome.probePath) { return .chrome }
            if FileManager.default.fileExists(atPath: CookieBrowser.safari.probePath) { return .safari }
            return nil
        }
    }

    /// Tests whether we can actually read the detected browser's cookie data — the same
    /// TCC permission (Full Disk Access) that yt-dlp's --cookies-from-browser needs.
    /// Distinct from testCookies(): this only checks file-level access, not whether
    /// YouTube accepts the login inside. Runs once at startup, same pattern as
    /// checkDownloadFolderWritable() above.
    ///
    /// Added 26-09-2026: without this, a TCC block here was invisible until
    /// someone thought to check the log — it produced no notification at
    /// all (unlike a download failure), so it ran silently, once every
    /// 30 seconds, for over an hour during the Living Colour premiere,
    /// before anyone noticed something was wrong.
    ///
    /// Points people at Full Disk Access rather than the granular "Files and Folders →
    /// Reprise → Google Chrome" toggle: that per-app-target grant is a newer, flakier TCC
    /// category that macOS silently un-toggles for ad-hoc-signed apps (no stable Developer
    /// ID) — confirmed 26-09-2026, toggling it on and then triggering another access
    /// attempt (e.g. this check) made it flip back off by itself. Full Disk Access is the
    /// older, sticky category and doesn't have that problem.
    private func checkCookieBrowserAccess(silent: Bool = false) {
        guard let browser = cookieBrowser else {
            log("· No supported browser (Chrome or Safari) found — cookie-based login won't be available; downloads of public videos still work.")
            return
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: browser.probePath)
            log("✅ Can read \(browser.displayName)'s cookie data — cookie access should work.")
            permissionWarnings["cookie-access"] = nil
        } catch {
            log("❌ CANNOT READ \(browser.displayName)'s cookie data: \(error.localizedDescription). macOS is blocking access.")
            permissionWarnings["cookie-access"] = "Can't read \(browser.displayName)'s cookies — grant access in "
                + "System Settings → Privacy & Security → Full Disk Access → enable Reprise, then restart Reprise. "
                + "Downloads of public videos still work meanwhile."
            if !silent {
                notify(title: "Reprise: \(browser.displayName) access blocked",
                      message: "Cannot read \(browser.displayName)'s cookies — macOS is blocking it. Grant access in "
                             + "System Settings → Privacy & Security → Full Disk Access → enable Reprise, "
                             + "then restart Reprise. Downloads of public videos still work meanwhile.")
            }
        }
    }

    /// Below this, a download is at real risk of running out of space mid-recording —
    /// a typical HD concert recording lands in the multiple-GB range, so leave real
    /// headroom rather than cutting it close.
    private var lowDiskThresholdBytes: Int64 {
        Int64((settings.lowDiskThresholdGB ?? 5) * 1_000_000_000)
    }

    private func freeDiskSpaceBytes() -> Int64? {
        try? FileManager.default.createDirectory(at: downloadRoot, withIntermediateDirectories: true)
        let values = try? downloadRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Whether the low-disk-space push has already gone out for the *current* low
    /// spell — reset once space recovers, so a disk that stays full doesn't re-notify
    /// every 30 seconds, but a second, later low spell still gets its own warning.
    private var diskSpaceWarned = false

    /// Same idea as diskSpaceWarned, for checkExternalTools() below — needed now that
    /// it also runs every tick (30s), not just at startup (see 27-09-2026 fix: missing
    /// yt-dlp/ffmpeg was only ever detected once, at launch). Without this it would
    /// re-notify every 30 seconds for as long as the tools stay missing.
    private var externalToolsWarned = false

    /// Checked at startup and every tick (not just once, unlike the folder/Chrome
    /// checks above) since free space genuinely changes over time — other downloads,
    /// other apps, Time Machine locals, all eat into it between one premiere and the
    /// next.
    private func checkDiskSpace(silent: Bool = false) {
        guard let free = freeDiskSpaceBytes() else {
            permissionWarnings["disk-space"] = nil
            return
        }
        let low = free < lowDiskThresholdBytes
        let msg = "Only \(formattedBytes(free)) free on the download disk — a live recording can easily "
            + "need several GB. Free up space before the next premiere."
        permissionWarnings["disk-space"] = low ? msg : nil

        // Wait for a meaningful recovery before sending another low-space alert.
        let recoveryMargin = max(1_000_000_000, lowDiskThresholdBytes / 10)
        if free >= lowDiskThresholdBytes + recoveryMargin {
            diskSpaceWarned = false
        }
        guard low, !silent, !diskSpaceWarned else { return }
        diskSpaceWarned = true
        log("❌ LOW DISK SPACE: \(formattedBytes(free)) free at \(downloadRoot.path).")
        notify(title: "Reprise: low disk space", message: msg)
    }

    /// Without yt-dlp or ffmpeg, Reprise can't download anything at all — more fundamental
    /// even than the Chrome/Safari cookie check, since that only affects login-gated
    /// premieres. Added 27-09-2026: previously undetected until the first real check near
    /// a premiere's scheduled time, which then failed with a raw, cryptic system error
    /// ("Error Domain=NSCocoaErrorDomain Code=4 ...") instead of a clear "install this"
    /// message — exactly the kind of late, unreadable failure every other check here was
    /// already built to avoid.
    private func checkExternalTools(silent: Bool = false) {
        var missing: [String] = []
        if !FileManager.default.isExecutableFile(atPath: ytDlpPath) { missing.append("yt-dlp") }
        if ffmpegPath == nil || ffprobePath == nil { missing.append("ffmpeg") }

        guard !missing.isEmpty else {
            permissionWarnings["external-tools"] = nil
            externalToolsWarned = false
            return
        }
        let names = missing.joined(separator: " and ")
        let msg = "\(names) not found — Reprise can't download anything without "
            + "\(missing.count > 1 ? "them" : "it"). Install via Homebrew: brew install \(missing.joined(separator: " "))"
        permissionWarnings["external-tools"] = msg

        guard !externalToolsWarned else { return }
        externalToolsWarned = true
        log("❌ \(msg)")
        if !silent {
            notify(title: "Reprise: missing \(names)", message: msg)
        }
    }

    /// Opens Terminal and runs `brew install <missing tools>` directly, so fixing this
    /// doesn't require leaving the app to go figure out the right command. Deliberately
    /// visible in a real Terminal window rather than run invisibly inside Reprise — this
    /// installs system software via Homebrew, and that's worth seeing happen for real
    /// rather than trusting a black box.
    func installMissingTools() {
        var missing: [String] = []
        if !FileManager.default.isExecutableFile(atPath: ytDlpPath) { missing.append("yt-dlp") }
        if ffmpegPath == nil || ffprobePath == nil { missing.append("ffmpeg") }
        guard !missing.isEmpty else { return }

        guard let brew = brewPath else {
            log("⚠️ Homebrew itself isn't installed — install it first from https://brew.sh, then try again.")
            notify(title: "Reprise: Homebrew not found",
                  message: "Install Homebrew first from https://brew.sh, then use \"Install via Homebrew\" again.")
            return
        }

        runInTerminal("\(brew) install \(missing.joined(separator: " "))")
    }

    /// Re-runs the startup checks on demand (the "Check again" button in
    /// PermissionGateView), without re-sending push notifications for a state the
    /// user already knows about — they just clicked the button because of it.
    func recheckPermissions() {
        checkDownloadFolderWritable(silent: true)
        checkCookieBrowserAccess(silent: true)
        checkDiskSpace(silent: true)
        checkExternalTools(silent: true)
        Task { await checkCookieLogin(force: true, silent: true) }
    }

    @Published var isCheckingAll = false
    /// When the last "Test again for problems" finished, and how many problems it left
    /// standing — drives the "all good" / "still N problems" line under the banner.
    @Published var lastFullCheck: (date: Date, problems: Int)?

    /// "Test again for problems": every check Reprise has, forced past its daily
    /// throttle, without pushes (whoever clicked is looking at the result). After
    /// fixing something you see right away whether it's really fixed (28-10-2026).
    func runAllChecks() async {
        guard !isCheckingAll else { return }
        isCheckingAll = true
        defer { isCheckingAll = false }
        log("Testing for problems (manual)...")
        checkDownloadFolderWritable(silent: true)
        checkCookieBrowserAccess(silent: true)
        checkDiskSpace(silent: true)
        checkExternalTools(silent: true)
        await checkYtDlpVersion(force: true, silent: true)
        await checkCookieLogin(force: true, silent: true)
        let problems = permissionWarnings.count
        lastFullCheck = (Date(), problems)
        log(problems == 0 ? "✅ All checks passed." : "⚠️ Check finished — \(problems) problem(s) remaining.")
    }

    /// Your own Pushover credentials from Settings, if you've set them.
    private var pushoverOverride: (token: String?, userKey: String?) {
        (settings.pushoverToken, settings.pushoverUserKey)
    }

    /// Sends both a Pushover push (for when you're away from this Mac) and a local
    /// banner on this Mac itself (for when you're sitting right here and don't want to
    /// depend on your phone being nearby/charged/in range). Single funnel for every
    /// notification in the app, so both channels stay in sync without each call site
    /// needing to remember to do both.
    func notify(title: String, message: String) {
        Notifier.send(title: title, message: message, override: pushoverOverride) { [weak self] ok, detail in
            Task { @MainActor in
                self?.log(ok ? "Pushover: \(message)" : "Pushover failed: \(detail)")
            }
        }
        sendLocalNotification(title: title, message: message)
    }

    private func sendLocalNotification(title: String, message: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = message
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in
                self?.log("⚠️ Could not show local notification: \(error.localizedDescription)")
            }
        }
    }

    /// Sends a real test Pushover notification and reports success/failure directly,
    /// so you can verify it works without waiting for a real event.
    func sendTestNotification(completion: @escaping (Bool, String) -> Void) {
        Notifier.send(title: "Reprise test", message: "If you see this, Pushover notifications are working.",
                     override: pushoverOverride) { [weak self] ok, detail in
            Task { @MainActor in
                self?.log(ok ? "Test notification sent successfully." : "Test notification failed: \(detail)")
                completion(ok, detail)
            }
        }
    }

    /// Tests whether yt-dlp can actually read the detected browser's YouTube login
    /// cookies right now, using one of the tracked premieres (or a known-stable channel)
    /// as the target.
    func testCookies() async -> (ok: Bool, message: String) {
        let testUrl = videos.first?.url ?? "https://www.youtube.com/@LofiGirl/live"
        let browserName = cookieBrowser?.displayName ?? "your browser"

        // Bewust níet via fetchMeta: die valt bij geweigerde cookies terug op
        // een poging zónder, en dan zou deze test "cookies werken" melden
        // terwijl ze juist stuk zijn. Hier willen we het eerlijke antwoord.
        // Bounded on purpose: tick() awaits this in sequence, and on 28-10-2026 a broken
        // TLS connection on the MacBook Pro kept yt-dlp's own default retries going for
        // ~6 minutes before it gave up. Short socket timeout + few retries here, one
        // retry of our own below for a network error, so a bad network costs ~1-2 min.
        var testArgs = metaArgs(url: testUrl, metCookies: true)
        testArgs.insert(contentsOf: ["--socket-timeout", "20", "--extractor-retries", "1"],
                        at: testArgs.count - 1)
        var (rc, out, err) = await runProcess(ytDlpPath, testArgs)
        if rc != 0 || out.isEmpty, isNetworkError(err) {
            log("Cookie test hit a network error — retrying once in 10 s: \(tail(err))")
            try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
            (rc, out, err) = await runProcess(ytDlpPath, testArgs)
        }
        lastCookieTestWasNetworkError = false
        if rc == 0, !out.isEmpty {
            cookiesGeweigerd = false          // usable again after a fresh login
            // Cleared here, not only in checkCookieLogin(): the Settings button calls this
            // directly, and a passing manual test left the daily check's failure banner
            // standing (28-10-2026, after a one-off SSL error on the MacBook Pro).
            permissionWarnings["cookie-login"] = nil
            log("Cookie test passed — YouTube accepts your \(browserName) login.")
            return (true, "Success — YouTube accepts your \(browserName) login.")
        }
        let detail = tail(err)
        if isNetworkError(err) {
            // Not a cookie problem at all — the old "Cookie test FAILED" + raw SSL dump made
            // a dropped connection look like an expired login (28-10-2026).
            lastCookieTestWasNetworkError = true
            log("Cookie test couldn't reach YouTube (network problem, not your login): \(detail)")
            return (false, "Couldn't reach YouTube — a network problem, not your login. Check Wi-Fi, "
                        + "VPN or firewall, then test again.")
        }
        log("Cookie test FAILED (rc=\(rc)): \(detail)")
        if cookieFoutmelding(err) {
            // Only a recognized cookie-rejection sets this — not any failure. Found
            // 16-10-2026: this used to fire on *any* failure, which was fine as long as
            // this function was only ever triggered by a user clicking a button and
            // seeing the result immediately. Now that checkCookieLogin() also calls this
            // unattended once a day, a single transient failure unrelated to cookies at
            // all (a network blip, the test video — possibly the first tracked
            // premiere's own URL — being temporarily unavailable) would otherwise
            // needlessly disable cookies app-wide for up to a day, with no one around to
            // notice and retry.
            cookiesGeweigerd = true
            return (false, "YouTube is rejecting your \(browserName) cookies. Log in again using the button "
                        + "next to this one. Downloads of public videos keep working without cookies.")
        }
        return (false, "Failed: \(detail.isEmpty ? "could not fetch YouTube data." : detail)")
    }

    private var lastCookieLoginCheck: Date?
    /// Set by testCookies(): the daily unattended check then skips the push for a
    /// network error — the banner still shows it, and the pre-flight checks before a
    /// premiere would catch a network that stays broken.
    private(set) var lastCookieTestWasNetworkError = false

    /// yt-dlp's stderr for "couldn't talk to YouTube at all", as opposed to YouTube
    /// answering with a refusal. Matched on the exact 28-10-2026 MacBook Pro failure
    /// ("Unable to download API page: [SSL: UNEXPECTED_EOF_WHILE_READING] ...") plus
    /// the other usual socket-level failures.
    private func isNetworkError(_ stderr: String) -> Bool {
        let s = stderr.lowercased()
        // Not "unable to download webpage/api page" on its own: yt-dlp uses that same
        // prefix for HTTP 403/429 answers too, which are YouTube refusing, not the network.
        return ["[ssl", "sslerror", "unexpected_eof", "timed out", "connection reset",
                "connection refused", "urlopen error", "name resolution",
                "nodename nor servname", "network is unreachable", "no route to host",
                "remote end closed connection"].contains { s.contains($0) }
    }

    /// Runs the same real check as the "Test YouTube login" button in Settings, but
    /// automatically (once a day, same self-throttle as checkYtDlpVersion) instead of
    /// only when someone thinks to go click that button. checkCookieBrowserAccess()
    /// above only proves the cookie *file* is readable (a TCC/Full Disk Access
    /// question) — found 16-10-2026 via a user report on a second Mac: that check can
    /// pass cleanly while yt-dlp's actual cookie extraction still fails or YouTube
    /// still rejects the login, with no visible sign anything was wrong until the user
    /// went looking for the manual test themselves. This surfaces that same failure as
    /// a banner + push, proactively, the same way every other startup check here does.
    func checkCookieLogin(force: Bool = false, silent: Bool = false) async {
        guard cookieBrowser != nil else { return }
        if !force, let last = lastCookieLoginCheck, Date().timeIntervalSince(last) < 86400 { return }
        lastCookieLoginCheck = Date()

        let (ok, message) = await testCookies()
        if ok {
            permissionWarnings["cookie-login"] = nil
        } else {
            permissionWarnings["cookie-login"] = message
            if !silent, !lastCookieTestWasNetworkError {
                notify(title: "Reprise: YouTube login check failed", message: message)
            }
        }
    }

    /// Opens YouTube in whichever browser Reprise is reading cookies from, so you can log
    /// in there again — the only real fix for rejected cookies, since yt-dlp reads them
    /// from that browser's own profile, so a valid login needs to live there.
    func openYouTubeLogin() {
        let youtube = URL(string: "https://www.youtube.com/account")!
        // Was hardcoded to Chrome whenever Chrome.app existed at all, regardless of
        // Settings' cookie-browser choice — so with "Safari" explicitly selected (and
        // Chrome merely also installed), this still logged you into Chrome, which
        // yt-dlp was never reading from. Found 15-10-2026: the fix is just routing
        // through the same cookieBrowser (preference-aware) property every actual
        // cookie-reading call already uses, instead of re-deriving the choice here.
        let appPath: String?
        switch cookieBrowser {
        case .chrome: appPath = "/Applications/Google Chrome.app"
        case .safari: appPath = "/Applications/Safari.app"
        case nil: appPath = nil
        }
        if let appPath, FileManager.default.fileExists(atPath: appPath) {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([youtube], withApplicationAt: URL(fileURLWithPath: appPath), configuration: config)
            log("Opened \(cookieBrowser!.displayName) on YouTube — log in there, then run the cookie test again.")
        } else {
            NSWorkspace.shared.open(youtube)
            let browserName = cookieBrowser?.displayName ?? "your browser"
            log("Opened YouTube in your default browser. Note: yt-dlp reads cookies from "
                + "\(browserName), so log in there, then run the cookie test again.")
        }
    }

    func log(_ msg: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(msg)"
        logLines.append(line)
        if logLines.count > 500 { logLines.removeFirst(logLines.count - 500) }
        Store.appendLog(line)
    }

    private func saveSchedule(restoringBackup: Bool = false) {
        if Store.loadFailed && !restoringBackup { return }
        do {
            try Store.save(videos, restoringBackup: restoringBackup)
            permissionWarnings["schedule-storage"] = nil
        } catch {
            let message = "The schedule could not be saved. Changes are only in memory. \(error.localizedDescription)"
            if permissionWarnings["schedule-storage"] != message {
                log("[Store] \(message)")
            }
            permissionWarnings["schedule-storage"] = message
        }
    }

    var scheduleStorageActionLabel: String {
        if Store.loadedBackup { return "Restore schedule" }
        return Store.loadFailed ? "Open schedule folder" : "Retry saving"
    }

    func resolveScheduleStorage() {
        if Store.loadFailed && !Store.loadedBackup {
            NSWorkspace.shared.open(Store.appSupportDir)
        } else {
            saveSchedule(restoringBackup: Store.loadedBackup)
        }
    }

    /// Adds a premiere. Returns false (and adds nothing) if the URL is already in the list.
    @discardableResult
    func addVideo(url: String, label: String, scheduledDate: Date, quality: VideoQuality = .best, downloadAltPremiumCodec: Bool = false) -> Bool {
        let trimmedUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let videoID = extractYouTubeID(from: trimmedUrl)
        if videos.contains(where: { $0.url.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedUrl
            || (videoID != nil && $0.youtubeID == videoID) }) {
            log("Not added (already in the list): \(trimmedUrl)")
            return false
        }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var v = MonitoredVideo(url: trimmedUrl, label: trimmedLabel.isEmpty ? trimmedUrl : trimmedLabel, scheduledDate: scheduledDate, quality: quality)
        v.downloadAltPremiumCodec = downloadAltPremiumCodec
        videos.append(v)
        saveSchedule()
        log("Added: \(v.label)")
        return true
    }

    func removeVideo(_ video: MonitoredVideo) {
        videos.removeAll { $0.id == video.id }
        lastVodCheck[video.id] = nil
        saveSchedule()
        log("Removed: \(video.label)")
    }

    // MARK: - Channel watching

    /// Adds a channel to watch for newly scheduled premieres. Returns false (and adds
    /// nothing) if the same URL/handle is already tracked.
    @discardableResult
    func addChannel(url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if channels.contains(where: { $0.url.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed }) {
            return false
        }
        channels.append(TrackedChannel(url: trimmed))
        Store.saveChannels(channels)
        log("Now watching channel: \(trimmed)")
        // Check it right away rather than making the user wait up to a day to find out
        // whether the URL was even valid.
        if let channel = channels.last { checkChannelNow(channel) }
        return true
    }

    func removeChannel(_ channel: TrackedChannel) {
        channels.removeAll { $0.id == channel.id }
        channelAttempts[channel.id] = nil
        discoveredVideos.removeAll { $0.channelId == channel.id }
        Store.saveChannels(channels)
        Store.saveDiscovered(discoveredVideos)
        log("Stopped watching channel: \(channel.name ?? channel.url)")
    }

    func dismissDiscovered(_ discovered: DiscoveredVideo) {
        dismissIncoming([discovered.id])
    }

    func dismissDiscovered(byId videoID: String) {
        dismissIncoming([videoID])
    }

    func dismissIncoming(_ ids: Set<String>) {
        let dismissed = Dictionary(grouping: discoveredVideos.filter { ids.contains($0.id) }, by: \.channelId)
        for index in channels.indices {
            guard let entries = dismissed[channels[index].id] else { continue }
            let previous = channels[index].dismissedIncomingIDs ?? []
            channels[index].dismissedIncomingIDs = Set(previous).union(entries.map(\.id)).sorted()
        }
        Store.saveChannels(channels)
        discoveredVideos.removeAll { ids.contains($0.id) }
        Store.saveDiscovered(discoveredVideos)
    }

    private var channelAttempts: [UUID: Date] = [:]

    func setAutomaticScheduling(_ enabled: Bool, channelID: UUID) {
        guard let index = channels.firstIndex(where: { $0.id == channelID }) else { return }
        channels[index].automaticallySchedules = enabled
        Store.saveChannels(channels)
        if enabled { checkChannelNow(channels[index]) }
    }

    private var checkingChannels: Set<UUID> = []

    func checkChannels(force: Bool = false) async {
        let now = Date()
        let due = channels.filter { channel in
            let last = channelAttempts[channel.id] ?? channel.lastChecked ?? .distantPast
            return force || now.timeIntervalSince(last) >= settings.channelCheckInterval
        }
        for channel in due { await checkOneChannel(id: channel.id) }
    }

    func checkChannelNow(_ channel: TrackedChannel) {
        Task { await checkOneChannel(id: channel.id) }
    }

    private func checkOneChannel(id: UUID) async {
        guard let channel = channels.first(where: { $0.id == id }),
              checkingChannels.insert(id).inserted else { return }
        defer { checkingChannels.remove(id) }
        channelAttempts[id] = Date()
        let base = channel.url.hasSuffix("/") ? String(channel.url.dropLast()) : channel.url
        // /videos, not /streams: found 15-10-2026 (user report — a real upcoming premiere,
        // visible and clearly marked "Gepland" in the YouTube app, was silently missed).
        // YouTube only shows a channel's /streams tab when there's actively live or very
        // recently live content — a premiere that's merely scheduled, with nothing live
        // yet, can leave a channel with no streams tab at all, which yt-dlp then reports as
        // "does not have a streams tab" (a case this function already treated as benign).
        // /videos always exists and lists every upload including scheduled premieres with
        // live_status "is_upcoming" — confirmed directly against this exact channel/video.
        let videosUrl = base + "/videos"
        let (_, out, err) = await runProcess(ytDlpPath, ["--flat-playlist", "-J", videosUrl])
        guard let index = channels.firstIndex(where: { $0.id == id }) else { return }

        guard let data = out.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if !err.contains("does not have a videos tab") {
                log("⚠️ Could not check channel \(channel.name ?? channel.url): \(tail(err))")
            } else {
                channels[index].lastChecked = Date()
                Store.saveChannels(channels)
            }
            return
        }

        if let channelName = json["channel"] as? String {
            channels[index].name = channelName
        }
        let entries = (json["entries"] as? [[String: Any]]) ?? []
        let upcoming = entries.filter { ($0["live_status"] as? String) == "is_upcoming" }
        let upcomingIDs = Set(upcoming.compactMap { $0["id"] as? String })

        let newIDs = upcomingIDs.subtracting(channels[index].knownUpcomingIDs)
        let existing = discoveredVideos.filter { $0.channelId == id }
        var processed: Set<String> = []
        var discoveries: [DiscoveredVideo] = []
        for entry in upcoming {
            guard let videoID = entry["id"] as? String, processed.insert(videoID).inserted else { continue }
            let previous = existing.first { $0.videoID == videoID }
            guard newIDs.contains(videoID) || previous != nil else { continue }
            if videos.contains(where: { $0.youtubeID == videoID }) && previous == nil { continue }
            let title = entry["title"] as? String ?? videoID
            // The fast channel listing tells us that something is upcoming but normally
            // omits the scheduled timestamp. Fetch details only for a genuinely new
            // discovery, keeping regular channel checks fast while giving Incoming the
            // two dates that make it useful: when it was found and when it will air.
            let scheduledDate: Date?
            if let knownDate = premiereDate(in: entry) ?? previous?.scheduledDate {
                scheduledDate = knownDate
            } else {
                scheduledDate = await scheduledPremiereDate(for: videoID)
            }
            guard channels.contains(where: { $0.id == id }) else { return }
            discoveries.append(DiscoveredVideo(
                videoID: videoID, title: title,
                channelName: (json["channel"] as? String) ?? channel.name ?? channel.url,
                channelId: channel.id,
                discoveredAt: previous?.discoveredAt ?? Date(),
                scheduledDate: scheduledDate
            ))
            let schedule = scheduledDate.map { " — premieres \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
            if previous == nil {
                log("📡 New premiere found on \(channel.name ?? channel.url): \(title)\(schedule)")
            }
        }
        guard let currentIndex = channels.firstIndex(where: { $0.id == id }) else { return }
        let dismissedIDs = Set(channels.flatMap { $0.dismissedIncomingIDs ?? [] })
        for discovery in discoveries where !dismissedIDs.contains(discovery.id) {
            if channels[currentIndex].automaticallySchedules == true,
               let date = discovery.scheduledDate, !Store.loadFailed {
                addVideo(url: discovery.url, label: discovery.title, scheduledDate: date,
                         quality: settings.defaultQualityResolved)
                if permissionWarnings["schedule-storage"] == nil {
                    discoveredVideos.removeAll { $0.videoID == discovery.videoID }
                    continue
                }
            }
            if let existingIndex = discoveredVideos.firstIndex(where: { $0.videoID == discovery.videoID }) {
                if discoveredVideos[existingIndex].channelId == id {
                    discoveredVideos[existingIndex] = discovery
                }
            } else {
                discoveredVideos.append(discovery)
            }
        }
        channels[currentIndex].knownUpcomingIDs = Array(upcomingIDs)
        channels[currentIndex].lastChecked = Date()
        Store.saveChannels(channels)
        Store.saveDiscovered(discoveredVideos)
    }

    /// Read the release time from either a channel-listing entry or a full video
    /// metadata response. yt-dlp may decode an epoch as Int or Double depending on
    /// which extractor path supplied it.
    private func premiereDate(in metadata: [String: Any]) -> Date? {
        if let timestamp = metadata["release_timestamp"] as? Double {
            return Date(timeIntervalSince1970: timestamp)
        }
        if let timestamp = metadata["release_timestamp"] as? Int {
            return Date(timeIntervalSince1970: Double(timestamp))
        }
        return nil
    }

    private func scheduledPremiereDate(for videoID: String) async -> Date? {
        let result = await fetchMeta(url: "https://www.youtube.com/watch?v=\(videoID)")
        guard let metadata = result.meta else { return nil }
        return premiereDate(in: metadata)
    }

    /// Clears finished premieres from the tracked list. Only the list entry goes —
    /// downloaded files on disk are never touched by this.
    func clearCompleted() {
        let removed = videos.filter { $0.status == .done }.count
        guard removed > 0 else { return }
        videos.removeAll { $0.status == .done }
        saveSchedule()
        log("Cleared \(removed) completed premiere(s) from the list.")
    }

    /// Updates an existing premiere's URL/label/scheduled time. Returns false (and changes
    /// nothing) if the new URL matches a *different* premiere already in the list.
    @discardableResult
    func updateVideo(id: UUID, url: String, label: String, scheduledDate: Date, quality: VideoQuality = .best, downloadAltPremiumCodec: Bool = false) -> Bool {
        guard let index = videos.firstIndex(where: { $0.id == id }) else { return false }
        let trimmedUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if videos.contains(where: { $0.id != id && $0.url.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedUrl }) {
            log("Not updated (URL already used by another premiere): \(trimmedUrl)")
            return false
        }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var v = videos[index]
        v.quality = quality
        v.downloadAltPremiumCodec = downloadAltPremiumCodec

        // Without these resets: (1) editing a "Done" premiere's URL to point at a different
        // video left it stuck showing "Done" forever — checkOneVideo's very first line
        // returns immediately once vodDone is true, so the new URL was never actually
        // checked. (2) rescheduling a premiere (common on YouTube) after its day-before
        // pre-flight push had already fired meant that push could never fire again for the
        // new date. Both found 26-09-2026.
        let urlChanged = v.url.trimmingCharacters(in: .whitespacesAndNewlines) != trimmedUrl
        let dateChanged = v.scheduledDate != scheduledDate

        v.url = trimmedUrl
        v.label = trimmedLabel.isEmpty ? trimmedUrl : trimmedLabel
        v.scheduledDate = scheduledDate

        if urlChanged {
            // A different video entirely: none of the old tracking state still applies.
            v.status = .waiting
            v.liveDone = false
            v.vodDone = false
            v.finalFilePath = nil
            v.liveNotified = nil
            v.vodNotified = nil
            v.retryNotBefore = nil
            v.stillWaitingNotified = nil
            v.dayBeforeCheckNotified = nil
            v.hourBeforeCheckNotified = nil
            // Found 11-10-2026 during a wider bug review: without this, editing a
            // tracked premiere's URL to point at a different video kept the old
            // video's liveFinishedAt — so the new video's VOD-quality-settle wait
            // (see vodFormatSettleDelay / heeftAdaptieveFormaten) would think the
            // live portion already ended however long ago the *old* video's did,
            // skipping the wait it should actually be doing for the new one.
            v.liveFinishedAt = nil
            v.liveFilePath = nil
            v.partialLiveFilePath = nil
            v.vodWaitingSince = nil
            v.vodWaitReason = nil
            v.activeDownloadFolder = nil
            v.interruptedDownload = nil
            lastVodCheck[id] = nil
        } else if dateChanged {
            // Same video, new time: let the pre-flight pushes fire again for the new date.
            v.dayBeforeCheckNotified = nil
            v.hourBeforeCheckNotified = nil
        }

        videos[index] = v
        saveSchedule()
        log("Updated: \(v.label)" + (urlChanged ? " (URL changed — tracking state reset)" : "")
            + (dateChanged ? " (rescheduled — pre-flight checks will fire again)" : ""))
        return true
    }

    /// Forces an immediate check for this premiere, regardless of the check window.
    func checkNow(_ video: MonitoredVideo) {
        log("[\(video.label)] Manual check started...")
        Task {
            guard let index = videos.firstIndex(where: { $0.id == video.id }) else { return }
            await self.checkOneVideo(index: index, forceCheck: true)
        }
    }

    func vodFallbackAvailableAt(_ video: MonitoredVideo) -> Date? {
        guard video.status == .vodPending else { return nil }
        return (video.vodWaitingSince ?? video.liveFinishedAt)?.addingTimeInterval(settings.vodFallbackInterval)
    }

    func nextVodCheck(_ video: MonitoredVideo) -> Date? {
        guard video.status == .vodPending else { return nil }
        return lastVodCheck[video.id]?.addingTimeInterval(vodWaitInterval)
    }

    func revealInterruptedDownloadFolder(_ video: MonitoredVideo) {
        guard let interruption = video.interruptedDownload else { return }
        NSWorkspace.shared.open(recoveryFolder(for: interruption))
    }

    private func recoveryFolder(for interruption: InterruptedDownload) -> URL {
        if let path = interruption.folder {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                return url
            }
        }
        return downloadRoot
    }

    private func downloadFolder(for video: MonitoredVideo, kind: InterruptedDownload.Kind) -> URL {
        let folder: URL
        if let interruption = video.interruptedDownload, interruption.kind == kind {
            folder = recoveryFolder(for: interruption)
        } else {
            folder = downloadRoot
        }
        if kind == .live, let partialPath = video.liveFilePath,
           URL(fileURLWithPath: partialPath).deletingLastPathComponent().standardizedFileURL.path
            == folder.standardizedFileURL.path {
            // A playable fragment can share the next download's filename.
            return downloadRoot.appendingPathComponent("LIVE retry \(UUID().uuidString)", isDirectory: true)
        }
        return folder
    }

    func revealLiveRecording(_ video: MonitoredVideo) {
        guard let path = liveRecordingPath(video) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func liveRecordingPath(_ video: MonitoredVideo) -> String? {
        let legacyPath = video.liveDone && !video.vodDone ? video.finalFilePath : nil
        guard let path = video.liveFilePath ?? legacyPath,
              FileManager.default.isReadableFile(atPath: path) else { return nil }
        return path
    }

    func downloadAvailableVod(_ video: MonitoredVideo) {
        Task {
            guard let index = videos.firstIndex(where: { $0.id == video.id }),
                  let availableAt = vodFallbackAvailableAt(videos[index]), availableAt <= Date() else { return }
            await checkOneVideo(index: index, forceCheck: true, acceptAvailableVod: true)
        }
    }

    func runPreflightCheckNow(_ video: MonitoredVideo) {
        log("[\(video.label)] Manual pre-flight check started...")
        Task {
            await self.sendReadinessCheck(for: video, milestone: "manual check")
        }
    }

    func openDownloadFolder() {
        try? FileManager.default.createDirectory(at: downloadRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.open(downloadRoot)
    }

    func revealFile(_ video: MonitoredVideo) {
        // Selects every file belonging to this video (LIVE + VOD + jpg/txt/log/archive-info),
        // not just finalFilePath. On 24-10-2026 a Finder window grouped by Kind showed only the
        // two .mkv's next to the selected VOD, with the sidecars far down in other groups —
        // looked like the LIVE capture had produced nothing. The video ID sits in every
        // filename (see outTemplate in downloadVideo), so matching on it catches them all.
        if let id = video.youtubeID,
           let names = try? FileManager.default.contentsOfDirectory(atPath: downloadRoot.path) {
            let matches = names
                .filter { !$0.hasPrefix(".") && $0.contains(id) }
                .sorted()
                .map { downloadRoot.appendingPathComponent($0) }
            if !matches.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(matches)
                return
            }
        }
        if let path = video.finalFilePath, FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: downloadRoot.path)
        } else {
            openDownloadFolder()
        }
    }

    private func startLoop() {
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            }
        }
    }

    // MARK: - Process helpers

    private func runProcess(
        _ path: String, _ args: [String], timeout: TimeInterval = 90,
        environment: [String: String]? = nil
    ) async -> (Int32, String, String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Reprise-process-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                do {
                    try FileManager.default.createDirectory(
                        at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                    )
                    let stdout = directory.appendingPathComponent("stdout")
                    let stderr = directory.appendingPathComponent("stderr")
                    try Data().write(to: stdout)
                    try Data().write(to: stderr)
                    let outHandle = try FileHandle(forWritingTo: stdout)
                    defer { try? outHandle.close() }
                    let errHandle = try FileHandle(forWritingTo: stderr)
                    defer { try? errHandle.close() }
                    let exited = DispatchSemaphore(value: 0)
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: path)
                    process.arguments = args
                    process.environment = environment
                    // Files avoid blocked pipes, even if a child inherits the output.
                    process.standardOutput = outHandle
                    process.standardError = errHandle
                    process.terminationHandler = { _ in exited.signal() }
                    try process.run()
                    if exited.wait(timeout: .now() + timeout) == .timedOut {
                        if process.isRunning { process.terminate() }
                        if exited.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                            _ = kill(process.processIdentifier, SIGKILL)
                        }
                        let executable = process.executableURL?.lastPathComponent ?? path
                        continuation.resume(returning: (124, "", "\(executable) timed out after \(Int(timeout)) seconds."))
                        return
                    }
                    let out = (try? String(contentsOf: stdout, encoding: .utf8)) ?? ""
                    let err = (try? String(contentsOf: stderr, encoding: .utf8)) ?? ""
                    continuation.resume(returning: (process.terminationStatus, out, err))
                } catch {
                    continuation.resume(returning: (-1, "", String(describing: error)))
                }
            }
        }
    }

    /// Runs a download command and reads stdout line by line, so we can show progress
    /// (yt-dlp's "[download]  NN.N% ..." lines) and capture the final file path.
    private func runDownloadProcess(_ path: String, _ args: [String], videoId: UUID) async -> (rc: Int32, stdout: String, stderr: String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            do {
                try process.run()
            } catch {
                continuation.resume(returning: (-1, "", String(describing: error)))
                return
            }

            let readers = DispatchGroup()
            let output = DownloadOutput()
            for (pipe, isError) in [(stdout, false), (stderr, true)] {
                DispatchQueue.global(qos: .userInitiated).async(group: readers) { [weak self] in
                    let handle = pipe.fileHandleForReading
                    var transcript = Data()
                    var pendingLine = Data()
                    while true {
                        let chunk = handle.availableData
                        guard !chunk.isEmpty else { break }
                        transcript.append(chunk)
                        for byte in chunk {
                            if byte == 10 || byte == 13 {
                                guard !pendingLine.isEmpty else { continue }
                                let line = String(decoding: pendingLine, as: UTF8.self)
                                pendingLine.removeAll(keepingCapacity: true)
                                DispatchQueue.main.async { [weak self] in
                                    if isError {
                                        guard let time = self?.ffmpegOpnameTijd(line) else { return }
                                        self?.downloadProgress[videoId] = time
                                        self?.echoNaarLog(time, videoId: videoId, isVoortgang: true)
                                    } else {
                                        self?.processDownloadLine(line, videoId: videoId)
                                    }
                                }
                            } else {
                                pendingLine.append(byte)
                            }
                        }
                    }
                    output.store(String(decoding: transcript, as: UTF8.self), isError: isError)
                }
            }

            DispatchQueue.global(qos: .userInitiated).async(group: readers) {
                process.waitUntilExit()
            }
            readers.notify(queue: .main) {
                continuation.resume(returning: (process.terminationStatus, output.stdout, output.stderr))
            }
        }
    }

    private final class DownloadOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var streams = ["", ""]

        func store(_ value: String, isError: Bool) {
            lock.lock()
            defer { lock.unlock() }
            streams[isError ? 1 : 0] = value
        }

        var stdout: String { read(at: 0) }
        var stderr: String { read(at: 1) }

        private func read(at index: Int) -> String {
            lock.lock()
            defer { lock.unlock() }
            return streams[index]
        }
    }

    private func downloadResult(in stdout: String) -> (path: String?, formatId: String?, note: String?) {
        func value(_ prefix: String) -> String? {
            stdout.split(whereSeparator: \.isNewline)
                .last(where: { $0.hasPrefix(prefix) })
                .map { String($0.dropFirst(prefix.count)) }
        }
        return (value("REPRISE_PATH:"), value("REPRISE_FORMAT:"), value("REPRISE_NOTE:"))
    }

    private func ffmpegOpnameTijd(_ line: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "time=(\\d+):(\\d\\d):(\\d\\d)"),
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let r1 = Range(m.range(at: 1), in: line), let r2 = Range(m.range(at: 2), in: line),
              let r3 = Range(m.range(at: 3), in: line),
              let h = Int(line[r1]), let min = Int(line[r2]), let sec = Int(line[r3]) else { return nil }
        if h > 0 { return "🔴 recording \(h)h \(min)m" }
        if min > 0 { return "🔴 recording \(min)m \(sec)s" }
        return "🔴 recording \(sec)s"
    }

    /// De fragmentstand uit een yt-dlp-regel, als tekst om te tonen.
    ///
    /// Gemeten op 19-09-2026 met precies de vlaggen die dit script gebruikt;
    /// een regel ziet er zo uit:
    ///   [download]   0.4% of ~  13.01MiB at   29.67KiB/s ETA Unknown (frag 1/588)
    /// Bij een lopende uitzending ontbreekt het totaal en staat er "(frag 942)".
    private func fragmentStand(_ line: String) -> String? {
        for (patroon, metTotaal) in [("\\(frag (\\d+)/(\\d+)\\)", true),
                                     ("\\(frag (\\d+)\\)", false),
                                     ("fragment (\\d+)", false)] {
            guard let re = try? NSRegularExpression(pattern: patroon, options: [.caseInsensitive]) else { continue }
            let bereik = NSRange(line.startIndex..., in: line)
            guard let m = re.firstMatch(in: line, range: bereik),
                  let r1 = Range(m.range(at: 1), in: line) else { continue }
            if metTotaal, m.numberOfRanges > 2, let r2 = Range(m.range(at: 2), in: line) {
                return "fragment \(line[r1]) of \(line[r2])"
            }
            return "fragment \(line[r1])"
        }
        return nil
    }

    /// Draaiend streepje, zodat je aan de beweging ziet dat er nog iets gebeurt.
    private let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private var spinnerTick: [UUID: Int] = [:]

    private func draaiend(_ videoId: UUID) -> String {
        let tick = (spinnerTick[videoId] ?? 0) + 1
        spinnerTick[videoId] = tick
        return spinnerFrames[tick % spinnerFrames.count]
    }

    /// Het percentage plus totaalgrootte uit een downloadregel.
    ///
    /// Alleen bruikbaar als de grootte vaststaat. Bij fragmenten schat yt-dlp
    /// het totaal en springt het percentage alle kanten op — gemeten: 100%,
    /// 0.5%, 0.4%, 0.2% achter elkaar. Dat is geen voortgang om te tonen;
    /// daar is de fragmentteller voor. Staat er "of ~" (een schatting), dan
    /// slaan we het dus over.
    private func percentage(_ regel: String) -> String? {
        guard !regel.contains("of ~"), let re = try? NSRegularExpression(
            pattern: "(\\d{1,3}\\.\\d)%\\s+of\\s+([\\d.]+\\s*[KMG]i?B)") else { return nil }
        let bereik = NSRange(regel.startIndex..., in: regel)
        guard let m = re.firstMatch(in: regel, range: bereik),
              let pct = Range(m.range(at: 1), in: regel),
              let totaal = Range(m.range(at: 2), in: regel) else { return nil }
        return "\(regel[pct])% of \(regel[totaal])"
    }

    /// Een afgelopen live-uitzending laat yt-dlp afsluiten met een foutcode —
    /// "Did not get any data blocks" — terwijl de opname gewoon compleet op
    /// schijf staat. Op 19-09-2026 gebeurde precies dat: 1,8 GB beeld en 60 MB
    /// geluid, allebei 3811 seconden, en toch een melding "download failed"
    /// plus geen samengevoegd bestand.
    ///
    /// Vandaar: na een foutcode eerst kijken wat er écht ligt. Is het er, dan
    /// is het geslaagd; liggen beeld en geluid nog los, dan voegen we ze hier
    /// alsnog samen. Geeft het uiteindelijke pad terug, of nil als er niets
    /// bruikbaars staat.
    private func recordingStreams(at path: String) async -> Set<String> {
        guard FileManager.default.isReadableFile(atPath: path),
              let ffprobePath else { return [] }
        let (status, output, _) = await runProcess(ffprobePath, [
            "-v", "error", "-read_intervals", "%+5", "-count_packets",
            "-show_entries", "stream=codec_type,nb_read_packets:stream_disposition=attached_pic",
            "-of", "json", path
        ])
        guard status == 0,
              let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]] else { return [] }
        return Set(streams.compactMap { stream in
            let disposition = stream["disposition"] as? [String: Int]
            guard disposition?["attached_pic"] != 1,
                  let count = (stream["nb_read_packets"] as? String).flatMap(Int.init),
                  count > 0 else { return nil }
            return stream["codec_type"] as? String
        })
    }

    private func validRecording(at path: String) async -> Bool {
        await recordingStreams(at: path).isSuperset(of: ["video", "audio"])
    }

    private func reddenNaFout(root: URL, url: String, tag: String, label: String) async -> String? {
        guard let id = extractYouTubeID(from: url), let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return nil
        }
        let extensions = ["mkv", "mp4", "webm", "m4a"]
        let plainSuffix = "[\(tag)] (\(id))"
        let qualityPattern = #"\["# + NSRegularExpression.escapedPattern(for: tag)
            + #"\] \[[^\[\]]+\] \("# + NSRegularExpression.escapedPattern(for: id) + #"\)$"#
        let trackPattern = #"\.f[0-9A-Za-z_-]+$"#
        var tracksByStem: [String: (video: URL?, audio: URL?)] = [:]

        for name in names.sorted() {
            let file = root.appendingPathComponent(name)
            guard extensions.contains(file.pathExtension.lowercased()) else { continue }
            let base = file.deletingPathExtension().lastPathComponent
            let isTrack = base.range(of: trackPattern, options: .regularExpression) != nil
            let stem = base.replacingOccurrences(of: trackPattern, with: "", options: .regularExpression)
            let matchesPlain = stem.hasSuffix(plainSuffix)
            let matchesNamedQuality = stem.range(of: qualityPattern, options: .regularExpression) != nil
            guard matchesPlain || matchesNamedQuality else { continue }

            let streams = await recordingStreams(at: file.path)
            if streams.isSuperset(of: ["video", "audio"]) {
                return file.path
            }
            guard isTrack, matchesPlain else { continue }
            var tracks = tracksByStem[stem] ?? (video: nil, audio: nil)
            if tracks.video == nil, streams.contains("video") { tracks.video = file }
            if tracks.audio == nil, streams.contains("audio") { tracks.audio = file }
            tracksByStem[stem] = tracks
        }

        guard let ffmpegPath,
              let stem = tracksByStem.keys.sorted().first(where: {
                  tracksByStem[$0]?.video != nil && tracksByStem[$0]?.audio != nil
              }),
              let video = tracksByStem[stem]?.video, let audio = tracksByStem[stem]?.audio else { return nil }
        let temporary = root.appendingPathComponent(".reprise-recovery-\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var destination = root.appendingPathComponent(stem + ".mkv")
        if FileManager.default.fileExists(atPath: destination.path) {
            destination = root.appendingPathComponent("Recovered \(UUID().uuidString) \(stem).mkv")
        }
        let (status, _, error) = await runProcess(ffmpegPath, [
            "-v", "error", "-n", "-i", video.path, "-i", audio.path,
            "-map", "0:v:0", "-map", "1:a:0", "-c", "copy", temporary.path
        ], timeout: 600)
        guard status == 0, await validRecording(at: temporary.path) else {
            log("[\(label)] Recovery merge failed: \(tail(error))")
            return nil
        }
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            log("[\(label)] Could not save the recovered recording: \(error)")
            return nil
        }
        // Keep the source tracks after recovery. A playable merge can still be shorter
        // than the broadcast, especially when a live connection dropped.
        return destination.path
    }

    private var laatsteVoortgangLog: [UUID: Date] = [:]

    /// yt-dlp's eigen uitvoer in het log, zoals je het in een terminal zou
    /// zien. Voortgangsregels worden afgeremd: met --newline komt er per
    /// update een regel binnen, en ongefilterd zou dat het log (500 regels in
    /// beeld, en alles gaat ook naar schijf) binnen een minuut vullen met
    /// louter percentages. Fases en fouten gaan er wél meteen in, want dat is
    /// precies wat je wilt kunnen terugzoeken.
    private func echoNaarLog(_ regel: String, videoId: UUID, isVoortgang: Bool) {
        if isVoortgang {
            let nu = Date()
            if let vorige = laatsteVoortgangLog[videoId], nu.timeIntervalSince(vorige) < 3 { return }
            laatsteVoortgangLog[videoId] = nu
        }
        log(regel)
    }

    private func processDownloadLine(_ line: String, videoId: UUID) {
        var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Video and audio fetch concurrently during a live capture, and yt-dlp
        // interleaves their per-fragment progress on stdout with a "1: "/"2: "
        // thread prefix so you can tell them apart in a terminal. Confirmed
        // 04-10-2026: that prefix made hasPrefix("[download]") below fail for
        // every single one of those lines, so fragmentStand() never ran and the
        // row sat on "0%" even after fixing the \r/\n splitting that was
        // originally blamed. One-off lines like "[download] Destination: …"
        // never carry this prefix, so stripping it is a no-op for those.
        if let colon = trimmed.firstIndex(of: ":"),
           trimmed.index(after: colon) < trimmed.endIndex,
           trimmed[trimmed.index(after: colon)] == " ",
           !trimmed[trimmed.startIndex..<colon].isEmpty,
           trimmed[trimmed.startIndex..<colon].allSatisfy(\.isNumber) {
            trimmed = String(trimmed[trimmed.index(colon, offsetBy: 2)...])
        }
        if trimmed.hasPrefix("[") {
            echoNaarLog(trimmed, videoId: videoId, isVoortgang: trimmed.hasPrefix("[download]"))
        }
        // Na het downloaden komt het samenvoegen van het aparte beeld- en
        // geluidsspoor, en daarna soms nog een reparatieslag. Dat kan bij een
        // bestand van twee gigabyte een paar minuten duren, en tot 19-09-2026
        // liet de app in die tijd niets zien — dan lijkt hij vastgelopen
        // terwijl hij gewoon staat te werken.
        if trimmed.hasPrefix("[Merger]") {
            downloadProgress[videoId] = "\(draaiend(videoId)) merging video and audio…"
        } else if trimmed.hasPrefix("[Fixup") {
            downloadProgress[videoId] = "\(draaiend(videoId)) repairing file…"
        } else if trimmed.hasPrefix("[ffmpeg]") || trimmed.hasPrefix("[VideoRemuxer]") {
            downloadProgress[videoId] = "\(draaiend(videoId)) post-processing…"
        } else if trimmed.hasPrefix("[download]") {
            let cleaned = trimmed.replacingOccurrences(of: "[download]", with: "")
                .trimmingCharacters(in: .whitespaces)

            // Bij een lopende uitzending is de totale lengte nog onbekend, dus
            // yt-dlp meldt geen zinnig percentage — het bleef op 0% staan,
            // wat eruitziet alsof er niets gebeurt terwijl er 3 MB/s
            // binnenkwam. Het fragmentnummer zegt dan wél iets. Bij een VOD is
            // de lengte wél bekend en is het percentage juist de beste maat.
            if let frag = fragmentStand(trimmed) {
                downloadProgress[videoId] = "\(draaiend(videoId)) \(frag)"
            } else if let pct = percentage(cleaned) {
                downloadProgress[videoId] = "\(draaiend(videoId)) \(pct)"
            } else {
                downloadProgress[videoId] = "\(draaiend(videoId)) working…"
            }

        }
    }

    // MARK: - URL lookup for the add screen

    struct VideoLookupResult {
        var title: String?
        var scheduledDate: Date?
        var isLiveNow: Bool
        var errorMessage: String?
        /// nil = no real format list existed yet to check (the normal case for a
        /// premiere looked up before it airs) — AddVideoView falls back to its
        /// generic quality list for that case. Non-nil = the genuinely available
        /// options for *this* video, read straight off its real format list, the
        /// same way YouTube's own quality menu only shows tiers that actually exist.
        var availableQualities: [VideoQuality]?
        var replayAvailable = false
    }

    func lookupVideoInfo(url: String) async -> VideoLookupResult {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return VideoLookupResult(title: nil, scheduledDate: nil, isLiveNow: false, errorMessage: "No URL entered.")
        }
        let result = await fetchMeta(url: trimmed)
        guard let meta = result.meta else {
            let detail = tail(result.stderr)
            let msg = detail.isEmpty
                ? "Could not fetch information for this URL."
                : "Could not fetch information: \(detail)"
            return VideoLookupResult(title: nil, scheduledDate: nil, isLiveNow: false, errorMessage: msg)
        }
        let title = meta["title"] as? String
        let liveStatus = meta["live_status"] as? String
        let isLive = liveStatus == "is_live"

        var scheduledDate: Date?
        if let releaseTs = meta["release_timestamp"] as? Double {
            scheduledDate = Date(timeIntervalSince1970: releaseTs)
        } else if let releaseTsInt = meta["release_timestamp"] as? Int {
            scheduledDate = Date(timeIntervalSince1970: Double(releaseTsInt))
        }

        var errorMessage: String?
        if scheduledDate == nil && !isLive {
            errorMessage = "No scheduled premiere time found — enter it manually."
        }

        // Usually a no-op here: a premiere is normally looked up days before it
        // airs, when it has no real format list yet at all (see hasPremiumFormat).
        // Still worth checking — e.g. a video that's already live or published
        // when added — since every confirmation is one less time the user needs
        // a premiere to actually finish downloading before Premium* shows up.
        if hasPremiumFormat(meta: meta) { settings.youtubePremiumConfirmed = true }

        let hasFormats = !((meta["formats"] as? [Any])?.isEmpty ?? true)
        let replayAvailable = hasFormats && desiredPhase(meta: meta, scheduled: scheduledDate ?? Date()) == "vod"
        return VideoLookupResult(title: title, scheduledDate: scheduledDate, isLiveNow: isLive,
                                 errorMessage: errorMessage, availableQualities: availableQualities(meta: meta),
                                 replayAvailable: replayAvailable)
    }

    /// Looks for YouTube Premium's enhanced-bitrate track in an already-fetched format
    /// list. Confirmed 15-10-2026 against a real Premium account: YouTube labels it with
    /// a literal "Premium" in format_note (e.g. "1080p Premium") — an exact signal, not
    /// a guess — and on that video it only existed as vp9/av01, not avc1/h264, which is
    /// why this (and VideoQuality.premium's filter) doesn't codec-restrict.
    private func hasPremiumFormat(meta: [String: Any]) -> Bool {
        guard let formats = meta["formats"] as? [[String: Any]] else { return false }
        return formats.contains { f in
            (f["format_note"] as? String)?.localizedCaseInsensitiveContains("Premium") == true
        }
    }

    /// Which quality tiers genuinely exist for this video right now, read straight off
    /// its real format list — added 16-10-2026 after a user pushed back on the generic
    /// fixed quality list: "it should just check per video what's available", which is
    /// exactly right whenever there's a real format list to check (an already-published
    /// or already-live video). Returns nil when there isn't one yet (a premiere looked up
    /// before it airs) — there's nothing real to filter against at that point, same
    /// underlying reason .premium's selector still has to resolve at download time.
    private func availableQualities(meta: [String: Any]) -> [VideoQuality]? {
        guard let formats = meta["formats"] as? [[String: Any]], !formats.isEmpty else { return nil }
        let avc1Heights = formats.compactMap { f -> Int? in
            guard let vcodec = f["vcodec"] as? String, vcodec.hasPrefix("avc1"),
                  (f["acodec"] as? String) == "none" else { return nil }
            return f["height"] as? Int
        }
        guard let maxHeight = avc1Heights.max() else { return nil }

        var result: [VideoQuality] = []
        if hasPremiumFormat(meta: meta) { result.append(.premium) }
        result.append(.best)
        for tier in [VideoQuality.p1080, .p720, .p480, .p360] {
            if let cap = tier.heightCap, maxHeight >= cap { result.append(tier) }
        }
        return result
    }

    // MARK: - yt-dlp logic (ported from the Python script)

    struct FetchMetaResult {
        var meta: [String: Any]?
        var exitCode: Int32
        var stderr: String
    }

    /// Foutmeldingen waarbij het aan de meegestuurde cookies ligt en niet aan
    /// de video zelf. "The page needs to be reloaded" is wat YouTube teruggeeft
    /// op een sessie die het niet vertrouwt.
    ///
    /// "could not find ... cookies database" hoort hier ook bij, ook al is de
    /// oorzaak anders (macOS TCC blokkeert de toegang tot het browserprofiel,
    /// i.p.v. een door YouTube geweigerde sessie). Op 26-09-2026 ontbrak deze
    /// regel: elke poging crashte op een onherkende fout, een vol uur lang bij
    /// elke aanroep opnieuw, zonder ooit de zonder-cookies-fallback te
    /// proberen — exact het scenario waar deze functie voor bedoeld is.
    ///
    /// Browser-onafhankelijk geschreven (niet "chrome cookie" hardcoded) sinds
    /// 03-10-2026: op een Mac met Safari als cookiebron matchte een technisch
    /// leesprobleem met Safari's cookie-opslag deze checks niet, waardoor zo'n
    /// fout nooit als cookieprobleem werd herkend — enkel toeval (een andere
    /// zin matchte toch) voorkwam dat de fallback-naar-zonder-cookies werd
    /// overgeslagen.
    private func cookieFoutmelding(_ stderr: String) -> Bool {
        let s = stderr.lowercased()
        if s.contains("page needs to be reloaded") || s.contains("sign in to confirm")
            || s.contains("no video formats found") {
            return true
        }
        // Checked per line, not across the whole (often multi-line) stderr blob —
        // requiring both halves on the same line avoids a false match where "could
        // not copy" appears on one unrelated line and "cookie" happens to appear
        // on a completely different one elsewhere in the same output (found during
        // review, 04-10-2026, right after generalizing this past "chrome"-only).
        return s.split(separator: "\n").contains { line in
            (line.contains("could not copy") && line.contains("cookie"))
                || (line.contains("could not find") && line.contains("cookies database"))
        }
    }

    private func metaArgs(url: String, metCookies: Bool) -> [String] {
        var args = [
            "--force-ipv4", "--no-warnings", "--skip-download", "--dump-single-json",
            "--ignore-no-formats-error",
            "--user-agent", userAgent,
        ]
        if metCookies, let browser = cookieBrowser { args += ["--cookies-from-browser", browser.ytdlpName] }
        if let denoPath { args += ["--js-runtimes", "deno:\(denoPath)"] }
        args.append(url)
        return args
    }

    /// Zodra YouTube de Chrome-cookies één keer heeft geweigerd, blijven we ze
    /// niet bij elke aanroep opnieuw aanbieden: dat kost een mislukte poging
    /// van een paar seconden vóór élke download. Juist bij het begin van een
    /// live-uitzending wil je die seconden niet kwijt. Bij een herstart
    /// proberen we het weer, want een verse login lost het op.
    private var cookiesGeweigerd = false

    private func fetchMeta(url: String) async -> FetchMetaResult {
        var (rc, out, err) = await runProcess(ytDlpPath, metaArgs(url: url, metCookies: !cookiesGeweigerd))

        // Niet de cookies zelf zijn het probleem — op 04-10-2026 bleek het
        // Chrome-cookiebestand prima leesbaar en geldig. De echte oorzaak:
        // YouTube's anti-bot "n-signature"-controle ("n challenge solving
        // failed") faalt zodra er cookies worden meegestuurd, en yt-dlp meldt
        // dat vervolgens als "The page needs to be reloaded" — dezelfde video
        // anoniem ophalen slaagt gewoon. Cookies blijven de eerste keus (nodig
        // voor besloten of leeftijdsbeperkte video's), maar ze mogen niet de
        // enige zijn.
        if rc != 0, cookieFoutmelding(err) {
            if !cookiesGeweigerd {
                log("YouTube's bot-check failed with cookies attached — retrying without cookies.")
                cookiesGeweigerd = true
            }
            (rc, out, err) = await runProcess(ytDlpPath, metaArgs(url: url, metCookies: false))
        }

        guard rc == 0, let data = out.data(using: .utf8) else {
            return FetchMetaResult(meta: nil, exitCode: rc, stderr: err)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return FetchMetaResult(meta: nil, exitCode: rc, stderr: "Could not parse yt-dlp output as JSON.")
        }
        if let entries = json["entries"] as? [[String: Any]], let first = entries.first {
            return FetchMetaResult(meta: first, exitCode: rc, stderr: "")
        }
        return FetchMetaResult(meta: json, exitCode: rc, stderr: "")
    }

    /// Last N lines of a (possibly multi-line) error message, for readable logs.
    private func tail(_ text: String, lines: Int = 8) -> String {
        let allLines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let last = allLines.suffix(lines)
        return last.joined(separator: " | ")
    }

    private func desiredPhase(meta: [String: Any]?, scheduled: Date) -> String? {
        guard let meta = meta else { return nil }
        let availability = (meta["availability"] as? String ?? "").lowercased()
        if ["private", "needs_auth", "premium_only"].contains(availability) { return nil }

        let liveStatus = meta["live_status"] as? String
        let hasFormats = !((meta["formats"] as? [Any])?.isEmpty ?? true)

        if liveStatus == "is_live" { return "live" }
        if liveStatus == "is_upcoming" || liveStatus == "post_live" { return nil }
        if let liveStatus, ["was_live", "not_live"].contains(liveStatus), Date() >= scheduled, hasFormats {
            return "vod"
        }
        if let releaseTs = meta["release_timestamp"] as? Double {
            let releaseDate = Date(timeIntervalSince1970: releaseTs)
            if releaseDate <= Date() { return "vod" }
        }
        return nil
    }

    /// Of YouTube al losse, hoge-kwaliteit beeld/geluid-sporen aanbiedt (de
    /// "adaptive" formaten, bv. 1080p avc1 apart van de audio) in plaats van
    /// alleen het samengevoegde noodformaat (meestal itag 18, 360p). Een
    /// video-only spoor (acodec == "none") bestaat alleen onder de adaptieve
    /// formaten — het noodformaat heeft altijd beeld én geluid in één stroom.
    ///
    /// Vervangt de eerdere aanpak van gewoon een vaste 3 minuten wachten: bij
    /// Tiësto (10-10-2026) was die 3 minuten ruimschoots verstreken (4m43s) en
    /// bood YouTube nog steeds alleen itag 18 aan — de VOD kreeg daardoor 360p
    /// i.p.v. de 1080p die een paar minuten later gewoon beschikbaar bleek.
    /// Een vaste wachttijd kan dus zowel te kort (dit geval) als nodeloos lang
    /// (de meeste keren) zijn; hier wordt het echte signaal gebruikt in plaats
    /// van een gok. Kost geen extra netwerkverzoek — `meta` is op het
    /// aanroeppunt al opgehaald voor de fase-bepaling.
    private func heeftAdaptieveFormaten(_ meta: [String: Any]?) -> Bool {
        guard let formats = meta?["formats"] as? [[String: Any]] else { return false }
        return formats.contains { ($0["acodec"] as? String) == "none" }
    }

    /// One IOPM "no idle sleep" assertion shared across however many downloads are
    /// active at once, so an unattended Mac doesn't sleep mid-recording and silently
    /// cut a live capture short — reference-counted so it only releases once every
    /// concurrent download has finished, not after the first one.
    private var sleepAssertionID: IOPMAssertionID = 0
    private var sleepAssertionActive = false
    private var activeDownloadCount = 0

    private func preventSleepIfNeeded() {
        activeDownloadCount += 1
        guard !sleepAssertionActive else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoIdleSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Reprise is recording a live premiere" as CFString,
            &id
        )
        if result == kIOReturnSuccess {
            sleepAssertionID = id
            sleepAssertionActive = true
            log("Preventing sleep while downloading.")
        } else {
            log("⚠️ Could not prevent sleep during download (IOPMAssertionCreateWithName failed, code \(result)).")
        }
    }

    private func allowSleepIfIdle() {
        activeDownloadCount = max(0, activeDownloadCount - 1)
        guard activeDownloadCount == 0, sleepAssertionActive else { return }
        IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionActive = false
        log("Download(s) finished — no longer preventing sleep.")
    }

    private func downloadVideo(url: String, label: String, tag: String, isLive: Bool, videoId: UUID, quality: VideoQuality, meta: [String: Any], formatFilterOverride: String? = nil, destination: URL? = nil) async -> (ok: Bool, path: String?, formatId: String?, qualityLabel: String?, qualityConfirmed: Bool?) {
        preventSleepIfNeeded()
        defer { allowSleepIfIdle() }

        // "Title [LIVE] (videoID).ext" — the date prefix this used to have
        // ("2026-09-19 — Title ...") was dropped on request 17-10-2026; the video ID
        // still sits at the end in parens instead of jammed into the middle of the
        // title with dashes on both sides. The ID still has to appear somewhere in
        // the name — reddenNaFout() greps for it to salvage a stream that ended
        // before the merge — but where it sits is free, so it doesn't need to
        // clutter the part you actually read.
        let root = destination ?? downloadRoot
        let outTemplate = root.appendingPathComponent(
            "%(title)s [\(tag)] (%(id)s).%(ext)s").path
        var args = [
            "--force-ipv4",
            "-S", "codec:h264,res",
            "-f", formatFilterOverride ?? quality.formatFilter,
            "--merge-output-format", "mkv",
            "--no-warnings",
            "--no-overwrites",
            "--retries", "10",
            "--retry-sleep", "linear=3:60",
            "--concurrent-fragments", "3",
            // --no-call-home stond hier tot 19-09-2026. Die vlag bestaat niet
            // meer; yt-dlp waarschuwde er bij elke aanroep over en zal hem
            // later als fout behandelen.
            "--newline",
            // --print zet yt-dlp stilletjes in quiet-modus, en daarmee
            // verdwijnen de voortgangsregels volledig. Dát is de reden dat de
            // app altijd "0%" toonde: er kwam niets binnen om te lezen, niet
            // omdat er niets gebeurde. --progress dwingt ze alsnog af.
            "--progress",
            // Zonder deze vlag vervangt yt-dlp standaard tekens als "|" en ":" door
            // fullwidth Unicode-lookalikes (｜, ：) om Windows-compatibel te blijven,
            // ook op macOS — waar een gewone "|" gewoon toegestaan is. Dat gaf
            // bestandsnamen met rare tekens terwijl het origineel prima kon.
            "--no-windows-filenames",
            "--print", "after_move:REPRISE_PATH:%(filepath)s",
            "--print", "after_move:REPRISE_FORMAT:%(format_id)s",
            // Human-readable counterpart to REPRISE_FORMAT above (e.g. "137" means
            // nothing to a human in a push notification; "1080p" or "1080p Premium"
            // does). For a merged video+audio pair yt-dlp joins both tracks' notes
            // with a "+" (e.g. "1080p Premium+medium") — only the part before that
            // is shown, see qualityLabel(fromFormatNote:).
            "--print", "after_move:REPRISE_NOTE:%(format_note)s",
            // Grabs YouTube's own best-quality thumbnail (yt-dlp sorts by resolution
            // itself, same as the video formats) — a guessed hqdefault.jpg CDN URL only
            // ever gets 480x360; this can get the real maxresdefault (1280x720) when
            // YouTube has one. --convert-thumbnails guarantees a .jpg on disk regardless
            // of whether YouTube actually served it as webp or jpg.
            "--write-thumbnail",
            "--convert-thumbnails", "jpg",
            // Official/manual subtitles only (not --write-auto-subs): YouTube's
            // auto-generated captions also come auto-translated into dozens of
            // languages, which would flood the download folder with mostly-unwanted
            // files for a video that happens to have no real subtitles at all.
            // --convert-subs guarantees .srt on disk — the most widely-supported
            // format — regardless of whatever YouTube natively serves (usually vtt).
            //
            // "nl,en,-live_chat": grabs Dutch AND English subtitles, whichever
            // actually exist (yt-dlp downloads every language in the list that's
            // available, not just the first match) — most tracked channels here are
            // Dutch-language, so Dutch subs are at least as relevant as English when
            // both exist; renaming below already handles more than one subtitle file.
            // The "-live_chat" exclusion stays: without it, --write-subs falls back to
            // grabbing *whatever subtitle-like track exists* when none of the
            // requested languages are there — on a video originally streamed live,
            // that's the live chat replay, which YouTube exposes as a pseudo-
            // subtitle language literally named "live_chat". Confirmed 17-10-2026 on
            // a real download: it silently produced a 5.8KB .live_chat.json next to
            // the real subtitle output, which isn't a subtitle at all.
            "--write-subs",
            "--sub-langs", "nl,en,-live_chat",
            "--convert-subs", "srt",
            "-o", outTemplate
        ]
        if let denoPath { args += ["--js-runtimes", "deno:\(denoPath)"] }
        // Merging the separate video/audio tracks ("-f bv*+ba") needs ffmpeg.
        // Without this flag yt-dlp looks for it on PATH, which — same story as
        // deno above — Reprise.app's LaunchServices environment doesn't have.
        // The Lenny Kravitz capture on 03-10-2026 still ended up merged, but
        // only because reddenNaFout()'s manual-merge rescue (which does use
        // the correctly-discovered ffmpegPath) papered over it after yt-dlp
        // errored out — a safety net, not something to depend on.
        if let ffmpegPath { args += ["--ffmpeg-location", ffmpegPath] }
        let browser = cookieBrowser
        if !cookiesGeweigerd, let browser {
            args += ["--cookies-from-browser", browser.ytdlpName]
        }
        if isLive {
            args += ["--live-from-start", "--hls-use-mpegts", "--hls-prefer-ffmpeg"]
        }
        args.append(url)

        log("[\(label)] Starting download (\(tag))")
        downloadProgress[videoId] = "0%"

        // Complete, unfiltered yt-dlp output for this download — every attempt
        // (including retries below) appended in order, written to a .ytdlp.log
        // sidecar once the download finishes. Distinct from the app's own Log
        // panel, which stays curated/throttled for readability; this is the full
        // transcript for when that summary isn't enough to see what actually
        // happened, added 16-10-2026 on request.
        // Everything yt-dlp -F would show, without a separate -F call — meta already
        // has the full format list from the fetch checkOneVideo did to decide this
        // video was ready. Which format actually got downloaded isn't known until
        // after the attempts below run, so building the DOWNLOADED-first, bolded-row
        // version of this has to wait until the end (see the success path) — this
        // var only accumulates the raw per-attempt output here, not the table itself.
        var transcript = ""
        func appendAttempt(_ naam: String, _ out: String, _ err: String) {
            transcript += "===== \(naam) =====\n--- stdout ---\n\(out)\n--- stderr ---\n\(err)\n\n"
        }

        let gebruikteCookiesDezePoging = !cookiesGeweigerd && browser != nil
        var (rc, out, err) = await runDownloadProcess(ytDlpPath, args, videoId: videoId)
        appendAttempt("Attempt 1", out, err)
        let initialResult = downloadResult(in: out)

        // Zelfde verhaal als bij het ophalen van de gegevens: YouTube's
        // bot-check faalt met cookies erbij, en anoniem lukt het gewoon.
        if rc != 0, cookieFoutmelding(err), !cookiesGeweigerd {
            log("[\(label)] YouTube's bot-check failed with cookies attached — retrying without cookies.")
            cookiesGeweigerd = true
            let zonder = args.filter { $0 != "--cookies-from-browser" && $0 != browser?.ytdlpName }
            (rc, out, err) = await runDownloadProcess(ytDlpPath, zonder, videoId: videoId)
            appendAttempt("Retry without cookies (bot-check)", out, err)
        } else if rc == 0, !isLive, gebruikteCookiesDezePoging, let fmt = initialResult.formatId, !fmt.contains("+") {
            // !isLive: a live capture only returns once the stream has already
            // ended (runDownloadProcess blocks for the whole --live-from-start
            // duration, potentially hours). By the time this check runs, the
            // stream that --live-from-start would need to restart from is
            // already over — retrying here wouldn't retry the format, it would
            // try to re-capture an already-ended broadcast. Found 11-10-2026
            // during a wider review: this branch has no isLive guard, unlike
            // the equivalent discard-and-retry logic in checkOneVideo's vod
            // phase, which is correctly scoped to VOD only. Never observed
            // misfiring on a real live capture yet, but the condition doesn't
            // rule it out, so scoped explicitly instead of waiting to find out.
            //
            // Confirmed 10-10-2026 (Tiësto, Pinkpop 2004): with cookies attached,
            // the format selector deterministically resolved to the single-stream
            // noodformaat (itag 18) three times in a row; anonymous resolved to
            // the proper high-quality pair (137+251) three times in a row, same
            // video, same selector, back to back. Not flakiness — the cookies
            // themselves caused it, most likely a stored low-quality playback
            // preference tied to the logged-in account that YouTube honors for
            // authenticated requests but not anonymous ones. Retrying without
            // cookies immediately (same shape as the bot-check fallback above)
            // instead of discarding and passively hoping a future check happens
            // to skip cookies on its own.
            //
            // Deliberately doesn't set cookiesGeweigerd here — cookies did work
            // this time (no bot-check failure), they just gave a worse result for
            // this one video; marking them refused app-wide would also block
            // genuinely cookie-gated content for the rest of the session.
            log("[\(label)] ⚠️ Cookies gaven het noodformaat (\(fmt)) — opnieuw proberen zonder cookies.")
            // Het noodformaat-bestand van deze eerste poging bewaart een andere
            // extensie dan de hoop-op-betere-poging zo meteen (mp4 voor het ene
            // samengevoegde bestand, mkv zodra er echt twee sporen samengevoegd
            // worden) — dus het wordt niet vanzelf overschreven. Zonder dit bleef
            // het noodformaat-bestand na een geslaagde herpoging gewoon naast het
            // goede bestand staan (bevestigd 10-10-2026, handmatig opgemerkt en
            // opgeruimd bij Tiësto).
            let zonder = args.filter { $0 != "--cookies-from-browser" && $0 != browser?.ytdlpName }
            (rc, out, err) = await runDownloadProcess(ytDlpPath, zonder, videoId: videoId)
            appendAttempt("Retry without cookies (noodformaat)", out, err)
            let retry = downloadResult(in: out)
            if rc == 0, retry.formatId?.contains("+") == true, let replacement = retry.path,
               let fallback = initialResult.path, fallback != replacement,
               await validRecording(at: replacement) {
                try? FileManager.default.removeItem(atPath: fallback)
            }
        }
        downloadProgress[videoId] = nil
        let result = downloadResult(in: out)
        let capturedFormatId = result.formatId
        let capturedQualityLabel = qualityLabel(fromFormatNote: result.note)

        if rc == 0, let capturedPath = result.path, await validRecording(at: capturedPath) {
            // Bakes the real, resolved quality (e.g. "1080p Premium", not whatever
            // VideoQuality was *requested*) into the filename itself, right after the
            // [LIVE]/[VOD] tag — same info already shown in the push notification, but
            // visible on disk without having to dig through the log. Renamed after the
            // fact rather than built into yt-dlp's own -o template: the clean label is
            // derived from %(format_note)s (see qualityLabel(fromFormatNote:)), which
            // for a merge comes back as e.g. "1080p Premium+medium" — not something
            // yt-dlp's template language can trim on its own, whereas Swift already has
            // to do that exact trimming for the push notification anyway.
            // Computed here (not after the rename block below) so writeArchiveInfoFile,
            // called from inside that block, can include it — moved up from its
            // original spot right before the final return, which is now unreachable
            // from inside that block's scope.
            let expectedHeight = expectedMaxHeight(meta: meta, quality: quality)
            let achieved = achievedHeight(fromQualityLabel: capturedQualityLabel)
            let qualityConfirmed: Bool? = (expectedHeight != nil && achieved != nil) ? (achieved! >= expectedHeight!) : nil

            var finalPath = capturedPath
            do {
                let original = URL(fileURLWithPath: capturedPath)
                let dir = original.deletingLastPathComponent()
                let originalBase = original.deletingPathExtension().lastPathComponent
                // .backwards + only the *last* match: not replacingOccurrences(of:with:),
                // which rewrites every match — a livestream legitimately titled with
                // "[LIVE]" in it (common enough in concert-stream titling) would get the
                // quality label spliced in twice, once at the real tag and once inside
                // the title itself. The template always puts the real tag right before
                // the trailing "(id)", i.e. last in the string, so the last match is the
                // one actually meant. Found 16-10-2026 during a review, not a real report.
                var renamedBase = originalBase
                if let qualityLabel = capturedQualityLabel,
                   let tagRange = originalBase.range(of: "[\(tag)]", options: .backwards) {
                    renamedBase.replaceSubrange(tagRange, with: "[\(tag)] [\(qualityLabel)]")
                }

                if renamedBase != originalBase {
                    let renamedVideo = dir.appendingPathComponent(renamedBase + "." + original.pathExtension)
                    if (try? FileManager.default.moveItem(at: original, to: renamedVideo)) != nil {
                        finalPath = renamedVideo.path
                    } else {
                        renamedBase = originalBase
                    }
                }
                // --write-thumbnail/--convert-thumbnails write under the *original*
                // (pre-quality-rename) base name, same as the video did before the
                // rename above — move it alongside so both share the final name.
                for ext in ["jpg", "jpeg", "webp", "png"] {
                    let candidate = dir.appendingPathComponent(originalBase + "." + ext)
                    guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
                    try? FileManager.default.moveItem(at: candidate, to: dir.appendingPathComponent(renamedBase + "." + ext))
                    break
                }
                // Subtitles are named "<base>.<lang>.srt" — could be more than one file
                // (one per available language), unlike the thumbnail above, so every
                // match gets renamed rather than stopping at the first.
                if let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                    let subtitlePrefix = originalBase + "."
                    for entry in entries where entry.hasPrefix(subtitlePrefix) && entry.hasSuffix(".srt") {
                        let langSuffix = String(entry.dropFirst(originalBase.count))
                        try? FileManager.default.moveItem(
                            at: dir.appendingPathComponent(entry),
                            to: dir.appendingPathComponent(renamedBase + langSuffix))
                    }
                }
                writeInfoFile(dir: dir, base: renamedBase, meta: meta)
                // Personal archival document (title/channel/URL/codecs/measured
                // bitrates/file size/format IDs) — added 17-10-2026 on request, modeled
                // after the user's own manual-download archive notes but generic (no
                // concert-specific facts like a venue or performance date, since those
                // aren't in any video's metadata — that context was the user's own
                // knowledge about those specific videos, not something extractable here).
                await writeArchiveInfoFile(
                    dir: dir, base: renamedBase, url: url, meta: meta, tag: tag,
                    formatId: capturedFormatId, qualityLabel: capturedQualityLabel,
                    videoPath: finalPath,
                    expectedHeight: expectedHeight, achieved: achieved, qualityConfirmed: qualityConfirmed)
                // DOWNLOADED first — on request 17-10-2026, so the one thing most
                // worth knowing doesn't require scrolling past a full yt-dlp
                // transcript (which can run to hundreds of progress lines) to find.
                // The format table right after it answers "what else was available",
                // with the matching row(s) bolded so there's no need to
                // cross-reference the format_id above against the table by hand.
                let downloadedHeader = "===== DOWNLOADED =====\n\(capturedFormatId ?? "?")"
                    + (capturedQualityLabel.map { " (\($0))" } ?? "") + "\n\n"
                let formatsSection = "===== Available formats (yt-dlp -F equivalent, from the same pre-download metadata fetch) =====\n"
                    + formatTable(meta: meta, downloadedFormatId: capturedFormatId) + "\n\n"
                let fullLog = downloadedHeader + formatsSection + transcript
                try? fullLog.write(to: dir.appendingPathComponent(renamedBase + ".ytdlp.log"), atomically: true, encoding: .utf8)
            }
            switch qualityConfirmed {
            case true:
                log("[\(label)] Download complete (\(tag)) → \(finalPath) ✅ confirmed best available for this video")
            case false:
                log("[\(label)] Download complete (\(tag)) → \(finalPath) ⚠️ got \(achieved ?? 0)p, "
                    + "but \(expectedHeight ?? 0)p was actually available — check the .ytdlp.log")
            case nil:
                log("[\(label)] Download complete (\(tag)) → \(finalPath)")
            }
            return (true, finalPath, capturedFormatId, capturedQualityLabel, qualityConfirmed)
        }

        // Neither recovery path below knows a real format_id (see the comment on the
        // reddenNaFout branch), so there's nothing to bold here — just the plain table,
        // same as before, now placed ahead of the attempt transcripts either way.
        let formatsSection = "===== Available formats (yt-dlp -F equivalent, from the same pre-download metadata fetch) =====\n"
            + formatTable(meta: meta) + "\n\n"

        // Foutcode is hier geen eindoordeel: zie reddenNaFout. Eerst kijken wat
        // er op schijf staat, dan pas iemand wakker maken.
        if let gered = await reddenNaFout(root: root, url: url, tag: tag, label: label) {
            let recoveryStatus = isLive ? "Partial live recording saved" : "Recording recovered"
            log("[\(label)] \(recoveryStatus) (\(tag)) → \(gered)")
            // Geen format_id beschikbaar hier — de --print after_move-regel vuurt
            // alleen bij een schone afsluiting, en dit pad is juist voor een
            // vuile. reddenNaFout() wordt alleen gebruikt als de losse sporen al
            // samengevoegd zijn (of al een los, compleet bestand was), dus de
            // "viel terug op het enkele noodformaat"-vraag is hier sowieso niet
            // aan de orde zoals bij een schone, verse download.
            let geredURL = URL(fileURLWithPath: gered)
            let geredDir = geredURL.deletingLastPathComponent()
            let geredBase = geredURL.deletingPathExtension().lastPathComponent
            // LIVE captures almost always land here (yt-dlp commonly exits non-zero
            // the moment a live stream ends, even though the file itself is fine) —
            // confirmed 17-10-2026 on the very first real LIVE capture tested this
            // session: it had no .txt/.archive-info.txt at all, because this branch
            // never called either writer. No format_id/qualityLabel is known here
            // (see the comment above), so the archive doc's format/quality-confirmation
            // sections just read "(unknown)"/"not evaluated" instead of guessing.
            writeInfoFile(dir: geredDir, base: geredBase, meta: meta)
            await writeArchiveInfoFile(
                dir: geredDir, base: geredBase, url: url, meta: meta, tag: tag,
                formatId: nil, qualityLabel: nil, videoPath: gered,
                expectedHeight: nil, achieved: nil, qualityConfirmed: nil)
            // No clean format_id from yt-dlp itself on this path (see above) — but the
            // real file is right there, so its actual resolution/codec can be matched
            // back against the same format list to figure out which row it almost
            // certainly was, same forensic approach already used by hand earlier this
            // session to double-check a download's quality. Explicitly labeled
            // "inferred" rather than presented as a confirmed yt-dlp result, since it's
            // a match on resolution+codec family, not a guarantee of the exact id.
            let inferredId = await inferDownloadedFormatId(meta: meta, videoPath: gered)
            let geredFormatsSection = "===== Available formats (yt-dlp -F equivalent, from the same pre-download metadata fetch) =====\n"
                + formatTable(meta: meta, downloadedFormatId: inferredId) + "\n\n"
            let geredHeader = inferredId.map { "===== DOWNLOADED (inferred from the saved file's actual resolution/codec — no clean yt-dlp confirmation on this recovery path) =====\n\($0)\n\n" } ?? ""
            try? (geredHeader + geredFormatsSection + transcript).write(
                to: geredDir.appendingPathComponent(geredBase + ".ytdlp.log"),
                atomically: true, encoding: .utf8)
            return (!isLive, gered, nil, nil, nil)
        }

        let failure = rc == 0 ? "yt-dlp exited successfully, but no playable recording was verified." : tail(err, lines: 12)
        log("[\(label)] Download failed (\(tag), rc=\(rc)): \(failure)")
        // No real output file to match a name with, but the transcript is often the
        // only place that shows *why* — written under a name that's at least found
        // next to the (failed) video. No colons: same reasoning as --no-windows-filenames
        // above, just applied to a name this function builds itself instead of yt-dlp's.
        // "/" also needs handling here specifically — unlike the video/thumbnail/info
        // filenames above, which all come from yt-dlp's own %(title)s (sanitized by
        // yt-dlp itself), this name is built directly from the free-text label, which
        // could be an actual artist name like "AC/DC" — appendingPathComponent would
        // silently read that as a subdirectory that doesn't exist, and try? would
        // swallow the resulting write failure with nothing written at all. Found
        // 16-10-2026 during a review, not from a real report.
        let veiligLabel = label.replacingOccurrences(of: "/", with: "-")
        let faalFormatter = DateFormatter()
        faalFormatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let failedLogName = "\(veiligLabel) [\(tag)] — FAILED \(faalFormatter.string(from: Date())).ytdlp.log"
        try? (formatsSection + transcript).write(to: root.appendingPathComponent(failedLogName), atomically: true, encoding: .utf8)
        return (false, nil, nil, nil, nil)
    }

    /// When quality is .premium and the user opted into downloadAltPremiumCodec on
    /// this video (see that field), checks whether YouTube actually offers Premium
    /// in a second, different video codec for this exact video — confirmed
    /// 17-10-2026: some Pinkpop Archive uploads have both a VP9-Premium and an
    /// AV1-Premium track, and the primary download's own selector only ever picks
    /// one of the two (not necessarily the smaller/more efficient one). If a real
    /// alternate exists, downloads it too as a separate "VOD ALT" file, which goes
    /// through the exact same pipeline as any other download — its own thumbnail/
    /// info/subtitles/.ytdlp.log, the log being the existing, already-bolded
    /// "which row did we get" answer rather than a new explanation format.
    /// Fire-and-forget: runs after the primary file already succeeded, and a
    /// failure here is only logged — it never touches the primary download's own
    /// success/failure or notification.
    private func downloadAlternatePremiumCodec(url: String, label: String, videoId: UUID, meta: [String: Any], primaryFormatId: String?, primaryQualityLabel: String?, primaryVideoPath: String?) async {
        guard let formats = meta["formats"] as? [[String: Any]] else { return }
        // The primary download's video-only component (before the "+audio" half) —
        // nothing to compare against without it (e.g. it fell back to a single
        // combined noodformaat, which never has a "+", same check used elsewhere).
        guard let primaryFormatId, let primaryVideoId = primaryFormatId.split(separator: "+").first.map(String.init) else { return }
        guard let primaryFormat = formats.first(where: { ($0["format_id"] as? String) == primaryVideoId }),
              let primaryFamily = codecFamily(primaryFormat["vcodec"] as? String) else { return }

        // Compares by codec *family* (e.g. "av01", not the full "av01.0.08M.08"
        // profile string, and folding YouTube's two different names for the same
        // VP9 codec — bare "vp9" on webm formats, "vp09.xx.xx.xx" on mp4-dash ones,
        // see codecFamily) — two Premium tracks in the same family are just
        // different resolutions/bitrates of the same codec, not a real A/B choice.
        let altFamilies = Set(formats.compactMap { f -> String? in
            guard let note = f["format_note"] as? String, note.localizedCaseInsensitiveContains("Premium"),
                  (f["acodec"] as? String) == "none",
                  let family = codecFamily(f["vcodec"] as? String), family != primaryFamily else { return nil }
            return family
        })
        guard !altFamilies.isEmpty else {
            log("[\(label)] Alternate Premium codec requested, but YouTube only offers one Premium codec for this video — nothing extra to download.")
            return
        }
        // Deliberately not a specific format_id pulled from this (by now
        // potentially minutes-old) meta snapshot: confirmed 17-10-2026 that YouTube
        // can hand back a *different* numeric format_id for the same video's
        // Premium track between separate yt-dlp invocations mere seconds apart —
        // the primary download's own run got "356", an id pulled from meta here
        // ("721") no longer resolved by the time this second, independent yt-dlp
        // process ran its own fresh extraction ("Requested format is not
        // available") — a third fresh check moments later returned "616" instead.
        // Same instability already noted elsewhere in this file re: the
        // SABR-streaming rollout. An explicit per-family `^=` (starts-with) chain,
        // re-resolved fresh by this invocation itself, is robust to that id churn —
        // only the numeric id was ever unstable, not which codec families exist.
        // codecRawPrefixes below expands "vp9" to both its real yt-dlp spellings.
        let altFilter = altFamilies
            .flatMap { codecRawPrefixes[$0] ?? [$0] }
            .map { "bv[format_note*=Premium][vcodec^=\($0)]+ba" }
            .joined(separator: "/")
        log("[\(label)] Also downloading the alternate Premium codec (not \(primaryFamily)) alongside the primary file.")
        let (ok, path, altFormatId, altQualityLabel, _) = await downloadVideo(
            url: url, label: label, tag: "VOD ALT", isLive: false, videoId: videoId,
            quality: .premium, meta: meta, formatFilterOverride: altFilter)
        if ok {
            log("[\(label)] Alternate Premium codec download complete → \(path ?? "?")")
            // Same show, same source, two codecs — one combined document reads
            // better than two near-duplicate files that only really differ in the
            // per-codec specs section (on request 17-10-2026, after shipping the
            // two-file version first). Only merged once this second download
            // genuinely succeeded, not assumed in advance.
            await mergeArchiveInfoFiles(
                url: url, meta: meta,
                primaryVideoPath: primaryVideoPath, primaryFormatId: primaryFormatId,
                primaryQualityLabel: primaryQualityLabel, primaryFamily: primaryFamily,
                altVideoPath: path, altFormatId: altFormatId,
                altQualityLabel: altQualityLabel, altFamilies: altFamilies)
        } else {
            log("[\(label)] Alternate Premium codec download failed — YouTube may not be offering that codec right now (format availability can shift between requests). Primary file is unaffected.")
        }
    }

    /// Replaces the primary file's standalone archive-info.txt with one combined
    /// document covering both codecs (shared SOURCE/DOWNLOAD PROCESS, then one
    /// TECHNICAL SPECIFICATIONS/QUALITY CONFIRMATION section per file), and
    /// deletes the alt file's now-redundant standalone one — both already exist by
    /// the time this runs (each written by its own downloadVideo → writeArchiveInfoFile
    /// call), this just consolidates them into the one the primary file keeps.
    private func mergeArchiveInfoFiles(
        url: String, meta: [String: Any],
        primaryVideoPath: String?, primaryFormatId: String?, primaryQualityLabel: String?, primaryFamily: String,
        altVideoPath: String?, altFormatId: String?, altQualityLabel: String?, altFamilies: Set<String>
    ) async {
        guard let primaryVideoPath, let altVideoPath else { return }
        func archiveInfoURL(for videoPath: String) -> URL {
            let url = URL(fileURLWithPath: videoPath)
            let base = url.deletingPathExtension().lastPathComponent
            return url.deletingLastPathComponent().appendingPathComponent(base + ".archive-info.txt")
        }
        let altFamily = altFamilies.sorted().joined(separator: "/")
        let primaryExpected = expectedMaxHeight(meta: meta, quality: .premium)
        let primaryAchieved = achievedHeight(fromQualityLabel: primaryQualityLabel)
        let altExpected = expectedMaxHeight(meta: meta, quality: .premium)
        let altAchieved = achievedHeight(fromQualityLabel: altQualityLabel)

        var lines: [String] = []
        lines.append("VIDEO ARCHIVE INFO")
        lines.append("")
        lines.append("Filenames:")
        lines.append(URL(fileURLWithPath: primaryVideoPath).lastPathComponent + " (\(primaryFamily))")
        lines.append(URL(fileURLWithPath: altVideoPath).lastPathComponent + " (\(altFamily))")
        lines.append("")
        lines += sourceInfoLines(url: url, meta: meta)
        lines += downloadProcessIntroLines()
        lines.append("YouTube offers this video's Premium track in two different codecs; both were "
            + "downloaded for comparison.")
        lines.append("")
        lines += await technicalSpecsBlock(
            sectionSuffix: " — \(primaryFamily.uppercased()) (primary file)", videoPath: primaryVideoPath,
            formatId: primaryFormatId, qualityLabel: primaryQualityLabel,
            expectedHeight: primaryExpected,
            achieved: primaryAchieved,
            qualityConfirmed: (primaryExpected != nil && primaryAchieved != nil) ? (primaryAchieved! >= primaryExpected!) : nil)
        lines.append("")
        lines += await technicalSpecsBlock(
            sectionSuffix: " — \(altFamily.uppercased()) (alternate file)", videoPath: altVideoPath,
            formatId: altFormatId, qualityLabel: altQualityLabel,
            expectedHeight: altExpected,
            achieved: altAchieved,
            qualityConfirmed: (altExpected != nil && altAchieved != nil) ? (altAchieved! >= altExpected!) : nil)
        lines.append("")
        lines += archiveNotesLines()

        try? lines.joined(separator: "\n").write(to: archiveInfoURL(for: primaryVideoPath), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: archiveInfoURL(for: altVideoPath))
    }

    /// Canonical codec family name from a raw yt-dlp vcodec string (e.g.
    /// "av01.0.08M.08" → "av01") — folds VP9's two different spellings ("vp9" on
    /// webm formats, "vp09.xx.xx.xx" on mp4-dash ones, confirmed 17-10-2026 by a
    /// failed exclusion filter that silently let a "vp09..." format through a
    /// `!*=vp9` check) into one name, so codec comparisons don't miss a match
    /// purely because of which container happened to carry that encode.
    private func codecFamily(_ vcodec: String?) -> String? {
        guard let base = vcodec?.split(separator: ".").first.map(String.init) else { return nil }
        return base == "vp09" ? "vp9" : base
    }

    /// Raw yt-dlp vcodec prefixes to actually try in a `-f` selector for a given
    /// codecFamily() name — only "vp9" needs more than one, see codecFamily.
    private let codecRawPrefixes: [String: [String]] = ["vp9": ["vp09", "vp9"]]

    /// Turns yt-dlp's raw %(format_note)s (e.g. "1080p Premium+medium" for a
    /// merged video+audio pair) into just the human-readable video-quality part
    /// ("1080p Premium") for push notifications — the audio note after the "+"
    /// isn't something a user needs to see.
    private func qualityLabel(fromFormatNote note: String?) -> String? {
        guard let note, !note.isEmpty else { return nil }
        return note.split(separator: "+", maxSplits: 1).first.map(String.init)
    }

    /// The real height actually achievable for this quality choice, on this exact
    /// video — read straight off the same real format list availableQualities()
    /// uses, so it's already resolved by the time a download starts (no extra
    /// network request). Scoped to the same codec the real selector targets (avc1,
    /// plus any Premium-tagged track specifically for .premium — see
    /// VideoQuality.formatFilter) so this never flags .premium falling back to
    /// .best's result on a video without one as if that were a shortfall: when no
    /// Premium track exists, this returns exactly the same ceiling .best would.
    private func expectedMaxHeight(meta: [String: Any], quality: VideoQuality) -> Int? {
        guard let formats = meta["formats"] as? [[String: Any]], !formats.isEmpty else { return nil }
        var candidates = formats.compactMap { f -> Int? in
            guard let vcodec = f["vcodec"] as? String, vcodec.hasPrefix("avc1"),
                  (f["acodec"] as? String) == "none" else { return nil }
            return f["height"] as? Int
        }
        if quality == .premium {
            candidates += formats.compactMap { f -> Int? in
                guard let note = f["format_note"] as? String, note.localizedCaseInsensitiveContains("Premium"),
                      (f["acodec"] as? String) == "none" else { return nil }
                return f["height"] as? Int
            }
        }
        guard let maxHeight = candidates.max() else { return nil }
        return quality.heightCap.map { min($0, maxHeight) } ?? maxHeight
    }

    /// The height actually captured, parsed straight off the already-verified
    /// qualityLabel (e.g. "1080p Premium" → 1080) — reuses data already proven
    /// reliable for the push notification/filename, rather than trusting a new,
    /// unverified yt-dlp template field for the same thing.
    private func achievedHeight(fromQualityLabel label: String?) -> Int? {
        guard let label, let match = label.range(of: "^\\d+", options: .regularExpression) else { return nil }
        return Int(label[match])
    }

    /// Same information as "yt-dlp -F", built from the format list already in meta
    /// instead of a second network round-trip. Sorted by height so the table reads
    /// top-to-bottom the same way the resolution options do; audio-only and
    /// storyboard/image entries sort after (nil height) in whatever order they
    /// arrived in, grouped together at the end rather than interleaved.
    private func formatTable(meta: [String: Any], downloadedFormatId: String? = nil) -> String {
        guard let formats = meta["formats"] as? [[String: Any]], !formats.isEmpty else {
            return "(no format list available — this video has no real formats yet, e.g. a premiere that hasn't aired)"
        }
        // A merged download's format_id looks like "356+251" (video+audio) — split
        // so both component rows get marked, not just a never-matching exact
        // comparison against the whole combined id.
        let downloadedIds = Set((downloadedFormatId ?? "").split(separator: "+").map(String.init))
        let rows = formats.sorted { a, b in
            ((a["height"] as? Int) ?? -1) > ((b["height"] as? Int) ?? -1)
        }.map { f -> String in
            let id = (f["format_id"] as? String) ?? "?"
            let ext = (f["ext"] as? String) ?? "?"
            let resolution: String
            if let w = f["width"] as? Int, let h = f["height"] as? Int {
                resolution = "\(w)x\(h)"
            } else {
                resolution = (f["vcodec"] as? String) == "none" ? "audio only" : "—"
            }
            let tbr = (f["tbr"] as? Double) ?? (f["tbr"] as? Int).map(Double.init)
            let tbrStr = tbr.map { String(format: "%.0fk", $0) } ?? "-"
            let vcodec = (f["vcodec"] as? String).flatMap { $0 == "none" ? nil : $0 }
            let acodec = (f["acodec"] as? String).flatMap { $0 == "none" ? nil : $0 }
            let note = (f["format_note"] as? String).map { " [\($0)]" } ?? ""
            let codecs = [vcodec, acodec].compactMap { $0 }.joined(separator: "+")
            let line = "\(id)\t\(ext)\t\(resolution)\t\(tbrStr)\t\(codecs)\(note)"
            // Marked with **bold** markdown rather than anything terminal/ANSI-only —
            // readable either way (as literal asterisks in a plain text viewer, or
            // rendered bold in anything that understands markdown), on request
            // 17-10-2026 to make the one actually-downloaded row stand out at a glance
            // instead of having to cross-reference the DOWNLOADED line by hand.
            return downloadedIds.contains(id) ? "**\(line)**" : line
        }
        return (["id\text\tresolution\ttbr\tcodecs"] + rows).joined(separator: "\n")
    }

    /// Writes "<base>.txt" next to the downloaded video with its description and
    /// chapters (if YouTube provided either) — both already present in the same
    /// metadata fetch checkOneVideo did to decide the video was ready, so no extra
    /// network request. Skipped entirely rather than writing an empty/title-only
    /// file when the video has neither.
    private func writeInfoFile(dir: URL, base: String, meta: [String: Any]) {
        var parts: [String] = []
        if let description = meta["description"] as? String, !description.isEmpty {
            parts.append(description)
        }
        if let chapterLines = formattedChapters(meta) {
            parts.append("Chapters:\n" + chapterLines)
        }
        guard !parts.isEmpty else { return }
        try? parts.joined(separator: "\n\n").write(
            to: dir.appendingPathComponent(base + ".txt"), atomically: true, encoding: .utf8)
    }

    /// Personal archival document, modeled after the user's own manual-download
    /// notes (17-10-2026) but generic: title/channel/upload date/URL/video ID,
    /// the exact format selector and format IDs Reprise used, and *measured*
    /// (not just YouTube's stated) codec/resolution/bitrate/file size via ffprobe
    /// on the real downloaded file — the same rigor already used earlier this
    /// session to double-check quality by hand. No concert-specific facts (venue,
    /// performance date) since those aren't in any video's metadata; that context
    /// in the user's own notes was their own knowledge, not something extractable
    /// here for an arbitrary video. Written in English throughout (unlike the
    /// manual Dutch originals, done this way on request so it's consistent for
    /// any channel/language Reprise tracks, not just Dutch ones).
    private func writeArchiveInfoFile(
        dir: URL, base: String, url: String, meta: [String: Any], tag: String,
        formatId: String?, qualityLabel: String?, videoPath: String?,
        expectedHeight: Int?, achieved: Int?, qualityConfirmed: Bool?
    ) async {
        guard let videoPath else { return }
        var lines: [String] = []
        lines.append("VIDEO ARCHIVE INFO")
        lines.append("")
        lines.append("Filename:")
        lines.append(URL(fileURLWithPath: videoPath).lastPathComponent)
        lines.append("")
        lines += sourceInfoLines(url: url, meta: meta)
        lines += downloadProcessIntroLines()
        lines.append("")
        lines += await technicalSpecsBlock(
            sectionSuffix: "", videoPath: videoPath, formatId: formatId, qualityLabel: qualityLabel,
            expectedHeight: expectedHeight, achieved: achieved, qualityConfirmed: qualityConfirmed)
        lines.append("")
        lines += archiveNotesLines()
        try? lines.joined(separator: "\n").write(
            to: dir.appendingPathComponent(base + ".archive-info.txt"), atomically: true, encoding: .utf8)
    }

    /// Shared with mergeArchiveInfoFiles below — same facts for both files of an
    /// A/B pair (same video, same upload), so there's no reason for them to differ.
    private func sourceInfoLines(url: String, meta: [String: Any]) -> [String] {
        var lines: [String] = []
        lines.append(String(repeating: "-", count: 40))
        lines.append("SOURCE")
        lines.append(String(repeating: "-", count: 40))
        lines.append("Title:")
        lines.append((meta["title"] as? String) ?? (meta["fulltitle"] as? String) ?? "(unknown)")
        lines.append("")
        lines.append("Channel:")
        lines.append((meta["uploader"] as? String) ?? (meta["channel"] as? String) ?? "(unknown)")
        lines.append("")
        lines.append("Uploaded:")
        lines.append(formattedUploadDate(meta["upload_date"] as? String) ?? "(unknown)")
        lines.append("")
        lines.append("YouTube:")
        lines.append(url)
        lines.append("")
        lines.append("Video ID:")
        lines.append((meta["id"] as? String) ?? extractYouTubeID(from: url) ?? "(unknown)")
        lines.append("")
        return lines
    }

    private func downloadProcessIntroLines() -> [String] {
        var lines: [String] = []
        lines.append(String(repeating: "-", count: 40))
        lines.append("DOWNLOAD PROCESS")
        lines.append(String(repeating: "-", count: 40))
        let today = DateFormatter()
        today.dateFormat = "d MMMM yyyy"
        today.locale = Locale(identifier: "en_US")
        lines.append("Downloaded automatically by Reprise (macOS menu-bar app) via a YouTube account "
            + "(browser cookies), on \(today.string(from: Date())).")
        lines.append("Video and audio tracks downloaded separately and merged into an MKV container "
            + "with ffmpeg. No re-encoding, recompression, or quality loss applied.")
        return lines
    }

    private func archiveNotesLines() -> [String] {
        var lines: [String] = []
        lines.append(String(repeating: "-", count: 40))
        lines.append("NOTES")
        lines.append(String(repeating: "-", count: 40))
        lines.append("- Downloaded and verified automatically by Reprise.")
        lines.append("- See the accompanying .ytdlp.log for the full format list and download transcript.")
        lines.append("- For personal archival use only; not for distribution.")
        return lines
    }

    /// The per-file part (format/codec/bitrate/quality-confirmation) — extracted so
    /// mergeArchiveInfoFiles can show one of these per codec in a single combined
    /// document instead of two near-duplicate files that only differ here.
    /// sectionSuffix distinguishes the two in a merged doc (e.g. " — VP9 (primary
    /// file)"); empty for the common single-file case, leaving the headings as
    /// they've always been.
    private func technicalSpecsBlock(
        sectionSuffix: String, videoPath: String, formatId: String?, qualityLabel: String?,
        expectedHeight: Int?, achieved: Int?, qualityConfirmed: Bool?
    ) async -> [String] {
        var lines: [String] = []
        lines.append(String(repeating: "-", count: 40))
        lines.append("TECHNICAL SPECIFICATIONS\(sectionSuffix)")
        lines.append(String(repeating: "-", count: 40))
        lines.append("Formats downloaded:")
        lines.append(formatId ?? "(unknown)")
        lines.append("")
        lines.append("Container: Matroska Video (.mkv)")
        lines.append("Source: DASH / HTTPS stream (YouTube)")
        lines.append("")
        if let probe = await ffprobeSpecs(videoPath: videoPath) {
            lines.append("Resolution: \(probe.width)x\(probe.height)")
            lines.append("")
            lines.append("Video:")
            lines.append("  Codec: \(probe.videoCodec)" + (qualityLabel.map { " — \($0)" } ?? ""))
            lines.append("  Measured bitrate: \(probe.videoKbps) kb/s (measured directly from the "
                + "file, not just YouTube's stated rate)")
            lines.append("")
            lines.append("Audio:")
            lines.append("  Codec: \(probe.audioCodec)")
            lines.append("  Measured bitrate: \(probe.audioKbps) kb/s")
            lines.append("  Channels: \(probe.channels)")
            lines.append("  Sample rate: \(probe.sampleRate) Hz")
            lines.append("")
            lines.append("File size: \(probe.fileSizeText) (\(probe.fileSizeBytes) bytes)")
            lines.append("Measured overall bitrate: \(probe.videoKbps + probe.audioKbps) kb/s")
            lines.append("Duration: \(probe.durationText)")
        } else {
            lines.append("(ffprobe not found — technical specs unavailable. yt-dlp's own stated "
                + "format details are in the accompanying .ytdlp.log.)")
        }
        lines.append("")
        lines.append(String(repeating: "-", count: 40))
        lines.append("QUALITY CONFIRMATION\(sectionSuffix)")
        lines.append(String(repeating: "-", count: 40))
        switch qualityConfirmed {
        case true:
            lines.append("Confirmed best available: this matches the highest real ceiling "
                + "YouTube offered for this video at download time.")
        case false:
            lines.append("⚠️ Got \(achieved ?? 0)p, but \(expectedHeight ?? 0)p was actually "
                + "available — see the .ytdlp.log for the full format list.")
        case nil:
            lines.append("Not evaluated (no real format list to compare against).")
        }
        return lines
    }

    /// yt-dlp's upload_date is a bare "YYYYMMDD" string — turned into something
    /// readable ("13 June 2026") for the archive document rather than shown raw.
    private func formattedUploadDate(_ raw: String?) -> String? {
        guard let raw, raw.count == 8 else { return nil }
        let inFormat = DateFormatter()
        inFormat.dateFormat = "yyyyMMdd"
        inFormat.locale = Locale(identifier: "en_US_POSIX")
        guard let date = inFormat.date(from: raw) else { return nil }
        let outFormat = DateFormatter()
        outFormat.dateFormat = "d MMMM yyyy"
        outFormat.locale = Locale(identifier: "en_US")
        return outFormat.string(from: date)
    }

    private struct FFProbeSpecs {
        let width: Int
        let height: Int
        let videoCodec: String
        let audioCodec: String
        let channels: Int
        let sampleRate: Int
        let videoKbps: Int
        let audioKbps: Int
        let durationText: String
        let fileSizeText: String
        let fileSizeBytes: Int64
    }

    /// Real, measured specs from the actual downloaded file — not yt-dlp's stated
    /// format details, which can differ from what was actually achieved (same
    /// reasoning as expectedMaxHeight/achievedHeight elsewhere in this file).
    /// Sums every packet's size for video and audio separately to get a genuine
    /// average bitrate, the same manual methodology used earlier this session to
    /// double-check a download by hand — just automated here.
    private func ffprobeSpecs(videoPath: String) async -> FFProbeSpecs? {
        guard let ffprobePath else { return nil }
        async let videoInfo = runProcess(ffprobePath, [
            "-v", "quiet", "-select_streams", "v:0",
            "-show_entries", "stream=codec_name,width,height",
            "-of", "default=noprint_wrappers=1", videoPath])
        async let audioInfo = runProcess(ffprobePath, [
            "-v", "quiet", "-select_streams", "a:0",
            "-show_entries", "stream=codec_name,sample_rate,channels",
            "-of", "default=noprint_wrappers=1", videoPath])
        async let durationInfo = runProcess(ffprobePath, [
            "-v", "quiet", "-show_entries", "format=duration", "-of", "csv=p=0", videoPath])
        async let videoPacketSizes = runProcess(ffprobePath, [
            "-v", "quiet", "-select_streams", "v:0",
            "-show_entries", "packet=size", "-of", "csv=p=0", videoPath])
        async let audioPacketSizes = runProcess(ffprobePath, [
            "-v", "quiet", "-select_streams", "a:0",
            "-show_entries", "packet=size", "-of", "csv=p=0", videoPath])

        func field(_ output: String, _ key: String) -> String? {
            output.split(separator: "\n").first { $0.hasPrefix("\(key)=") }
                .map { String($0.dropFirst(key.count + 1)) }
        }
        func sumPacketBytes(_ output: String) -> Int64 {
            output.split(separator: "\n").reduce(Int64(0)) { total, line in
                let digits = line.filter { $0.isNumber }
                return total + (Int64(digits) ?? 0)
            }
        }

        let (_, videoOut, _) = await videoInfo
        let (_, audioOut, _) = await audioInfo
        let (_, durationOut, _) = await durationInfo
        let (_, videoSizesOut, _) = await videoPacketSizes
        let (_, audioSizesOut, _) = await audioPacketSizes

        guard let width = field(videoOut, "width").flatMap(Int.init),
              let height = field(videoOut, "height").flatMap(Int.init),
              let duration = Double(durationOut.trimmingCharacters(in: .whitespacesAndNewlines)),
              duration > 0,
              let fileSizeBytes = (try? FileManager.default.attributesOfItem(atPath: videoPath))?[.size] as? Int64
        else { return nil }

        let videoBytes = sumPacketBytes(videoSizesOut)
        let audioBytes = sumPacketBytes(audioSizesOut)
        let videoKbps = Int((Double(videoBytes) * 8 / duration) / 1000)
        let audioKbps = Int((Double(audioBytes) * 8 / duration) / 1000)

        let h = Int(duration) / 3600, m = (Int(duration) % 3600) / 60, s = Int(duration) % 60
        let durationText = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
        let fileSizeGiB = Double(fileSizeBytes) / 1024 / 1024 / 1024

        return FFProbeSpecs(
            width: width, height: height,
            videoCodec: field(videoOut, "codec_name") ?? "unknown",
            audioCodec: field(audioOut, "codec_name") ?? "unknown",
            channels: field(audioOut, "channels").flatMap(Int.init) ?? 0,
            sampleRate: field(audioOut, "sample_rate").flatMap(Int.init) ?? 0,
            videoKbps: videoKbps, audioKbps: audioKbps,
            durationText: durationText,
            fileSizeText: String(format: "%.2f GiB", fileSizeGiB),
            fileSizeBytes: fileSizeBytes)
    }

    /// ffprobe and yt-dlp name the same codecs differently ("h264"/"av1" vs. yt-dlp's
    /// "avc1"/"av01" format-table prefixes) — maps ffprobe's codec_name to the prefix
    /// codecFamily() above would produce from a yt-dlp vcodec string, so the two are
    /// directly comparable. Only the ones that actually differ need an entry; anything
    /// else (e.g. "vp9") already matches as-is.
    private func ytdlpCodecFamily(fromFFprobeName name: String) -> String {
        switch name {
        case "h264": return "avc1"
        case "av1": return "av01"
        default: return name
        }
    }

    /// Best-effort reconstruction of which format a successful-but-dirty-exit download
    /// (see the reddenNaFout branch) actually got, for when yt-dlp's own clean
    /// after-download format print never fired. Matches the real file's measured
    /// resolution and codec family back against the same pre-download format list —
    /// the same forensic approach already used by hand earlier this session to
    /// double-check a download's quality — rather than a confirmed yt-dlp result.
    /// Prefers a combined (video+audio) row since that's what a live capture typically
    /// used; falls back to any resolution+codec match, or nil if nothing lines up.
    private func inferDownloadedFormatId(meta: [String: Any], videoPath: String) async -> String? {
        guard let probe = await ffprobeSpecs(videoPath: videoPath),
              let formats = meta["formats"] as? [[String: Any]] else { return nil }
        let targetFamily = ytdlpCodecFamily(fromFFprobeName: probe.videoCodec)
        let matches = formats.filter { f in
            guard (f["height"] as? Int) == probe.height,
                  let family = codecFamily(f["vcodec"] as? String) else { return false }
            return family == targetFamily
        }
        let combined = matches.first { f in
            guard let acodec = f["acodec"] as? String else { return false }
            return acodec != "none"
        }
        return (combined ?? matches.first)?["format_id"] as? String
    }

    /// yt-dlp's standard chapter shape: a list of {start_time, title} (seconds, string).
    /// Formatted as "m:ss — Title" (or "h:mm:ss" past the first hour), one per line.
    private func formattedChapters(_ meta: [String: Any]) -> String? {
        guard let chapters = meta["chapters"] as? [[String: Any]], !chapters.isEmpty else { return nil }
        let lines = chapters.compactMap { chapter -> String? in
            // Not just "as? Double": the very first chapter almost always starts at
            // exactly 0 seconds, which JSONSerialization can hand back as a plain Int
            // rather than a Double — the same quirk already found and worked around
            // for the "tbr" field elsewhere in this file. Without this fallback, that
            // near-universal first chapter would silently vanish from the info file.
            guard let start = (chapter["start_time"] as? Double) ?? (chapter["start_time"] as? Int).map(Double.init),
                  let title = chapter["title"] as? String else { return nil }
            let totalSeconds = Int(start)
            let h = totalSeconds / 3600, m = (totalSeconds % 3600) / 60, s = totalSeconds % 60
            let timestamp = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
            return "\(timestamp) — \(title)"
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Which videos already logged a "check window started" line (not persisted).
    private var loggedWindowStart: Set<UUID> = []

    /// Last time each video was checked while waiting for the VOD (not persisted).
    private var lastVodCheck: [UUID: Date] = [:]

    /// How long past the scheduled time we keep checking every 30 seconds
    /// before assuming something's off and backing way down.
    private let stillWaitingThreshold: TimeInterval = 3 * 24 * 3600
    /// The check interval once we've backed off.
    private let stalledCheckInterval: TimeInterval = 30 * 60
    private var lastStalledCheck: [UUID: Date] = [:]
    /// How long to hold off starting the VOD download after LIVE finished, giving
    /// YouTube's backend time to expose the real adaptive-quality formats instead
    /// of just the as-broadcast one. See the "vod" branch in checkVideo for the
    /// full story (03-10-2026).
    private let vodFormatSettleDelay: TimeInterval = 3 * 60

    /// Last time a failure notification was sent per video (not persisted).
    private var lastFailureNotify: [UUID: Date] = [:]

    private func notifyFailureThrottled(videoId: UUID, title: String, message: String) {
        let last = lastFailureNotify[videoId]
        if last == nil || Date().timeIntervalSince(last!) > failureNotifyCooldown {
            lastFailureNotify[videoId] = Date()
            notify(title: title, message: message)
        } else {
            log("(notification suppressed, already reported recently: \(title))")
        }
    }

    /// Videos currently mid-check, so "Check Now" and the automatic 30-second
    /// loop can never both be running for the same video at once. Without
    /// this, clicking Check Now at the wrong moment could start a second
    /// yt-dlp download in parallel with the automatic one — and if both reach
    /// the merge step, two ffmpeg processes writing the same output file at
    /// the same time.
    private var checkingNow: Set<UUID> = []

    /// Writes a mutated copy back by id, not by a possibly-stale index. checkOneVideo and
    /// checkReadinessMilestones both hold `index` across long `await` points (a live
    /// capture can take hours) — if something else (e.g. deleting a different premiere)
    /// changes `videos` in the meantime, that captured index can point past the end of the
    /// array or at an entirely different row. Looking the row up fresh by id means a late
    /// write either lands on the right row or silently no-ops if the row is gone, instead
    /// of crashing or overwriting an unrelated premiere's data. Confirmed reachable
    /// 26-09-2026: the row's trash button isn't disabled during an active download.
    private func writeBack(_ v: MonitoredVideo, id: UUID) {
        guard let idx = videos.firstIndex(where: { $0.id == id }) else { return }
        let current = videos[idx]
        guard current.url == v.url else { return }
        var updated = v
        updated.label = current.label
        updated.quality = current.quality
        updated.downloadAltPremiumCodec = current.downloadAltPremiumCodec
        if current.scheduledDate != v.scheduledDate {
            updated.scheduledDate = current.scheduledDate
            updated.dayBeforeCheckNotified = current.dayBeforeCheckNotified
            updated.hourBeforeCheckNotified = current.hourBeforeCheckNotified
        }
        guard current != updated else { return }
        videos[idx] = updated
        saveSchedule()
    }

    private let scheduleRefreshInterval: TimeInterval = 15 * 60

    private func restoreInterruptedDownloads() {
        var recovered = false
        for index in videos.indices {
            var video = videos[index]
            guard !video.vodDone else { continue }
            switch video.status {
            case .downloadingLive:
                video.interruptedDownload = InterruptedDownload(kind: .live, folder: video.activeDownloadFolder)
                video.status = .waiting
                video.retryNotBefore = nil
            case .downloadingVod:
                video.interruptedDownload = InterruptedDownload(kind: .vod, folder: video.activeDownloadFolder)
                video.status = .vodPending
                video.vodWaitingSince = video.vodWaitingSince ?? video.liveFinishedAt ?? Date()
                video.vodWaitReason = "Checking for a VOD to resume."
            default:
                continue
            }
            video.activeDownloadFolder = nil
            video.lastChecked = nil
            videos[index] = video
            recovered = true
            log("[\(video.label)] \(video.interruptedDownload?.recoveryMessage ?? "")")
        }
        if recovered { saveSchedule() }
    }

    private func applyScheduleChange(to video: inout MonitoredVideo, newDate: Date) {
        guard let index = videos.firstIndex(where: { $0.id == video.id }),
              videos[index].url == video.url, videos[index].scheduledDate == video.scheduledDate,
              abs(newDate.timeIntervalSince(video.scheduledDate)) >= 1 else { return }
        let oldDate = video.scheduledDate
        video.scheduledDate = newDate
        video.dayBeforeCheckNotified = nil
        video.hourBeforeCheckNotified = nil
        video.stillWaitingNotified = nil
        video.retryNotBefore = nil
        loggedWindowStart.remove(video.id)
        lastStalledCheck[video.id] = nil
        videos[index].scheduledDate = newDate
        writeBack(video, id: video.id)
        let oldTime = oldDate.formatted(date: .abbreviated, time: .shortened)
        let newTime = newDate.formatted(date: .abbreviated, time: .shortened)
        let message = "\(video.label): \(oldTime) → \(newTime)"
        log("Premiere rescheduled — \(message)")
        notify(title: "Premiere rescheduled", message: message)
    }

    private func checkOneVideo(index: Int, forceCheck: Bool = false, acceptAvailableVod: Bool = false) async {
        guard !isUpdatingYtDlp, videos.indices.contains(index) else { return }
        let videoId = videos[index].id
        guard !checkingNow.contains(videoId) else {
            log("[\(videos[index].label)] Already checking this one — skipped a second, overlapping check.")
            return
        }
        checkingNow.insert(videoId)
        defer { checkingNow.remove(videoId) }

        var v = videos[index]
        // De VOD alleen is genoeg om klaar te zijn. Eerst moesten liveDone én
        // vodDone waar zijn, maar dat loopt vast zodra de live-opname als
        // mislukt is weggeschreven: er valt dan niets meer te downloaden, de
        // laatste tak zet de status terug op "wachten", en hij blijft tot in
        // de eeuwigheid elke 35 seconden de metadata ophalen. Precies dat
        // gebeurde op 19-09-2026.
        //
        // Inhoudelijk is de VOD ook de volledige versie; de live-opname is het
        // vangnet voor als er nooit een VOD komt.
        if v.vodDone {
            // vodDone staying true forever if the file disappears meant this guard
            // returned before any download logic ran at all — "Check now" did
            // nothing (confirmed 11-10-2026: VOD deleted by hand from disk, the
            // row's refresh button had no visible effect, because this exact
            // return fired first regardless of forceCheck). Checking the file is
            // still actually there turns a silent dead end back into a normal
            // re-download.
            if let path = v.finalFilePath, FileManager.default.isReadableFile(atPath: path) {
                if v.status != .done { v.status = .done; writeBack(v, id: videoId) }
                return
            }
            log("[\(v.label)] VOD file is missing — will download it again.")
            v.vodDone = false
            v.finalFilePath = v.liveFilePath
            v.status = .vodPending
            v.vodWaitingSince = Date()
            v.vodWaitReason = "The saved VOD could not be found."
            writeBack(v, id: videoId)
        }

        var scheduleCheckOnly = false
        if !forceCheck {
            // Refresh distant schedules without polling them at the live cadence.
            if !v.liveDone && v.status != .vodPending {
                let checkFrom = v.scheduledDate.addingTimeInterval(-checkLeadTime)
                if Date() < checkFrom && v.interruptedDownload == nil {
                    if let last = v.lastChecked, Date().timeIntervalSince(last) < scheduleRefreshInterval { return }
                    scheduleCheckOnly = true
                }
            }

            // A premiere that never goes live had no upper bound here before:
            // once the window opened, this ran every 30 seconds forever. A
            // postponed or cancelled premiere would get checked, unattended,
            // for days or weeks straight — needless battery/CPU use, and
            // exactly the kind of relentless automated traffic that gets an
            // IP flagged by YouTube's bot detection over time. Rather than
            // silently give up (which would miss a premiere that really is
            // just late), slow way down instead: one heads-up notification,
            // then a check every 30 minutes instead of every 30 seconds.
            // v.lastChecked only gets set after a real metadata fetch (below) — nil
            // means this video has never actually been checked yet. Without this
            // guard, adding an already-published video (scheduledDate far in the
            // past, e.g. a plain non-premiere upload) fired this exact "still not
            // live" notification on its very first check, before the real check a
            // few lines down had any chance to just download it immediately.
            // Confirmed 17-10-2026 adding the Pinkpop 2012 Anouk video: the
            // misleading notification went out, then the VOD downloaded fine four
            // seconds later. Skipping it once here costs nothing — a video that's
            // genuinely still stalled will hit this same threshold again on its
            // second check, lastChecked no longer nil, and notify correctly then.
            if !v.liveDone && v.status != .vodPending && v.lastChecked != nil
                && Date().timeIntervalSince(v.scheduledDate) > stillWaitingThreshold {
                if v.interruptedDownload == nil && v.stillWaitingNotified != true {
                    v.stillWaitingNotified = true
                    writeBack(v, id: videoId)
                    log("[\(v.label)] Still not live \(Int(stillWaitingThreshold / 86400)) days after the "
                       + "scheduled time — slowing down to a check every 30 minutes instead of every 30 seconds.")
                    notify(title: "\(v.label) — still not live",
                          message: "It's been a few days past the scheduled time with no sign of it. "
                                 + "Still watching, just far less often now.")
                }
                let last = lastStalledCheck[v.id]
                if let last, Date().timeIntervalSince(last) < stalledCheckInterval {
                    return
                }
                lastStalledCheck[v.id] = Date()
            }

            // Once LIVE is already captured and we're only waiting for the VOD: check less often.
            if (v.liveDone || v.status == .vodPending) && !v.vodDone {
                let last = lastVodCheck[v.id]
                if let last, Date().timeIntervalSince(last) < vodWaitInterval {
                    return
                }
            }
        }

        if !scheduleCheckOnly && !loggedWindowStart.contains(v.id) {
            loggedWindowStart.insert(v.id)
            log("[\(v.label)] Check window started (scheduled time: \(v.scheduledDate.formatted(date: .abbreviated, time: .standard)))")
        }

        if v.liveDone || v.status == .vodPending { lastVodCheck[v.id] = Date() }
        let result = await fetchMeta(url: v.url)
        guard videos.contains(where: { $0.id == v.id && $0.url == v.url }) else { return }
        v.lastChecked = Date()
        guard let meta = result.meta else {
            let detail = tail(result.stderr)
            if v.status == .vodPending { v.vodWaitReason = "Could not check YouTube." }
            log("[\(v.label)] Check failed — could not fetch metadata (rc=\(result.exitCode)): \(detail)")
            writeBack(v, id: videoId)
            // Tot 26-09-2026 bleef dit stil: alleen een download-mislukking
            // stuurde een melding, een mislukte metadata-check nooit. Precies
            // dát liet die dag een uur lang voorbijgaan zonder dat er ook
            // maar één pushmelding afging — de gebruiker had geen idee dat
            // er iets mis was tot hij het zelf navroeg. Dezelfde afkoeltijd
            // als de andere mislukkingen, zodat dit niet elke 30 seconden
            // opnieuw afgaat.
            if !scheduleCheckOnly {
                notifyFailureThrottled(videoId: v.id, title: "\(v.label) — check failing",
                                       message: "Could not fetch video info: \(detail.isEmpty ? "see the log on the Mac Mini." : detail)")
            }
            return
        }

        let liveStatus = meta["live_status"] as? String ?? "unknown"
        let availability = meta["availability"] as? String ?? "unknown"
        if liveStatus == "is_upcoming", !v.liveDone,
           let newDate = premiereDate(in: meta), newDate.timeIntervalSince1970.isFinite,
           newDate.timeIntervalSince1970 > 0 {
            applyScheduleChange(to: &v, newDate: newDate)
        }
        let phase = desiredPhase(meta: meta, scheduled: v.scheduledDate)
        if scheduleCheckOnly, phase != "live", Date() < v.scheduledDate.addingTimeInterval(-checkLeadTime) {
            writeBack(v, id: videoId)
            return
        }
        log("[\(v.label)] Check: live_status=\(liveStatus), availability=\(availability), phase=\(phase ?? "not yet")")

        // The real, best chance to confirm Premium: lookupVideoInfo's check at
        // add-time usually sees an empty format list (the stream doesn't exist
        // yet), but by the time a premiere is actually live or VOD, the real
        // formats are here.
        if hasPremiumFormat(meta: meta) { settings.youtubePremiumConfirmed = true }

        let hasVodFormats = !((meta["formats"] as? [Any])?.isEmpty ?? true)
        if acceptAvailableVod && (phase != "vod" || !hasVodFormats || liveStatus == "is_upcoming" || liveStatus == "post_live") {
            v.vodWaitReason = "YouTube has not made a downloadable VOD available yet."
            writeBack(v, id: videoId)
            return
        }
        if phase == "live", !v.liveDone {
            // Na een mislukking even wachten. Zonder dit startte elke ronde van
            // dertig seconden een nieuwe poging die binnen twee seconden weer
            // faalde — op 19-09-2026 ruim een kwartier lang, mét telkens een
            // nieuwe "download started"-melding.
            if let wacht = v.retryNotBefore, Date() < wacht {
                writeBack(v, id: videoId)
                return
            }
            if v.liveNotified != true {
                notify(title: "Premiere is live!", message: "\(v.label) went live, download started.")
                v.liveNotified = true
            }
            let folder = downloadFolder(for: v, kind: .live)
            v.status = .downloadingLive
            v.activeDownloadFolder = folder.path
            writeBack(v, id: videoId)
            let (ok, path, _, _, _) = await downloadVideo(url: v.url, label: v.label, tag: "LIVE", isLive: true, videoId: v.id, quality: v.quality ?? .best, meta: meta, destination: folder)
            v.activeDownloadFolder = nil
            v.liveDone = ok
            if let path { v.finalFilePath = path }
            v.status = ok ? .vodPending : .waiting
            if ok {
                let finished = Date()
                v.liveFinishedAt = finished
                v.liveFilePath = path
                if v.interruptedDownload?.kind == .live { v.interruptedDownload = nil }
                v.vodWaitingSince = finished
                v.vodWaitReason = "Waiting for YouTube to publish the VOD."
                notify(title: "Live download complete", message: "\(v.label) — now waiting for the VOD version.")
            } else {
                if let path {
                    v.liveFilePath = path
                    v.partialLiveFilePath = path
                }
                v.interruptedDownload = InterruptedDownload(kind: .live, folder: folder.path)
                let retryDelay: TimeInterval = path == nil ? 5 * 60 : 30
                v.retryNotBefore = Date().addingTimeInterval(retryDelay)
                if path != nil {
                    notifyFailureThrottled(videoId: v.id, title: "Live recording interrupted",
                                           message: "\(v.label) — a partial recording was saved. Reprise will check whether the broadcast is still live.")
                } else {
                    log("[\(v.label)] Failed — next attempt not before 5 minutes from now.")
                    notifyFailureThrottled(videoId: v.id, title: "Live download failed", message: "\(v.label) — check the log on the Mac Mini.")
                }
            }
        } else if phase == "vod", !v.vodDone {
            // YouTube doesn't expose the proper adaptive-quality VOD formats the
            // instant a stream ends — right after, only the as-broadcast format is
            // listed, so grabbing the VOD immediately silently settles for a much
            // worse quality than what's available a few minutes later. Confirmed
            // 03-10-2026 with two Macs checking one second apart: one got the full
            // 2.77GiB avc1 video + audio, the other got a single 407MiB fallback —
            // pure timing luck, not a real difference in what was available. This
            // buffer only applies when we captured the live portion ourselves (so
            // we know exactly when it ended); if the live window was missed
            // entirely there's no such timestamp to wait from, so that case still
            // proceeds immediately as before.
            v.vodWaitingSince = v.vodWaitingSince ?? v.liveFinishedAt ?? Date()
            lastVodCheck[v.id] = lastVodCheck[v.id] ?? Date()
            if !acceptAvailableVod, let finishedAt = v.liveFinishedAt, Date().timeIntervalSince(finishedAt) < vodFormatSettleDelay {
                v.vodWaitReason = "Giving YouTube time to process higher-quality formats."
                writeBack(v, id: videoId)
                return
            }
            // The fixed delay above is a floor, not a guarantee — confirmed
            // 10-10-2026 with Tiësto: 4m43s had passed (more than the 3-minute
            // floor) and YouTube was still only offering itag 18 (360p,
            // combined fallback), settling for that instead of the 1080p
            // adaptive tracks that showed up a few minutes later. Checking the
            // real signal (do separate high-quality tracks exist yet?) instead
            // of just trusting a clock means this can wait longer when it
            // genuinely needs to, instead of guessing a bigger fixed number
            // that's still sometimes wrong.
            if !acceptAvailableVod, v.liveFinishedAt != nil, !heeftAdaptieveFormaten(meta) {
                v.vodWaitReason = "YouTube has published the VOD, but higher-quality formats are still processing."
                log("[\(v.label)] VOD is er, maar nog niet in volledige kwaliteit — nog even wachten.")
                writeBack(v, id: videoId)
                return
            }
            if v.vodNotified != true {
                notify(title: "VOD download started", message: "\(v.label) — downloading the VOD now.")
                v.vodNotified = true
            }
            if v.liveFilePath == nil { v.liveFilePath = liveRecordingPath(v) }
            let folder = downloadFolder(for: v, kind: .vod)
            v.status = .downloadingVod
            v.activeDownloadFolder = folder.path
            writeBack(v, id: videoId)
            let (ok, path, formatId, qualityLabel, qualityConfirmed) = await downloadVideo(url: v.url, label: v.label, tag: "VOD", isLive: false, videoId: v.id, quality: v.quality ?? .best, meta: meta, destination: folder)
            v.activeDownloadFolder = nil
            // Confirmed 10-10-2026 (Tiësto, Pinkpop 2004): heeftAdaptieveFormaten()
            // above checks whether the *format list* mentions high-quality tracks,
            // but that list can say yes before those tracks are actually fetchable
            // yet — yt-dlp then quietly falls back to the single-stream noodformaat
            // (itag 18) instead of erroring, so rc stayed 0 and this looked like a
            // clean success. A real merge of separate video+audio always shows up
            // as "id+id" (e.g. "137+251"); the noodformaat never has a "+". Caught
            // here instead, after the fact, since there's no reliable way to tell
            // in advance that a listed track won't actually be servable.
            //
            // The file is deleted rather than kept as a fallback: --no-overwrites
            // means a next attempt would otherwise just see it sitting there and
            // skip re-downloading forever, quietly keeping the noodformaat for
            // good instead of trying again.
            if ok, !acceptAvailableVod, v.liveFinishedAt != nil, let formatId, !formatId.contains("+") {
                log("[\(v.label)] ⚠️ VOD kwam binnen als noodformaat (\(formatId), geen losse hoge-kwaliteit-sporen) — weggegooid, probeer later opnieuw.")
                if let path { try? FileManager.default.removeItem(atPath: path) }
                v.status = .vodPending
                v.vodWaitReason = "The higher-quality tracks could not be downloaded yet."
                writeBack(v, id: videoId)
                return
            }
            v.vodDone = ok
            if let path { v.finalFilePath = path }
            v.status = ok ? .done : .vodPending
            v.vodWaitReason = ok ? nil : "The last VOD download attempt failed."
            if ok {
                v.interruptedDownload = nil
                v.qualityConfirmed = qualityConfirmed
                v.vodVersion = DownloadedVersion.from(
                    meta: meta, formatId: formatId, qualityLabel: qualityLabel,
                    expectedHeight: expectedMaxHeight(meta: meta, quality: v.quality ?? .best))
            }
            if ok {
                // "vod" is reachable two ways: after a successful LIVE capture (v.liveDone
                // true), or directly — e.g. the live window was missed entirely (a permission
                // block, the app being closed, or the stream simply ending before the first
                // check landed), in which case liveDone is still false here. Claiming "both
                // LIVE and VOD" in that second case is just wrong; said exactly that on
                // 26-09-2026 for a recording where the live capture never ran at all.
                // qualityLabel comes straight from yt-dlp's own format_note on the file
                // that actually landed (see qualityLabel(fromFormatNote:)) — not from
                // what quality was *requested* — so a Premium pick that silently fell
                // back to Best available is reflected honestly here, not overclaimed.
                let kwaliteit = (v.vodVersion?.summary).flatMap { $0.isEmpty ? nil : " [\($0)]" }
                    ?? qualityLabel.map { " [\($0)]" } ?? ""
                // The visible proof the user asked for (16-10-2026): not just "here's
                // the quality label", but an explicit check against the real ceiling
                // for this video, computed before the download even started (see
                // expectedMaxHeight). true/false only ever come from an actual
                // comparison; nil (nothing shown) means there was nothing real to
                // compare against, not a silent assumption either way.
                let bevestiging: String
                switch qualityConfirmed {
                case true: bevestiging = " ✅ confirmed best available"
                case false: bevestiging = " ⚠️ lower than what's actually available — check the log"
                case nil: bevestiging = ""
                }
                if v.liveDone {
                    notify(title: "Premiere captured!", message: "\(v.label) — both LIVE and VOD have been downloaded\(kwaliteit)\(bevestiging).")
                } else if v.liveFilePath != nil {
                    notify(title: "VOD downloaded", message: "\(v.label) — VOD saved\(kwaliteit)\(bevestiging). A partial LIVE recording was also retained.")
                } else {
                    notify(title: "VOD downloaded", message: "\(v.label) — VOD saved\(kwaliteit)\(bevestiging). The live broadcast wasn't "
                        + "captured separately (the live window was likely missed).")
                }
                writeBack(v, id: videoId)
                // Opt-in per video (see MonitoredVideo.downloadAltPremiumCodec) — best
                // effort, after the primary file already landed: never holds up or
                // affects the primary download's own success/notification above.
                if (v.quality ?? .best) == .premium, v.downloadAltPremiumCodec == true {
                    await downloadAlternatePremiumCodec(url: v.url, label: v.label, videoId: v.id, meta: meta, primaryFormatId: formatId, primaryQualityLabel: qualityLabel, primaryVideoPath: path)
                }
            } else {
                notifyFailureThrottled(videoId: v.id, title: "VOD download failed", message: "\(v.label) — check the log on the Mac Mini.")
            }
        } else if v.status != .downloadingLive && v.status != .downloadingVod {
            // Stay in .vodPending (not .waiting) if LIVE was already captured — desiredPhase
            // can briefly return nil right after a live capture (e.g. YouTube hasn't finished
            // processing the ended stream into a VOD yet), and resetting to .waiting here made
            // the row look like it hadn't started at all despite liveDone already being true.
            if v.liveDone || v.status == .vodPending || (v.interruptedDownload?.kind == .live && liveStatus == "post_live") {
                v.status = .vodPending
                v.vodWaitReason = "Waiting for YouTube to publish the VOD."
            } else {
                v.status = .waiting
            }
        }
        writeBack(v, id: videoId)
    }

    /// Sends a one-shot "is everything ready" push a day before and an hour before a
    /// premiere: yt-dlp's version, folder/Chrome access, and whether the link itself
    /// still resolves — the three things that, if broken, only get discovered *during*
    /// the live attempt otherwise, when there's no time left to fix them. Added
    /// 26-09-2026 after chasing exactly that kind of surprise (Chrome access silently
    /// broken, outdated yt-dlp) live, mid-premiere, more than once.
    private func sendReadinessCheck(for video: MonitoredVideo, milestone: String) async {
        var problems: [String] = []

        if let outdated = ytDlpOutdatedVersions {
            problems.append("yt-dlp is outdated (\(outdated.current) → \(outdated.latest)). Choose Update yt-dlp in Reprise.")
        }
        if permissionWarnings["download-folder"] != nil {
            problems.append("Can't write to the download folder — check Full Disk Access.")
        }
        if let browser = cookieBrowser, permissionWarnings["cookie-access"] != nil {
            problems.append("Can't read \(browser.displayName)'s cookies — login-gated premieres will fail.")
        } else if cookieBrowser == nil {
            problems.append("No supported browser (Chrome or Safari) found — login-gated premieres will fail.")
        }
        if let loginWarning = permissionWarnings["cookie-login"] {
            problems.append(loginWarning)
        }
        if let toolsWarning = permissionWarnings["external-tools"] {
            problems.append(toolsWarning)
        }
        if let diskWarning = permissionWarnings["disk-space"] {
            problems.append(diskWarning)
        }

        let linkResult = await fetchMeta(url: video.url)
        if linkResult.meta == nil {
            let detail = tail(linkResult.stderr)
            problems.append("Can't fetch video info (rc=\(linkResult.exitCode))\(detail.isEmpty ? "" : ": \(detail)")")
        } else if let availability = (linkResult.meta?["availability"] as? String)?.lowercased(),
                  ["private", "needs_auth", "premium_only"].contains(availability) {
            problems.append("Video availability is \"\(availability)\" — may not be downloadable.")
        }

        if problems.isEmpty {
            log("[\(video.label)] Pre-flight check (\(milestone)): all good — yt-dlp up to date, access OK, disk space OK, link OK.")
            notify(title: "\(video.label) — ready", message: "\(milestone): yt-dlp up to date, folder/Chrome access OK, disk space OK, link OK.")
        } else {
            let summary = problems.joined(separator: " · ")
            log("[\(video.label)] Pre-flight check (\(milestone)) found problems: \(summary)")
            notify(title: "\(video.label) — pre-flight check found a problem", message: "\(milestone): \(summary)")
        }
    }

    /// Fires sendReadinessCheck once per milestone per video, in a window that closes
    /// before the next milestone opens — so a late app launch doesn't fire a "1 day
    /// before" notice five minutes before showtime, and a stalled/cancelled premiere
    /// doesn't get an "1 hour before" notice days after the fact.
    private func checkReadinessMilestones(index: Int) {
        guard videos.indices.contains(index) else { return }
        let videoId = videos[index].id
        var v = videos[index]
        guard !v.liveDone, !v.vodDone else { return }

        let now = Date()
        let dayBefore = v.scheduledDate.addingTimeInterval(-86400)
        let hourBefore = v.scheduledDate.addingTimeInterval(-3600)

        let milestone: String
        if v.dayBeforeCheckNotified != true, now >= dayBefore, now < hourBefore {
            v.dayBeforeCheckNotified = true
            milestone = "1 day before"
        } else if v.hourBeforeCheckNotified != true, now >= hourBefore, now < v.scheduledDate.addingTimeInterval(900) {
            v.hourBeforeCheckNotified = true
            milestone = "1 hour before"
        } else {
            return
        }
        writeBack(v, id: videoId)
        let video = v
        Task { [weak self] in await self?.sendReadinessCheck(for: video, milestone: milestone) }
    }

    /// Reprise's own current version, read from the bundle — stamped from Resources/VERSION
    /// into Info.plist by install.sh at build time, not hardcoded here too (see that file
    /// for why: Info.plist alone had already drifted three releases stale once before).
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }


    private var maintenanceTask: Task<Void, Never>?
    private var scheduledVideoChecks: Set<UUID> = []

    private func tick() {
        guard !isUpdatingYtDlp else { return }
        if maintenanceTask == nil {
            maintenanceTask = Task { [weak self] in
                guard let self else { return }
                defer { self.maintenanceTask = nil }
                await self.checkYtDlpVersion()
                await self.checkCookieLogin()
                await self.checkChannels()
                self.checkDiskSpace()
                self.checkExternalTools()
            }
        }

        for id in videos.map(\.id) where !checkingNow.contains(id) {
            guard scheduledVideoChecks.insert(id).inserted else { continue }
            Task { [weak self] in
                guard let self else { return }
                defer { self.scheduledVideoChecks.remove(id) }
                await self.checkOneVideoTick(id: id)
            }
        }
    }

    private func checkOneVideoTick(id: UUID) async {
        guard let index = videos.firstIndex(where: { $0.id == id }) else { return }
        checkReadinessMilestones(index: index)
        await checkOneVideo(index: index)
    }

}

