import AVFoundation
import MediaPlayer
import UIKit

/// Keeps the app alive in the background while proxying video to Chromecast,
/// and surfaces native Play/Pause/Scrub/±15s controls on the iOS Lock Screen & Control Center.
final class BackgroundKeepAlive {
    private var audioPlayer: AVAudioPlayer?
    private var isActive = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private var cachedArtworkURL: String?
    private var cachedArtwork: MPMediaItemArtwork?

    private struct PublishedNowPlaying {
        let title: String
        let subtitle: String
        let duration: Double
        let isPlaying: Bool
        let hasArtwork: Bool
        let baseTime: Double
        let publishedAt: Date
    }
    private var lastPublished: PublishedNowPlaying?

    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onSkipForward: ((Double) -> Void)?
    var onSkipBackward: ((Double) -> Void)?
    var onSeek: ((Double) -> Void)?
    var onLog: ((String) -> Void)?

    private var commandsConfigured = false

    deinit {
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = mediaResetObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func start(title: String, subtitle: String, duration: Double, currentTime: Double, isPlaying: Bool, artworkURL: String? = nil) {
        configureRemoteCommandsIfNeeded()
        observeInterruptionsIfNeeded()
        if !isActive {
            do {
                let session = AVAudioSession.sharedInstance()
                // Do NOT set .mixWithOthers — iOS disables Lock Screen & Control Center Now Playing controls when .mixWithOthers is active!
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                try session.setActive(true)
                let wav = Self.makeSilentWAV(seconds: 30)
                let player = try AVAudioPlayer(data: wav)
                player.numberOfLoops = -1
                // Non-zero gain on all-zero PCM samples stays 100% digitally silent while ensuring iOS treats the session as active Now Playing
                player.volume = 0.01
                player.prepareToPlay()
                player.play()
                self.audioPlayer = player
                self.isActive = true
                DispatchQueue.main.async {
                    UIApplication.shared.beginReceivingRemoteControlEvents()
                }
            } catch {
                // Non-fatal: casting still works in foreground
            }
        } else if audioPlayer?.isPlaying == false {
            try? AVAudioSession.sharedInstance().setActive(true)
            audioPlayer?.play()
        }
        loadArtworkIfNeeded(urlString: artworkURL)
        updateNowPlaying(title: title, subtitle: subtitle, duration: duration, currentTime: currentTime, isPlaying: isPlaying, force: true)
    }

    private func loadArtworkIfNeeded(urlString: String?) {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else {
            cachedArtworkURL = nil
            cachedArtwork = nil
            return
        }
        if cachedArtworkURL == urlString && cachedArtwork != nil { return }
        cachedArtworkURL = urlString
        cachedArtwork = nil
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self, let data, let image = UIImage(data: data) else { return }
            let art = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            DispatchQueue.main.async {
                guard self.cachedArtworkURL == urlString else { return }
                self.cachedArtwork = art
                let center = MPNowPlayingInfoCenter.default()
                if var existing = center.nowPlayingInfo {
                    existing[MPMediaItemPropertyArtwork] = art
                    center.nowPlayingInfo = existing
                }
            }
        }.resume()
    }

    func updateNowPlaying(title: String, subtitle: String, duration: Double, currentTime: Double, isPlaying: Bool, force: Bool = false) {
        let clampedTime = duration > 0 ? min(duration, max(0, currentTime)) : max(0, currentTime)
        let hasArtwork = (cachedArtwork != nil)
        let now = Date()

        // iOS extrapolates Lock Screen elapsed time automatically via PlaybackRate;
        // skip redundant MPNowPlayingInfoCenter XPC writes unless metadata/state changed or time drifted >3s.
        if !force, let prev = lastPublished,
           prev.title == title,
           prev.subtitle == subtitle,
           abs(prev.duration - duration) < 1.0,
           prev.isPlaying == isPlaying,
           prev.hasArtwork == hasArtwork {
            let expectedTime = prev.isPlaying ? prev.baseTime + now.timeIntervalSince(prev.publishedAt) : prev.baseTime
            if abs(clampedTime - expectedTime) < 3.0 {
                return
            }
        }

        lastPublished = PublishedNowPlaying(
            title: title,
            subtitle: subtitle,
            duration: duration,
            isPlaying: isPlaying,
            hasArtwork: hasArtwork,
            baseTime: clampedTime,
            publishedAt: now
        )

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: subtitle,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: clampedTime,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyIsLiveStream: duration <= 0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let art = cachedArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    func stop() {
        audioPlayer?.stop()
        audioPlayer = nil
        isActive = false
        lastPublished = nil
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        DispatchQueue.main.async {
            UIApplication.shared.endReceivingRemoteControlEvents()
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    func ensureRunning() {
        guard isActive else { return }
        if audioPlayer == nil || audioPlayer?.isPlaying == false {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                try session.setActive(true)
                if audioPlayer == nil {
                    let wav = Self.makeSilentWAV(seconds: 30)
                    let player = try AVAudioPlayer(data: wav)
                    player.numberOfLoops = -1
                    player.volume = 0.01
                    player.prepareToPlay()
                    self.audioPlayer = player
                }
                audioPlayer?.play()
                onLog?("[KeepAlive] Resumed silent background audio")
            } catch {
                // Another app may temporarily hold exclusive audio; we'll retry on next tick
            }
        }
    }

    private func observeInterruptionsIfNeeded() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, self.isActive else { return }
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            if type == .began {
                self.onLog?("[KeepAlive] Audio interrupted")
            } else if type == .ended {
                self.ensureRunning()
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isActive else { return }
            // AirPods/Bluetooth disconnect pauses AVAudioPlayer automatically on iOS; resume immediately so proxy stays awake!
            self.ensureRunning()
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.audioPlayer = nil
            self.onLog?("[KeepAlive] Media services reset -> restarting")
            self.ensureRunning()
        }
    }

    private func configureRemoteCommandsIfNeeded() {
        guard !commandsConfigured else { return }
        commandsConfigured = true
        let cc = MPRemoteCommandCenter.shared()

        // Disable next/previous track so iOS displays the ±15s skip buttons on Lock Screen & Control Center
        cc.nextTrackCommand.isEnabled = false
        cc.previousTrackCommand.isEnabled = false
        cc.seekForwardCommand.isEnabled = false
        cc.seekBackwardCommand.isEnabled = false

        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            self?.onPlay?()
            return .success
        }

        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            self?.onPause?()
            return .success
        }

        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.onTogglePlayPause?()
            return .success
        }

        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [15]
        cc.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            self?.onSkipForward?(interval)
            return .success
        }

        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [15]
        cc.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            self?.onSkipBackward?(interval)
            return .success
        }

        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let pos = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            self?.onSeek?(pos)
            return .success
        }
    }

    /// Builds a valid 8kHz 16-bit mono silent PCM WAV in memory.
    private static func makeSilentWAV(seconds: Int) -> Data {
        let sampleRate: UInt32 = 8000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = sampleRate * UInt32(seconds) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let chunkSize = 36 + dataSize
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(littleEndian: chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(littleEndian: UInt32(16))
        data.append(littleEndian: UInt16(1)) // PCM
        data.append(littleEndian: numChannels)
        data.append(littleEndian: sampleRate)
        data.append(littleEndian: byteRate)
        data.append(littleEndian: blockAlign)
        data.append(littleEndian: bitsPerSample)
        data.append(contentsOf: "data".utf8)
        data.append(littleEndian: dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
