import AVKit
@preconcurrency import GroupActivities
import SwiftUI
import UIKit

extension WatchTogetherActivity: Identifiable {
    var id: String { streamId }
}

/// Embedded YouTube-style `AVPlayerViewController` supporting native Full Screen,
/// Picture-in-Picture, AirPlay, subtitles, and audio track selection.
struct EmbeddedAVPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.updatesNowPlayingInfoCenter = true
        vc.exitsFullScreenWhenPlaybackEnds = false
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}

/// Native Apple SharePlay invitation sheet (FaceTime / Messages / AirDrop) used when
/// starting SharePlay outside an already-active FaceTime call.
struct GroupActivitySharingSheet: UIViewControllerRepresentable {
    let activity: WatchTogetherActivity

    func makeUIViewController(context: Context) -> UIViewController {
        do {
            return try GroupActivitySharingController(activity)
        } catch {
            let alert = UIAlertController(
                title: "SharePlay Unavailable",
                message: "Start a FaceTime call or Messages group first, or make sure SharePlay is enabled in Settings → FaceTime.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            return alert
        }
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
