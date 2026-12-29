import Foundation
import Network
import SafariServices

private struct DiscoveredCastDevice {
    let id: String
    let name: String
    let model: String
    let supportsVideo: Bool
}

/// Discovers Google Cast / Chromecast devices on Wi-Fi via Bonjour for the Safari popup TV picker.
private final class ExtensionDiscoveryManager {
    static let shared = ExtensionDiscoveryManager()

    private let discoveryQueue = DispatchQueue(label: "com.ankur.safaricast.ext.discovery")
    private let lock = NSLock()
    private var cachedDevices: [String: DiscoveredCastDevice] = [:]

    private init() {}

    func discoverDevices(timeout: TimeInterval = 1.0, completion: @escaping ([DiscoveredCastDevice], String?) -> Void) {
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_googlecast._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)

        var found: [String: DiscoveredCastDevice] = [:]
        var lastError: String?
        var completed = false

        let finish: () -> Void = { [weak self] in
            guard !completed else { return }
            completed = true
            browser.cancel()
            guard let self else {
                completion([], lastError)
                return
            }
            self.lock.lock()
            for (k, v) in found { self.cachedDevices[k] = v }
            let list = (found.isEmpty ? Array(self.cachedDevices.values) : Array(found.values))
                .sorted {
                    if $0.supportsVideo != $1.supportsVideo { return $0.supportsVideo && !$1.supportsVideo }
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
            self.lock.unlock()
            completion(list, lastError)
        }

        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(let err):
                lastError = err.localizedDescription
                finish()
            case .waiting(let err):
                lastError = err.localizedDescription
            default:
                break
            }
        }

        browser.browseResultsChangedHandler = { results, _ in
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
                let name = txt["fn"] ?? serviceName
                let model = txt["md"] ?? "Google Cast"
                let supportsVideo: Bool
                if let caStr = txt["ca"], let ca = Int(caStr) {
                    supportsVideo = (ca & 0x01) != 0
                } else {
                    let lower = model.lowercased()
                    supportsVideo = !(lower.contains("mini") || lower.contains("audio") || lower.contains("speaker"))
                }
                found[id] = DiscoveredCastDevice(id: id, name: name, model: model, supportsVideo: supportsVideo)
            }
        }

        browser.start(queue: discoveryQueue)
        discoveryQueue.asyncAfter(deadline: .now() + timeout) {
            finish()
        }
    }
}

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        let action = message?["action"] as? String ?? "ping"

        let reply: ([String: Any]) -> Void = { payload in
            let response = NSExtensionItem()
            response.userInfo = [SFExtensionMessageKey: payload]
            context.completeRequest(returningItems: [response], completionHandler: nil)
        }

        switch action {
        case "discover_devices":
            ExtensionDiscoveryManager.shared.discoverDevices(timeout: 1.0) { devices, errorMsg in
                let videoOnly = devices.filter { $0.supportsVideo }
                let serialized: [[String: String]] = videoOnly.map {
                    ["id": $0.id, "name": $0.name, "model": $0.model]
                }
                var payload: [String: Any] = ["ok": true, "devices": serialized]
                if let errorMsg { payload["error"] = errorMsg }
                reply(payload)
            }

        default:
            reply(["ok": true, "app": "SafariCast"])
        }
    }
}
