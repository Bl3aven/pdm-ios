import Foundation
import UIKit
import UserNotifications
import Darwin

struct PdmMessage: Codable {
    var type: String
    var target_id: String? = nil
    var token: String? = nil
    var task_id: String? = nil
    var cmd: String? = nil
    var timeout_s: Int? = nil
    var stdout: String? = nil
    var stderr: String? = nil
    var exit_code: Int? = nil
    var err: String? = nil
}

final class PdmClient: NSObject, ObservableObject {
    @Published var status: String = "Démarrage…"
    @Published var isConnected: Bool = false
    @Published var logText: String = ""

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pingTimer: Timer?
    private var logBuf: [String] = []

    private let helpText = """
    PDM Agent iOS — pas de shell (bac à sable iOS), commandes internes :
      __ping            test de liaison (répond pong)
      __info            identité de l'appareil, batterie, stockage, réseau
      __battery         niveau/état de la batterie
      __clipboard [txt] lire ou écrire le presse-papiers
      __open <url>      ouvrir une URL
      __notify <texte>  notification locale
      __screenshot      capture de l'écran de l'app (PNG base64)
      __foreground      état de l'app (active/background)
      __log             journal de l'agent (60 dernières lignes)
      __time            date/heure de l'appareil
      __help            cette aide

    """

    func start() {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
            UIDevice.current.isBatteryMonitoringEnabled = true
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            self.log("PDM Agent iOS — cible \(Defaults.target)")
            self.connect()
        }
    }

    private func connect() {
        if task != nil { return }
        guard let url = URL(string: Defaults.server) else {
            status = "URL invalide"
            return
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        let s = URLSession(configuration: cfg)
        session = s
        let t = s.webSocketTask(with: url)
        task = t
        t.resume()
        status = "Connexion…"
        isConnected = false
        send(PdmMessage(type: "hello", target_id: Defaults.target, token: Defaults.token))
        receiveLoop()
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.task?.sendPing(pongReceiveHandler: { err in
                if let err = err {
                    DispatchQueue.main.async { self?.log("ping: \(err.localizedDescription)") }
                }
            })
        }
    }

    private func send(_ m: PdmMessage) {
        guard let t = task else { return }
        guard let data = try? JSONEncoder().encode(m), let s = String(data: data, encoding: .utf8) else { return }
        t.send(.string(s)) { [weak self] err in
            if let err = err {
                DispatchQueue.main.async { self?.log("envoi: \(err.localizedDescription)") }
            }
        }
    }

    private func receiveLoop() {
        guard let t = task else { return }
        t.receive { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .failure(let e):
                DispatchQueue.main.async { self.dropped(e.localizedDescription) }
            case .success(let msg):
                var text: String? = nil
                switch msg {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8)
                @unknown default: text = nil
                }
                if let text = text {
                    DispatchQueue.main.async { self.handle(text) }
                }
                self.receiveLoop()
            }
        }
    }

    private func dropped(_ why: String) {
        log("déconnecté (\(why)) — reconnexion dans 3 s")
        isConnected = false
        status = "Reconnexion…"
        pingTimer?.invalidate()
        pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        task = nil
        session = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.connect()
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let m = try? JSONDecoder().decode(PdmMessage.self, from: data) else {
            log("reçu (non JSON): \(text)")
            return
        }
        switch m.type {
        case "hello_ack":
            isConnected = true
            status = "Connecté — cible \(Defaults.target)"
            log("connecté (hello_ack)")
        case "ping":
            send(PdmMessage(type: "pong"))
        case "task":
            let cmd = m.cmd ?? ""
            let id = m.task_id ?? ""
            log("$ \(cmd)")
            let r = execute(cmd)
            if !r.0.isEmpty { log(r.0.trimmingCharacters(in: .newlines)) }
            if !r.1.isEmpty { log("ERR: " + r.1.trimmingCharacters(in: .newlines)) }
            send(PdmMessage(type: "result", task_id: id, stdout: r.0, stderr: r.1, exit_code: r.2))
        case "error":
            log("serveur: \(m.err ?? "erreur")")
        default:
            log("type ignoré: \(m.type)")
        }
    }

    private func execute(_ raw: String) -> (String, String, Int) {
        let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = cmd
        var arg = ""
        if let r = cmd.range(of: " ") {
            name = String(cmd[cmd.startIndex..<r.lowerBound])
            arg = String(cmd[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        switch name {
        case "__ping":
            return ("pong\n", "", 0)
        case "__help":
            return (helpText, "", 0)
        case "__info":
            return (deviceInfo(), "", 0)
        case "__battery":
            let d = UIDevice.current
            let lvl = d.batteryLevel < 0 ? "inconnu" : String(format: "%.0f%%", d.batteryLevel * 100)
            return ("battery=\(lvl) state=\(batteryState()) charging=\(d.isBatteryMonitoringEnabled)\n", "", 0)
        case "__clipboard":
            if arg.isEmpty {
                return ((UIPasteboard.general.string ?? "") + "\n", "", 0)
            }
            UIPasteboard.general.string = arg
            return ("ok\n", "", 0)
        case "__open":
            guard let u = URL(string: arg), !arg.isEmpty else { return ("", "url invalide\n", 1) }
            UIApplication.shared.open(u, options: [:], completionHandler: nil)
            return ("ok\n", "", 0)
        case "__notify":
            let c = UNMutableNotificationContent()
            c.title = "PDM"
            c.body = arg
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
            return ("ok\n", "", 0)
        case "__screenshot":
            guard let b64 = screenshotBase64() else { return ("", "capture indisponible\n", 1) }
            return (b64 + "\n", "", 0)
        case "__foreground":
            let st = UIApplication.shared.applicationState == .active ? "active" : "background"
            return (st + "\n", "", 0)
        case "__log":
            return (logBuf.suffix(60).joined(separator: "\n") + "\n", "", 0)
        case "__time":
            let f = ISO8601DateFormatter()
            return (f.string(from: Date()) + "\n", "", 0)
        default:
            return ("", "iOS: pas de shell (bac à sable). Commandes internes: __help\n", 1)
        }
    }

    private func batteryState() -> String {
        switch UIDevice.current.batteryState {
        case .charging: return "charging"
        case .full: return "full"
        case .unplugged: return "unplugged"
        default: return "unknown"
        }
    }

    private func deviceInfo() -> String {
        let d = UIDevice.current
        var lines: [String] = []
        lines.append("target: \(Defaults.target)")
        lines.append("name: \(d.name)")
        lines.append("model: \(d.model) (\(machineModel()))")
        lines.append("system: \(d.systemName) \(d.systemVersion)")
        lines.append("idiom: \(d.userInterfaceIdiom == .pad ? "iPad" : "iPhone")")
        lines.append("locale: \(Locale.current.identifier)")
        lines.append("timezone: \(TimeZone.current.identifier)")
        lines.append("time: \(ISO8601DateFormatter().string(from: Date()))")
        let lvl = d.batteryLevel < 0 ? "inconnu" : String(format: "%.0f%%", d.batteryLevel * 100)
        lines.append("battery: \(lvl) (\(batteryState()))")
        let b = UIScreen.main.bounds
        lines.append(String(format: "screen: %.0fx%.0f @%.1fx", b.width, b.height, UIScreen.main.scale))
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()) {
            let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            let total = (attrs[.systemSize] as? NSNumber)?.int64Value ?? 0
            lines.append(String(format: "storage: libre %.1f Go / total %.1f Go", Double(free) / 1_073_741_824, Double(total) / 1_073_741_824))
        }
        let ips = ipAddresses()
        lines.append("network: \(ips.isEmpty ? "aucune IPv4" : ips.joined(separator: " "))")
        return lines.joined(separator: "\n") + "\n"
    }

    private func machineModel() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    private func ipAddresses() -> [String] {
        var out: [String] = []
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return out }
        defer { freeifaddrs(addrs) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let ifa = p.pointee
            if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.ifa_name)
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    out.append("\(name)=\(String(cString: host))")
                }
            }
            cur = ifa.ifa_next
        }
        return out
    }

    private func screenshotBase64() -> String? {
        let wins = UIApplication.shared.windows.filter { $0.isKeyWindow }
        guard let w = wins.first else { return nil }
        let size = w.bounds.size
        if size.width <= 0 || size.height <= 0 { return nil }
        UIGraphicsBeginImageContextWithOptions(size, false, UIScreen.main.scale)
        defer { UIGraphicsEndImageContext() }
        w.layer.render(in: UIGraphicsGetCurrentContext()!)
        guard let img = UIGraphicsGetImageFromCurrentImageContext(), let png = img.pngData() else { return nil }
        return png.base64EncodedString()
    }
    private func log(_ s: String) {
        let stamp = String(format: "%.0f", Date().timeIntervalSince1970)
        logBuf.append("[\(stamp)] \(s)")
        if logBuf.count > 300 { logBuf.removeFirst(logBuf.count - 300) }
        logText = logBuf.joined(separator: "\n")
    }
}
