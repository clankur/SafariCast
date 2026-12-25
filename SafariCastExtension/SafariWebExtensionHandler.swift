import Foundation
import Network
import SafariServices

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    private static let discoveryQueue = DispatchQueue(label: "com.ankur.safaricast.ext.discovery")

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        let action = message?["action"] as? String ?? "ping"

        if action == "discover_devices" {
            discoverCastDevices(timeout: 1.0) { devices, errorMsg in
                let response = NSExtensionItem()
                var payload: [String: Any] = ["ok": true, "devices": devices]
                if let errorMsg { payload["error"] = errorMsg }
                response.userInfo = [SFExtensionMessageKey: payload]
                context.completeRequest(returningItems: [response], completionHandler: nil)
            }
            return
        }

        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: ["ok": true, "app": "SafariCast"]]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    private func discoverCastDevices(
        timeout: TimeInterval,
        completion: @escaping ([[String: String]], String?) -> Void
    ) {
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_googlecast._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)

        var discovered: [String: [String: String]] = [:]
        var lastError: String?
        var completed = false

        let finish: () -> Void = {
            guard !completed else { return }
            completed = true
            browser.cancel()
            let sorted = discovered.values.sorted {
                ($0["name"] ?? "").localizedCaseInsensitiveCompare($1["name"] ?? "") == .orderedAscending
            }
            completion(sorted, lastError)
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
                discovered[id] = ["id": id, "name": name, "model": model]
            }
        }

        browser.start(queue: Self.discoveryQueue)
        Self.discoveryQueue.asyncAfter(deadline: .now() + timeout) {
            finish()
        }
    }
}
