import CoreLocation
import CoreMotion
import MapKit
import SwiftUI

// MARK: - Carte partagée des dangers (nids-de-poule, travaux, sol glissant)
//
// Un danger est signalé automatiquement (gros choc détecté par l'iPhone en roulant) ou à la main
// (bouton, Siri, montre). Il est publié en message MQTT retenu, chiffré avec le code du club
// (ou le canal commun de l'appli sans club). En approchant d'un danger connu : annonce vocale.

struct Hazard: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case impact, manual }
    var id: String
    var kind: Kind
    var lat: Double
    var lon: Double
    var date: Double
    var by: String

    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var label: String { kind == .impact ? "Choc détecté (nid-de-poule ?)" : "Danger signalé" }
}

final class HazardReporter: ObservableObject {
    static let shared = HazardReporter()

    @AppStorage("hazardAuto") var autoDetect = true
    @Published private(set) var hazards: [Hazard] = []
    @Published private(set) var loading = false

    private let motion = CMMotionManager()
    private var lastImpact = Date.distantPast
    private var lastWarned: [String: Date] = [:]
    private var lastFetch = Date.distantPast
    private var fetcher: MQTTFetcher?
    private static let lifetime: TimeInterval = 21 * 86400
    private static let commonCode = "lynxdash-communaute-be"

    private var code: String {
        let c = Leaderboard.shared.code.trimmingCharacters(in: .whitespaces).lowercased()
        return "hazard:" + (c.isEmpty ? Self.commonCode : c)
    }
    private var base: String { "lynxdash/hazard/\(LiveCrypto.channel(for: code))" }

    private var cacheURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dangers.json")
    }

    func start() {
        if let data = try? Data(contentsOf: cacheURL), let list = try? JSONDecoder().decode([Hazard].self, from: data) {
            hazards = list.filter { Date().timeIntervalSince1970 - $0.date < Self.lifetime }
        }
        guard motion.isAccelerometerAvailable else { return }
        motion.accelerometerUpdateInterval = 1.0 / 50
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let a = data?.acceleration else { return }
            let g = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
            self.checkImpact(g)
            SurfaceMap.shared.accel(g)
        }
    }

    /// Choc > 3,5 g en roulant à plus de 10 km/h (téléphone en poche / sur le guidon).
    private func checkImpact(_ g: Double) {
        guard autoDetect, g > 3.5 else { return }
        let ble = BLEManager.shared
        guard ble.state == .connected, abs(ble.data.speed) > 10,
              Date().timeIntervalSince(lastImpact) > 20 else { return }
        lastImpact = Date()
        // Pas de chute : la roue roule encore 2 s après
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard abs(BLEManager.shared.data.speed) > 5 else { return }
            _ = self?.report(kind: .impact)
        }
    }

    @discardableResult
    func report(kind: Hazard.Kind) -> Bool {
        guard let loc = TripRecorder.shared.lastLocation, Date().timeIntervalSince(loc.timestamp) < 30 else { return false }
        // Un seul point par endroit (30 m)
        if hazards.contains(where: { CLLocation(latitude: $0.lat, longitude: $0.lon).distance(from: loc) < 30 && $0.kind == kind }) {
            return true
        }
        let h = Hazard(id: UUID().uuidString.prefix(10).lowercased(), kind: kind,
                       lat: (loc.coordinate.latitude * 1e5).rounded() / 1e5,
                       lon: (loc.coordinate.longitude * 1e5).rounded() / 1e5,
                       date: Date().timeIntervalSince1970, by: Leaderboard.shared.memberID)
        hazards.append(h)
        save()
        if kind == .manual { VoiceAnnouncer.shared.speak("Danger signalé", urgent: true) }
        if let json = try? JSONEncoder().encode(h), let sealed = LiveCrypto.seal(json, code: code) {
            MQTTPublisher.shared.publish(topic: "\(base)/\(h.id)", payload: Data(sealed.utf8), retain: true) { _ in }
        }
        return true
    }

    func remove(_ h: Hazard) {
        hazards.removeAll { $0.id == h.id }
        save()
        // Message retenu vide = suppression côté serveur (seulement les miens)
        if h.by == Leaderboard.shared.memberID {
            MQTTPublisher.shared.publish(topic: "\(base)/\(h.id)", payload: Data(), retain: true) { _ in }
        }
    }

    func refresh() {
        guard fetcher == nil else { return }
        loading = true
        lastFetch = Date()
        let f = MQTTFetcher()
        fetcher = f
        let key = code
        f.fetch(filter: "\(base)/#") { [weak self] results, _ in
            guard let self else { return }
            self.loading = false
            self.fetcher = nil
            var byID = Dictionary(self.hazards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for (_, payload) in results {
                guard let text = String(data: payload, encoding: .utf8),
                      let clear = Leaderboard.decrypt(text, code: key),
                      let h = try? JSONDecoder().decode(Hazard.self, from: clear) else { continue }
                byID[h.id] = h
            }
            let now = Date().timeIntervalSince1970
            self.hazards = byID.values.filter { now - $0.date < Self.lifetime }.sorted { $0.date > $1.date }
            self.save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hazards) { try? data.write(to: cacheURL, options: .atomic) }
    }

    /// Appelé avec la télémétrie : prévient à l'approche d'un danger (dans le sens de la marche).
    func ingest(_ d: WheelData) {
        if Date().timeIntervalSince(lastFetch) > 1800 { refresh() }
        guard abs(d.speed) > 8, let loc = TripRecorder.shared.lastLocation, loc.course >= 0 else { return }
        for h in hazards {
            let target = CLLocation(latitude: h.lat, longitude: h.lon)
            let dist = loc.distance(from: target)
            guard dist < 80, dist > 10 else { continue }
            let bearing = Self.bearing(from: loc.coordinate, to: h.coordinate)
            var diff = abs(bearing - loc.course)
            if diff > 180 { diff = 360 - diff }
            guard diff < 35 else { continue }
            if let w = lastWarned[h.id], Date().timeIntervalSince(w) < 600 { continue }
            lastWarned[h.id] = Date()
            VoiceAnnouncer.shared.speak(h.kind == .impact ? "Attention, nid-de-poule devant" : "Attention, danger signalé devant", urgent: true)
            PhoneWatchBridge.shared.sendAlert("⚠️ Danger à \(Int(dist)) m")
        }
    }

    static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let la1 = a.latitude * .pi / 180, la2 = b.latitude * .pi / 180
        let dl = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dl) * cos(la2)
        let x = cos(la1) * sin(la2) - sin(la1) * cos(la2) * cos(dl)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
}

struct HazardMapView: View {
    @ObservedObject private var reporter = HazardReporter.shared
    @State private var position: MapCameraPosition = .userLocation(fallback: .region(
        MKCoordinateRegion(center: .init(latitude: 50.85, longitude: 4.35), span: .init(latitudeDelta: 0.12, longitudeDelta: 0.12))))
    @State private var message: String?

    var body: some View {
        List {
            Section {
                Map(position: $position) {
                    UserAnnotation()
                    ForEach(reporter.hazards) { h in
                        Marker(h.label, systemImage: h.kind == .impact ? "burst.fill" : "exclamationmark.triangle.fill",
                               coordinate: h.coordinate)
                            .tint(h.kind == .impact ? Theme.gold : Theme.ember)
                    }
                }
                .frame(height: 320)
                .listRowInsets(EdgeInsets())
                Button {
                    message = reporter.report(kind: .manual) ? "Danger signalé à ta position ✓" : "Position GPS indisponible"
                } label: {
                    Label("Signaler un danger ici", systemImage: "exclamationmark.triangle.fill")
                }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Button {
                    reporter.refresh()
                } label: {
                    HStack { Label("Actualiser", systemImage: "arrow.clockwise"); if reporter.loading { Spacer(); ProgressView() } }
                }
            }
            Section {
                Toggle("Détecter les chocs automatiquement", isOn: $reporter.autoDetect)
            } footer: {
                Text("Un gros choc en roulant (nid-de-poule, bordure) est ajouté sur la carte. En approchant d'un danger connu, l'appli te prévient à voix haute. Les dangers sont partagés avec ton club (ou avec tous les utilisateurs de l'appli sans club), sans ton nom, et s'effacent après 3 semaines.")
            }
            if !reporter.hazards.isEmpty {
                Section("\(reporter.hazards.count) danger(s)") {
                    ForEach(reporter.hazards) { h in
                        VStack(alignment: .leading) {
                            Text(h.label)
                            Text(Date(timeIntervalSince1970: h.date).formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .swipeActions { Button("Effacer", role: .destructive) { reporter.remove(h) } }
                    }
                }
            }
        }
        .themedList()
        .navigationTitle("Dangers signalés")
        .onAppear { reporter.refresh() }
    }
}
