import Foundation
import Network

/// Discovers Chromecast & Google TV receivers on the local Wi-Fi network via Bonjour (`_googlecast._tcp`).
@MainActor
final class CastDiscovery: ObservableObject {
    @Published private(set) var devices: [CastDevice] = []
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var statusMessage: String?

    /// Video-capable Cast receivers (Chromecasts, Google TVs, Android TVs, smart displays).
    var videoDevices: [CastDevice] {
        devices.filter { $0.supportsVideo }
    }

    /// Audio-only Cast speakers and speaker groups (Nest Audio, Nest Mini, Google Home, etc.).
    var speakerDevices: [CastDevice] {
        devices.filter { !$0.supportsVideo }
    }

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.ankur.safaricast.discovery")

    func startIfNeeded() {
        if browser == nil {
            start()
        }
    }

    func start() {
        stop()
        let params = NWParameters()
        // Chromecast uses standard Wi-Fi LAN mDNS, never Apple Peer-to-Peer AWDL;
        // keeping includePeerToPeer false avoids continuous AWDL radio channel-hopping.
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_googlecast._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)
        self.browser = browser
        self.isScanning = true
        self.statusMessage = nil

        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isScanning = true
                    self.statusMessage = nil
                case .failed(let error):
                    self.isScanning = false
                    self.statusMessage = "Local network discovery failed: \(error.localizedDescription)"
                case .waiting(let error):
                    self.statusMessage = "Waiting for local network permission (\(error.localizedDescription))"
                case .cancelled:
                    self.isScanning = false
                default:
                    break
                }
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var found: [CastDevice] = []
            for result in results {
                let txt: [String: String]
                if case .bonjour(let record) = result.metadata {
                    txt = record.dictionary
                } else {
                    txt = [:]
                }

                let serviceName: String
                if case .service(let name, _, _, _) = result.endpoint {
                    serviceName = name
                } else {
                    serviceName = "Chromecast"
                }

                let id = txt["id"] ?? serviceName
                let friendlyName = txt["fn"] ?? serviceName
                let model = txt["md"] ?? "Google Cast"
                let supportsVideo: Bool
                if let caStr = txt["ca"], let ca = Int(caStr) {
                    // Cast protocol capability bit 0 (0x01) = VIDEO_OUT
                    supportsVideo = (ca & 0x01) != 0
                } else {
                    let lower = model.lowercased()
                    supportsVideo = !(lower.contains("mini") || lower.contains("audio") || lower.contains("speaker"))
                }

                found.append(CastDevice(id: id, name: friendlyName, model: model, endpoint: result.endpoint, supportsVideo: supportsVideo))
            }
            // Prefer video-capable TVs/displays ahead of audio-only speakers, then alphabetically
            found.sort {
                if $0.supportsVideo != $1.supportsVideo { return $0.supportsVideo && !$1.supportsVideo }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            Task { @MainActor in
                self?.devices = found
            }
        }

        browser.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isScanning = false
    }
}
