import Foundation
import Network

/// MACs guardadas para una TV: la escrita a mano (puede haber varias separadas por coma) y la aprendida sola.
func wolMACs(_ host: String) -> [String] {
    let d = UserDefaults.standard
    let raw = (d.string(forKey: "mac.\(host)") ?? "") + "," + (d.string(forKey: "macauto.\(host)") ?? "")
    var out: [String] = []
    for p in raw.split(whereSeparator: { ",; \n".contains($0) }) {
        let s = String(p)
        if s.filter({ $0.isHexDigit }).count == 12, !out.contains(where: { $0.lowercased() == s.lowercased() }) { out.append(s) }
    }
    return out
}

/// Envía un datagrama UDP con un socket BSD (SO_BROADCAST activo). Devuelve nil si salió bien o el motivo del fallo.
/// Antes el resultado se ignoraba y el log decía "paquete enviado" aunque iOS lo hubiera rechazado.
private func udpSend(_ packet: Data, to ip: String, port: UInt16) -> String? {
    let s = socket(AF_INET, SOCK_DGRAM, 0)
    guard s >= 0 else { return "socket() errno \(errno)" }
    defer { close(s) }
    var on: Int32 = 1
    setsockopt(s, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return "IP invalida" }
    let n = packet.withUnsafeBytes { raw -> Int in
        withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(s, raw.baseAddress, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
    if n == packet.count { return nil }
    let e = errno
    return "sendto errno \(e) \(String(cString: strerror(e)))"
}

/// Wake-on-LAN: paquete mágico UDP (6×FF + 16×MAC). Se envía a TODAS las MAC conocidas (Wi-Fi y Ethernet son distintas),
/// por broadcast general, broadcast de la subred y directo a la IP de la TV; dos rondas.
/// Cada envío registra su resultado real en el log (OK o el error de iOS).
func sendWoL(macs: [String], ip: String) async {
    var targets = ["255.255.255.255", ip]
    let p = ip.split(separator: ".")
    if p.count == 4 { targets.insert("\(p[0]).\(p[1]).\(p[2]).255", at: 1) }
    for round in 0..<2 {
        for mac in macs {
            let hex = mac.filter { $0.isHexDigit }
            guard hex.count == 12 else { continue }
            var bytes: [UInt8] = []
            var i = hex.startIndex
            while i < hex.endIndex {
                let n = hex.index(i, offsetBy: 2)
                bytes.append(UInt8(hex[i..<n], radix: 16) ?? 0); i = n
            }
            let packet = Data([UInt8](repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in bytes })
            for t in targets {
                for port: UInt16 in [9, 7] {
                    let err = udpSend(packet, to: t, port: port)
                    rlog("WOL", "ronda \(round + 1) MAC ..\(mac.suffix(5)) -> \(t):\(port) \(err ?? "OK")")
                }
            }
        }
        if round == 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
    }
}

private let macTries = Locked<[String: Int]>([:])

private func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return nil }
    return String(s[r1.upperBound..<r2.lowerBound])
}

/// Aprende la MAC de la TV mientras está encendida (la TV la informa por su API local) y la guarda para Wake-on-LAN.
func learnMAC(_ tv: TV) async {
    let key = "macauto.\(tv.host)"
    if let m = UserDefaults.standard.string(forKey: key), !m.isEmpty { return }
    let n = macTries.modify { d -> Int in d[tv.host, default: 0] += 1; return d[tv.host] ?? 0 }
    guard n <= 3 else { return }
    var mac: String?
    switch tv.brand {
    case .androidTV, .philips:      // Chromecast integrado (Google TV / Android TV / Philips)
        if let r = try? await httpFull("GET", "http://\(tv.host):8008/setup/eureka_info?options=detail"),
           let j = try? JSONSerialization.jsonObject(with: Data(r.1.utf8)) as? [String: Any] { mac = j["mac_address"] as? String }
    case .samsung:
        if let r = try? await httpFull("GET", "http://\(tv.host):8001/api/v2/"),
           let j = try? JSONSerialization.jsonObject(with: Data(r.1.utf8)) as? [String: Any],
           let d = j["device"] as? [String: Any] { mac = d["wifiMac"] as? String }
    case .roku:
        if let r = try? await httpFull("GET", "http://\(tv.host):8060/query/device-info") {
            mac = between(r.1, "<wifi-mac>", "</wifi-mac>") ?? between(r.1, "<ethernet-mac>", "</ethernet-mac>")
        }
    default: break
    }
    if let m = mac, m.filter({ $0.isHexDigit }).count == 12 {
        UserDefaults.standard.set(m, forKey: key)
        rlog("WOL", "MAC aprendida automáticamente")
    } else {
        rlog("WOL", "no pude leer la MAC de la TV (intento \(n))")
    }
}
