# Reprise

<img src="Artwork/Reprise.png" width="96" alt="Reprise icon: a VHS cassette in a blue sleeve">

Reprise records YouTube premieres from the macOS menu bar and saves the replay
when YouTube makes it available.

**[Download Reprise for Mac](https://github.com/reelgroove-labs/reprise/releases/latest/download/Reprise.zip)** ·
[Release notes](https://github.com/reelgroove-labs/reprise/releases/latest)

Apple Silicon · macOS 14 or later · Requires yt-dlp and ffmpeg

![Reprise Scheduled view showing a live recording and two upcoming premieres with example data](Artwork/Scheduled.png)

## Install

1. Install yt-dlp and ffmpeg with [Homebrew](https://brew.sh/):

   ```sh
   brew install yt-dlp ffmpeg
   ```

2. Unzip `Reprise.zip` and move `Reprise.app` to **Applications**.
3. Open Reprise. The release is signed locally and has no Apple notarization.
   If macOS blocks the first launch, follow [Apple’s instructions for opening an
   app you trust](https://support.apple.com/en-us/102445).

Reprise checks at startup whether it can write to the download folder and find
the required tools. For premieres that require a YouTube login or Premium,
choose Chrome or Safari in Reprise and grant Reprise Full Disk Access so yt-dlp
can read your browser’s local login. Public videos can work without a login.

[Reprise updates](https://sparkle-project.org/) are checked and installed through
Sparkle.

## Use Reprise

- **Scheduled** shows active recordings first, followed by upcoming premieres.
  Add a YouTube link to track it. Reprise follows schedule changes and checks
  for interrupted recordings when it restarts.
- **Incoming** shows premieres from channels you follow. You can enable
  auto-scheduling per channel.
- **Recordings** shows completed downloads and the quality saved to disk.
  Reprise can wait for higher-quality replay formats and lets you download the
  available replay after that wait.
- **Notifications** appear on the Mac. Add [Pushover](https://pushover.net/)
  credentials in Settings for alerts on your phone. The pre-flight checks flag
  problems ahead of a premiere.
- **Start at login** is available in **Settings → General**.

## Privacy and files

Reprise has no account system or usage analytics. yt-dlp reads the browser login
on your Mac to access YouTube. Pushover is optional. GitHub hosts the releases
and update feed.

- Settings, tracking data and logs: `~/Library/Application Support/Reprise/`
- Recordings: `~/Downloads/Reprise/` by default, configurable in Settings

## Development

[Build, sign and release Reprise](DEVELOPMENT.md).

Reprise is a [ReelGroove Labs](https://github.com/reelgroove-labs) project alongside
[Sleeve](https://github.com/reelgroove-labs/sleeve).

[MIT License](LICENSE)
