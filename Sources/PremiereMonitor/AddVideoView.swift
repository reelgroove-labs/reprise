import SwiftUI

struct AddVideoView: View {
    @ObservedObject private var engine = MonitorEngine.shared

    /// When editing an existing premiere, its id (nil when adding a new one).
    private let editingId: UUID?
    /// When opened from an Upcoming/Discovered row's "Add" button, the id to remove
    /// from discoveredVideos once the add actually succeeds — not just when this
    /// dialog opens, so cancelling leaves it sitting in Upcoming for later, same as
    /// never having clicked Add at all.
    private let discoveredVideoId: String?
    private let isReplay: Bool

    @State private var url: String
    @State private var label: String
    @State private var scheduledDate: Date
    @State private var quality: VideoQuality
    @State private var downloadAltPremiumCodec: Bool

    @State private var isLookingUp: Bool = false
    @State private var lookupMessage: String?
    @State private var lookupSucceeded: Bool = false
    @State private var replayAvailable = false
    /// Real, per-video quality tiers from the last successful Look Up — nil until one
    /// runs, and nil again whenever it finds no format list yet (a premiere looked up
    /// before it airs). Drives the Quality picker directly when present instead of the
    /// generic always-offer-everything list, same as YouTube's own menu only ever
    /// shows tiers that genuinely exist for that exact video.
    @State private var availableQualities: [VideoQuality]?

    init(editing video: MonitoredVideo? = nil) {
        self.editingId = video?.id
        self.discoveredVideoId = nil
        self.isReplay = false
        _url = State(initialValue: video?.url ?? "")
        _label = State(initialValue: video?.label ?? "")
        _scheduledDate = State(initialValue: video?.scheduledDate ?? Date().addingTimeInterval(3600))
        _quality = State(initialValue: video?.quality ?? MonitorEngine.shared.settings.defaultQualityResolved)
        _downloadAltPremiumCodec = State(initialValue: video?.downloadAltPremiumCodec ?? false)
    }

    /// URL and title are already known from channel discovery; scheduled time isn't
    /// (the flat-playlist channel listing that found this video doesn't carry it) —
    /// fetched the same way a manual "Look Up" click would, automatically, the moment
    /// this view appears (see .task below), so the user doesn't have to click it
    /// themselves for something Reprise already had the means to fill in.
    init(discovered: DiscoveredVideo, replay: Bool = false) {
        self.editingId = nil
        self.discoveredVideoId = discovered.videoID
        self.isReplay = replay
        _url = State(initialValue: discovered.url)
        _label = State(initialValue: discovered.title)
        _scheduledDate = State(initialValue: discovered.scheduledDate ?? Date().addingTimeInterval(3600))
        _quality = State(initialValue: MonitorEngine.shared.settings.defaultQualityResolved)
        _downloadAltPremiumCodec = State(initialValue: false)
    }

    private var isEditing: Bool { editingId != nil }

    private var pickerQualities: [VideoQuality] {
        if let availableQualities { return availableQualities }
        var list: [VideoQuality] = []
        if engine.settings.youtubePremiumConfirmed == true { list.append(.premium) }
        list.append(contentsOf: VideoQuality.allCases.filter { $0 != .premium })
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isReplay ? "Download replay" : isEditing ? "Edit premiere" : "Add new premiere")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("YouTube URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("https://www.youtube.com/watch?v=...", text: $url)
                        .textFieldStyle(.roundedBorder)
                        .disabled(isReplay)
                        .onSubmit { Task { await lookupInfo() } }

                    Button {
                        Task { await lookupInfo() }
                    } label: {
                        if isLookingUp {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 16, height: 16)
                        } else {
                            Text("Look up")
                        }
                    }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || isLookingUp)
                }

                if let lookupMessage {
                    Text(lookupMessage)
                        .font(.caption)
                        .foregroundStyle(lookupSucceeded ? .green : .orange)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Label (optional)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("e.g. Band name - Concert", text: $label)
                    .textFieldStyle(.roundedBorder)
            }

            if !isReplay {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Scheduled time")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    DatePicker("", selection: $scheduledDate)
                        .datePickerStyle(.compact)
                        .labelsHidden()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Quality")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // YouTube-style quality menu, same label/position as YouTube's own
                // (verified 15-10-2026): "1080p Premium" above plain "1080p" — not a
                // standalone "Premium" entry. Whenever Look Up found a real format
                // list (the video's already live/published), this shows exactly the
                // tiers that genuinely exist for it — same as YouTube's own menu.
                // Before that lookup runs, or for a premiere looked up before it airs
                // (no format list exists yet at all), falls back to the generic list:
                // Premium only if ever confirmed elsewhere, every resolution cap
                // offered regardless, resolved for real at download time instead.
                Picker("", selection: $quality) {
                    ForEach(pickerQualities) { q in
                        Text(q.displayName).tag(q)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 180)
                .onChange(of: availableQualities) { _, new in
                    if let new, !new.contains(quality) { quality = .best }
                }

                if quality == .premium {
                    Text("Only downloads at this bitrate if YouTube offers it for this video — otherwise falls back to Best available.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 360, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    // Rare on purpose (see MonitoredVideo.downloadAltPremiumCodec): most
                    // videos don't have a second Premium codec at all, so this stays an
                    // opt-in per video rather than something every Premium download does.
                    Toggle("Also download the alternate Premium codec, if YouTube offers one", isOn: $downloadAltPremiumCodec)
                        .font(.caption)
                        .toggleStyle(.checkbox)
                    Text("Some videos have Premium in two different codecs (e.g. both VP9 and AV1). Downloads both as separate files when that's the case — otherwise does nothing extra.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 360, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    StatusItemController.shared?.closeAddWindowAndShowMain()
                }
                    .keyboardShortcut(.cancelAction)
                Button(isReplay ? "Download replay" : isEditing ? "Save" : "Add") {
                    let succeeded: Bool
                    if let editingId {
                        succeeded = engine.updateVideo(id: editingId, url: url, label: label, scheduledDate: scheduledDate, quality: quality, downloadAltPremiumCodec: downloadAltPremiumCodec)
                    } else {
                        succeeded = engine.addVideo(url: url, label: label, scheduledDate: scheduledDate, quality: quality, downloadAltPremiumCodec: downloadAltPremiumCodec)
                    }
                    if succeeded {
                        if let discoveredVideoId {
                            engine.dismissDiscovered(byId: discoveredVideoId)
                            if isReplay, let video = engine.videos.first(where: { $0.youtubeID == discoveredVideoId }) {
                                engine.checkNow(video)
                            }
                        }
                        StatusItemController.shared?.closeAddWindowAndShowMain()
                    } else {
                        lookupMessage = "This URL is already used by another premiere."
                        lookupSucceeded = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                // isLookingUp too, not just an empty URL: without it, clicking Add while
                // a lookup is still in flight (the manual button already guards against
                // this, but a Discovered row's automatic .task-triggered lookup has no
                // button to guard) saves whatever scheduledDate/quality were sitting
                // there before the real values came back. Found 16-10-2026 during a
                // review, not a real report.
                .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || isLookingUp || (isReplay && !replayAvailable))
            }
        }
        .padding(20)
        .frame(width: 400)
        // Catches a stale selection the .onChange above can't: editing a premiere
        // that was saved with .premium, then later turning off "I have YouTube
        // Premium" in Settings — pickerQualities' generic fallback no longer offers
        // .premium, but quality (loaded straight from the saved video) still holds
        // it, with no lookup ever running to trigger the onChange. Left alone, the
        // picker shows no visible selection at all. Found 16-10-2026 during a
        // review, not a real report.
        .onAppear {
            if !pickerQualities.contains(quality) { quality = .best }
        }
        .task {
            if discoveredVideoId != nil { await lookupInfo() }
        }
    }

    private func lookupInfo() async {
        isLookingUp = true
        lookupMessage = nil
        let result = await engine.lookupVideoInfo(url: url)
        isLookingUp = false
        availableQualities = result.availableQualities

        if let title = result.title, label.trimmingCharacters(in: .whitespaces).isEmpty {
            label = title
        }
        if isReplay {
            replayAvailable = result.replayAvailable
            if let date = result.scheduledDate { scheduledDate = min(date, Date()) }
            lookupMessage = replayAvailable ? "Replay is available."
                : ((result.title == nil ? result.errorMessage : nil) ?? "YouTube has not made this replay available.")
            lookupSucceeded = replayAvailable
            return
        }

        if let date = result.scheduledDate {
            scheduledDate = date
            lookupMessage = "Scheduled time filled in automatically."
            lookupSucceeded = true
        } else if result.isLiveNow {
            scheduledDate = Date()
            lookupMessage = "This video is already live!"
            lookupSucceeded = true
        } else {
            lookupMessage = result.errorMessage ?? "No scheduled time found — enter it manually."
            lookupSucceeded = false
        }
    }
}
