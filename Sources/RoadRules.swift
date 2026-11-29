import CoreLocation
import SwiftUI
import UIKit

// MARK: - Zones piétonnes et zones de rencontre (OpenStreetMap)
//
// Code de la route belge : dans une zone piétonne, un engin de déplacement doit rouler à
// l'allure du pas ; dans une zone de rencontre, 20 km/h maximum. L'appli lit les rues autour
// de toi dans OpenStreetMap (service Overpass, gratuit) et annonce / applique la limite.

final class PedestrianZones: ObservableObject {
    static let shared = PedestrianZones()

    enum Kind: String { case pedestrian, living
        var label: String { self == .pedestrian ? "Zone piétonne" : "Zone de rencontre" }
    }
    struct Way { var kind: Kind; var points: [CLLocationCoordinate2D]; var closedArea: Bool }

    @AppStorage("pedZonesAnnounce") var announce = true
    @AppStorage("pedZonesLimit") var autoLimit = true
    @AppStorage("pedZonesPedestrianKmh") var pedestrianKmh = 10
    @Published private(set) var current: Kind?
    @Published private(set) var waysLoaded = 0

    private var ways: [Way] = []
    private var lastQuery: CLLocation?
    private var lastQueryDate = Date.distantPast
    private var loading = false
    private var exitCandidate: Date?

    func check(_ loc: CLLocation) {
        if (lastQuery.map { $0.distance(from: loc) > 300 } ?? true), Date().timeIntervalSince(lastQueryDate) > 45 { load(around: loc) }
        guard BLEManager.shared.state == .connected else { return }
        let kind = zone(at: loc.coordinate)
        if kind != current {
            if kind == nil {
                // Sortie confirmée après 5 s (évite les va-et-vient en bordure)
                if exitCandidate == nil { exitCandidate = Date(); return }
                guard Date().timeIntervalSince(exitCandidate!) > 5 else { return }
            }
            exitCandidate = nil
            enter(kind)
        } else {
            exitCandidate = nil
        }
    }

    private func enter(_ kind: Kind?) {
        current = kind
        let ble = BLEManager.shared
        switch kind {
        case .pedestrian:
            if announce { VoiceAnnouncer.shared.speak("Zone piétonne : allure du pas", urgent: true) }
            if autoLimit { ble.setZoneLimit(pedestrianKmh) }
        case .living:
            if announce { VoiceAnnouncer.shared.speak("Zone de rencontre : 20 kilomètres heure maximum", urgent: true) }
            if autoLimit { ble.setZoneLimit(20) }
        case nil:
            if announce { VoiceAnnouncer.shared.speak("Fin de zone") }
            ble.setZoneLimit(nil)
        }
    }

    func zone(at c: CLLocationCoordinate2D) -> Kind? {
        var found: Kind?
        for w in ways {
            let inside = w.closedArea ? Self.contains(w.points, c) : Self.distanceToLine(w.points, c) < 9
            if inside {
                if w.kind == .pedestrian { return .pedestrian }
                found = .living
            }
        }
        return found
    }

    private func load(around loc: CLLocation) {
        guard !loading else { return }
        loading = true
        lastQuery = loc
        lastQueryDate = Date()
        let la = loc.coordinate.latitude, lo = loc.coordinate.longitude
        let q = """
        [out:json][timeout:15];(way["highway"="pedestrian"](around:700,\(la),\(lo));way["area:highway"="pedestrian"](around:700,\(la),\(lo));way["highway"="living_street"](around:700,\(la),\(lo)););out geom tags;
        """
        var req = URLRequest(url: URL(string: "https://overpass-api.de/api/interpreter")!, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = ("data=" + (q.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")).data(using: .utf8)
        req.setValue("LynxDash/1.0 (gyrocare.be)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var list: [Way] = []
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let elements = obj["elements"] as? [[String: Any]] {
                for e in elements {
                    guard let tags = e["tags"] as? [String: String], let geom = e["geometry"] as? [[String: Double]] else { continue }
                    let pts = geom.compactMap { g in g["lat"].flatMap { la in g["lon"].map { CLLocationCoordinate2D(latitude: la, longitude: $0) } } }
                    guard pts.count >= 2 else { continue }
                    let kind: Kind = tags["highway"] == "living_street" ? .living : .pedestrian
                    let closed = pts.count > 3 && Self.dist(pts.first!, pts.last!) < 1 && (tags["area"] == "yes" || tags["area:highway"] != nil)
                    list.append(Way(kind: kind, points: pts, closedArea: closed))
                }
            }
            DispatchQueue.main.async {
                if !list.isEmpty || data != nil { self.ways = list; self.waysLoaded = list.count }
                self.loading = false
            }
        }.resume()
    }

    static func dist(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dy = (a.latitude - b.latitude) * 111_000
        let dx = (a.longitude - b.longitude) * 111_000 * cos(a.latitude * .pi / 180)
        return sqrt(dx * dx + dy * dy)
    }

    static func distanceToLine(_ pts: [CLLocationCoordinate2D], _ c: CLLocationCoordinate2D) -> Double {
        let k = cos(c.latitude * .pi / 180)
        func xy(_ p: CLLocationCoordinate2D) -> (Double, Double) { ((p.longitude - c.longitude) * 111_000 * k, (p.latitude - c.latitude) * 111_000) }
        var best = Double.infinity
        for i in 1..<pts.count {
            let (x1, y1) = xy(pts[i - 1]), (x2, y2) = xy(pts[i])
            let dx = x2 - x1, dy = y2 - y1
            let len = dx * dx + dy * dy
            let t = len > 0 ? max(0, min(1, -(x1 * dx + y1 * dy) / len)) : 0
            let px = x1 + t * dx, py = y1 + t * dy
            best = min(best, sqrt(px * px + py * py))
        }
        return best
    }

    static func contains(_ poly: [CLLocationCoordinate2D], _ c: CLLocationCoordinate2D) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[i], b = poly[j]
            if (a.latitude > c.latitude) != (b.latitude > c.latitude),
               c.longitude < (b.longitude - a.longitude) * (c.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude {
                inside.toggle()
            }
            j = i
        }
        return inside
    }
}

struct PedestrianZonesView: View {
    @ObservedObject private var z = PedestrianZones.shared

    var body: some View {
        List {
            Section {
                Toggle("Annoncer les zones", isOn: $z.announce)
                Toggle("Brider automatiquement dans les zones", isOn: $z.autoLimit)
                if z.autoLimit {
                    Stepper("Zone piétonne : \(z.pedestrianKmh) km/h", value: $z.pedestrianKmh, in: 6...15)
                    LabeledContent("Zone de rencontre", value: "20 km/h")
                }
                LabeledContent("Ici", value: z.current?.label ?? "hors zone")
                LabeledContent("Rues chargées autour", value: "\(z.waysLoaded)")
            } footer: {
                Text("Code de la route : zone piétonne = allure du pas, zone de rencontre = 20 km/h. La limite plus basse n'est envoyée à la roue que quand tu roules déjà assez lentement (jamais de freinage brutal) ; en sortant de la zone, la roue revient à 25 km/h. La roue peut refuser une limite sous son minimum. Données : OpenStreetMap.")
            }
        }
        .themedList()
        .navigationTitle("Zones piétonnes")
    }
}

// MARK: - Mode hiver (batterie froide)

final class WinterMode: ObservableObject {
    static let shared = WinterMode()

    @AppStorage("winterMode") var enabled = true
    @Published private(set) var active = false
    @Published private(set) var batteryTemp: Double?
    private var announced = false
    private var wheelID: String?

    /// Marge PWM supplémentaire (en points) appliquée aux alarmes tant que la batterie est froide.
    var extraMargin: Double { active ? 10 : 0 }

    func ingest(_ d: WheelData, manager: BLEManager) {
        guard enabled else { active = false; return }
        if wheelID != manager.currentWheelID { wheelID = manager.currentWheelID; announced = false }
        // Température batterie (BMS) si la roue l'envoie, sinon température extérieure
        var bms: [Double] = []
        for pack in d.bmsTemps ?? [] {
            for v in pack where v > -40 && v < 90 && v != 0 { bms.append(v) }
        }
        let ambient: Double? = RideWeather.shared.forecast?.temperature
        let t: Double? = bms.isEmpty ? ambient : bms.min()
        batteryTemp = t
        guard let temp = t else { return }
        if !active, temp < 5 {
            active = true
            if !announced {
                announced = true
                VoiceAnnouncer.shared.speak(String(format: "Batterie froide, %.0f degrés : moins de puissance disponible. Roule doucement les premières minutes.", temp), urgent: true)
                SafetyMonitor.shared.notify(title: "❄️ Mode hiver",
                                            body: String(format: "Batterie à %.0f °C : elle délivre moins de puissance et le risque de coupure augmente. Reste sous 20 km/h tant qu'elle n'a pas chauffé ; alarmes PWM avancées de 10 points.", temp))
            }
        } else if active, temp >= 10 {
            active = false
            VoiceAnnouncer.shared.speak("Batterie réchauffée, fin du mode hiver")
        }
    }
}

// MARK: - Alerte pluie en roulant (radar RainViewer)

final class RainAlert: ObservableObject {
    static let shared = RainAlert()
    @AppStorage("rainAlert") var enabled = true
    private var lastCheck = Date.distantPast
    private var lastAlert = Date.distantPast

    func tick() {
        guard enabled, Date().timeIntervalSince(lastCheck) > 600,
              let loc = TripRecorder.shared.lastLocation, abs(BLEManager.shared.data.speed) > 3 else { return }
        lastCheck = Date()
        Task { await check(loc.coordinate) }
    }

    private func check(_ c: CLLocationCoordinate2D) async {
        guard let url = URL(string: "https://api.rainviewer.com/public/weather-maps.json"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let host = obj["host"] as? String, let radar = obj["radar"] as? [String: Any] else { return }
        let past = ((radar["past"] as? [[String: Any]]) ?? []).suffix(1)
        let future = (radar["nowcast"] as? [[String: Any]]) ?? []
        func rainy(_ f: [String: Any]) async -> Bool? {
            guard let path = f["path"] as? String else { return nil }
            return await Self.rainAt(c, host: host, path: path)
        }
        guard let nowFrame = past.first, let now = await rainy(nowFrame) else { return }
        await MainActor.run { RainMode.shared.update(raining: now) }
        guard !now else { return }        // il pleut déjà : pas d'annonce
        for f in future {
            guard let t = f["time"] as? Double, let wet = await rainy(f), wet else { continue }
            let minutes = max(5, Int((t - Date().timeIntervalSince1970) / 60))
            await MainActor.run {
                guard Date().timeIntervalSince(self.lastAlert) > 3600 else { return }
                self.lastAlert = Date()
                VoiceAnnouncer.shared.speak("Pluie prévue dans \(minutes) minutes sur ta position", urgent: true)
                SafetyMonitor.shared.notify(title: "🌧️ Pluie dans ~\(minutes) min", body: "Le radar annonce de la pluie à ta position. Sol glissant : rentre maintenant ou abrite-toi.")
            }
            return
        }
    }

    /// Lit le pixel du radar à la position (tuile z=9, 256 px).
    static func rainAt(_ c: CLLocationCoordinate2D, host: String, path: String) async -> Bool? {
        let z = 9.0, n = pow(2, z)
        let x = (c.longitude + 180) / 360 * n
        let latRad = c.latitude * .pi / 180
        let y = (1 - log(tan(latRad) + 1 / cos(latRad)) / .pi) / 2 * n
        let tx = Int(x), ty = Int(y)
        let px = Int((x - Double(tx)) * 256), py = Int((y - Double(ty)) * 256)
        guard let url = URL(string: "\(host)\(path)/256/\(Int(z))/\(tx)/\(ty)/2/1_1.png"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let img = UIImage(data: data)?.cgImage else { return nil }
        // Zone de 7 × 7 px autour du point (≈ 2 km)
        guard let ctx = CGContext(data: nil, width: 7, height: 7, bitsPerComponent: 8, bytesPerRow: 28,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: -(px - 3), y: -(256 - py - 4), width: 256, height: 256))
        guard let buf = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var wet = 0
        for i in 0..<49 where buf[i * 4 + 3] > 40 { wet += 1 }
        return wet >= 6
    }
}
