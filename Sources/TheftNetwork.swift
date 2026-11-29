import CoreBluetooth
import CoreLocation
import CryptoKit
import MapKit
import SwiftUI
import UIKit

// MARK: - Réseau anti-vol partagé
//
// Le propriétaire déclare sa roue volée : seul un « empreinte » de son nom Bluetooth est publiée
// (SHA-256), avec un sujet d'alerte chiffré par ce nom. Chaque iPhone avec l'appli écoute les
// roues allumées autour de lui ; si l'empreinte d'une roue correspond, il envoie sa position,
// chiffrée, au propriétaire. Personne ne voit qui a déclaré ni qui a croisé la roue.

struct StolenWheel: Codable, Identifiable, Hashable {
    var id: String { name }
    var name: String
    var since: Date
    var alertTopic: String
    var sightings: [Sighting] = []
}

struct Sighting: Codable, Hashable, Identifiable {
    var id: String { "\(date.timeIntervalSince1970)-\(lat)" }
    var lat: Double
    var lon: Double
    var date: Date
    var rssi: Int
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

private struct StolenNotice: Codable { var alert: String; var since: Double }

final class TheftNetwork: NSObject, ObservableObject, CBCentralManagerDelegate, CLLocationManagerDelegate {
    static let shared = TheftNetwork()

    @AppStorage("theftNetwork") var participate = true { didSet { participate ? start() : stopScan() } }
    @Published private(set) var mine: [StolenWheel] = []
    @Published private(set) var watchedCount = 0
    @Published private(set) var lastSeenNearby: Date?

    private var central: CBCentralManager?
    private let location = CLLocationManager()
    private var watched: [String: String] = [:]           // empreinte → sujet MQTT
    private var lastReport: [String: Date] = [:]
    private var pendingReports: [(String, String, Int)] = []   // (empreinte, nom, rssi)
    private var lastIndexFetch = Date.distantPast
    private var fetcher: MQTTFetcher?
    private static let root = "lynxdash/vol"

    override init() {
        super.init()
        if let d = UserDefaults.standard.data(forKey: "stolenWheels"), let m = try? JSONDecoder().decode([StolenWheel].self, from: d) {
            mine = m
        }
        location.delegate = self
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.restartScan() }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restartScan(); self?.refresh()
        }
    }

    static func fingerprint(_ name: String) -> String {
        let h = SHA256.hash(data: Data(("lynxdash-vol|" + name.trimmingCharacters(in: .whitespaces).lowercased()).utf8))
        return h.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private static func key(_ name: String) -> String { "vol:" + name.trimmingCharacters(in: .whitespaces).lowercased() }

    /// Nom trop courant (sans chiffres) : risque de confusion avec une autre roue.
    static func isGeneric(_ name: String) -> Bool { name.count < 5 || !name.contains(where: \.isNumber) }

    private func saveMine() {
        if let d = try? JSONEncoder().encode(mine) { UserDefaults.standard.set(d, forKey: "stolenWheels") }
    }

    func start() {
        guard participate else { return }
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
        refresh()
    }

    // MARK: Propriétaire

    func declareStolen(_ name: String) {
        guard !mine.contains(where: { $0.name == name }) else { return }
        let topic = "lynxdash-vol-" + String(UUID().uuidString.prefix(10)).lowercased()
        let w = StolenWheel(name: name, since: Date(), alertTopic: topic)
        mine.append(w)
        saveMine()
        let notice = StolenNotice(alert: topic, since: Date().timeIntervalSince1970)
        if let json = try? JSONEncoder().encode(notice), let sealed = LiveCrypto.seal(json, code: Self.key(name)) {
            MQTTPublisher.shared.publish(topic: "\(Self.root)/liste/\(Self.fingerprint(name))", payload: Data(sealed.utf8), retain: true) { _ in }
        }
    }

    func markFound(_ w: StolenWheel) {
        mine.removeAll { $0.name == w.name }
        saveMine()
        MQTTPublisher.shared.publish(topic: "\(Self.root)/liste/\(Self.fingerprint(w.name))", payload: Data(), retain: true) { _ in }
    }

    /// Liste des roues volées (empreintes) + signalements pour mes roues.
    func refresh() {
        guard fetcher == nil, Date().timeIntervalSince(lastIndexFetch) > 60 else { return }
        lastIndexFetch = Date()
        let f = MQTTFetcher()
        fetcher = f
        f.fetch(filter: "\(Self.root)/liste/+", seconds: 4) { [weak self] results, _ in
            guard let self else { return }
            var w: [String: String] = [:]
            for (topic, _) in results { if let fp = topic.split(separator: "/").last { w[String(fp)] = topic } }
            self.watched = w
            self.watchedCount = w.count
            self.fetcher = nil
            self.fetchSightings()
        }
    }

    private func fetchSightings() {
        guard !mine.isEmpty else { return }
        let f = MQTTFetcher()
        fetcher = f
        f.fetch(filter: "\(Self.root)/vu/+/+", seconds: 4) { [weak self] results, _ in
            guard let self else { return }
            self.fetcher = nil
            for i in self.mine.indices {
                let fp = Self.fingerprint(self.mine[i].name)
                let key = Self.key(self.mine[i].name)
                var known = Set(self.mine[i].sightings)
                var fresh: [Sighting] = []
                for (topic, payload) in results where topic.contains("/vu/\(fp)/") {
                    guard let text = String(data: payload, encoding: .utf8), let clear = Leaderboard.decrypt(text, code: key),
                          let s = try? JSONDecoder().decode(Sighting.self, from: clear),
                          s.date > self.mine[i].since, !known.contains(s) else { continue }
                    known.insert(s); fresh.append(s)
                }
                if !fresh.isEmpty {
                    self.mine[i].sightings = known.sorted { $0.date > $1.date }
                    SafetyMonitor.shared.notify(title: "📍 Ta roue \(self.mine[i].name) a été repérée",
                                                body: "Repérée \(fresh.count) fois, la dernière \(fresh.map(\.date).max()!.formatted(date: .omitted, time: .shortened)). Ouvre Réseau anti-vol pour voir la carte. Ne va pas la récupérer seul : préviens la police.")
                }
            }
            self.saveMine()
        }
    }

    // MARK: Écoute des roues autour

    private func restartScan() {
        guard participate, let c = central, c.state == .poweredOn else { return }
        c.stopScan()
        let background = UIApplication.shared.applicationState == .background
        // En arrière-plan, iOS impose une liste de services
        c.scanForPeripherals(withServices: background ? [BLEManager.serviceUUID, BLEManager.nordicService] : nil,
                             options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func stopScan() { central?.stopScan() }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { restartScan() }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !watched.isEmpty else { return }
        let names = [advertisementData[CBAdvertisementDataLocalNameKey] as? String, peripheral.name].compactMap { $0 }
        for name in Set(names) {
            let fp = Self.fingerprint(name)
            guard watched[fp] != nil else { continue }
            if let last = lastReport[fp], Date().timeIntervalSince(last) < 300 { continue }
            lastReport[fp] = Date()
            lastSeenNearby = Date()
            pendingReports.append((fp, name, RSSI.intValue))
            sendPendingIfLocated()
        }
    }

    private func sendPendingIfLocated() {
        if let loc = TripRecorder.shared.lastLocation ?? location.location, Date().timeIntervalSince(loc.timestamp) < 120 {
            for (fp, name, rssi) in pendingReports { report(fp: fp, name: name, rssi: rssi, at: loc) }
            pendingReports.removeAll()
        } else {
            location.requestLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        for (fp, name, rssi) in pendingReports { report(fp: fp, name: name, rssi: rssi, at: loc) }
        pendingReports.removeAll()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    private func report(fp: String, name: String, rssi: Int, at loc: CLLocation) {
        let s = Sighting(lat: (loc.coordinate.latitude * 1e5).rounded() / 1e5, lon: (loc.coordinate.longitude * 1e5).rounded() / 1e5,
                         date: Date(), rssi: rssi)
        let key = Self.key(name)
        if let json = try? JSONEncoder().encode(s), let sealed = LiveCrypto.seal(json, code: key) {
            let me = String(Leaderboard.shared.memberID.prefix(8))
            MQTTPublisher.shared.publish(topic: "\(Self.root)/vu/\(fp)/\(me)", payload: Data(sealed.utf8), retain: true) { _ in }
        }
        // Alerte instantanée au propriétaire (appli ntfy), sujet récupéré dans l'avis chiffré
        guard let topic = watched[fp] else { return }
        let f = MQTTFetcher()
        f.fetch(filter: topic, seconds: 3) { results, _ in
            _ = f
            guard let payload = results.values.first, let text = String(data: payload, encoding: .utf8),
                  let clear = Leaderboard.decrypt(text, code: key),
                  let notice = try? JSONDecoder().decode(StolenNotice.self, from: clear),
                  let url = URL(string: "https://ntfy.sh/") else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let maps = "https://maps.apple.com/?ll=\(s.lat),\(s.lon)&q=Roue%20vol%C3%A9e"
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "topic": notice.alert, "title": "📍 Roue volée repérée",
                "message": "\(name) captée à proximité à \(s.date.formatted(date: .omitted, time: .shortened)) (signal \(rssi) dBm). Touche pour la carte.",
                "click": maps, "tags": ["rotating_light"], "priority": 5,
            ])
            URLSession.shared.dataTask(with: req).resume()
        }
    }
}

struct TheftNetworkView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var net = TheftNetwork.shared
    @State private var confirm: String?

    private var myWheels: [String] { Array(Set(ble.knownWheels.values)).sorted() }

    var body: some View {
        List {
            Section {
                Toggle("Participer au réseau anti-vol", isOn: $net.participate)
                LabeledContent("Roues volées recherchées", value: "\(net.watchedCount)")
                if let d = net.lastSeenNearby {
                    LabeledContent("Dernière roue volée croisée", value: d.formatted(date: .abbreviated, time: .shortened))
                }
            } footer: {
                Text("Ton iPhone écoute les roues allumées autour de toi. Si l'une d'elles a été déclarée volée, sa position est envoyée à son propriétaire, chiffrée et sans ton nom. Tu ne vois rien, et ça consomme très peu de batterie.")
            }

            ForEach(net.mine) { w in
                Section {
                    LabeledContent("Déclarée volée", value: w.since.formatted(date: .abbreviated, time: .shortened))
                    if w.sightings.isEmpty {
                        Text("Pas encore repérée. Le réseau la cherche.").foregroundStyle(.secondary)
                    } else {
                        Map {
                            ForEach(w.sightings.prefix(30)) { s in
                                Marker(s.date.formatted(date: .abbreviated, time: .shortened), systemImage: "exclamationmark.shield.fill",
                                       coordinate: s.coordinate).tint(Theme.ember)
                            }
                        }
                        .frame(height: 220)
                        .listRowInsets(EdgeInsets())
                        ForEach(w.sightings.prefix(10)) { s in
                            Link(destination: URL(string: "https://maps.apple.com/?ll=\(s.lat),\(s.lon)&q=Roue")!) {
                                HStack {
                                    Image(systemName: "mappin.circle.fill").foregroundStyle(Theme.ember)
                                    Text(s.date.formatted(date: .abbreviated, time: .shortened))
                                    Spacer()
                                    Text("\(s.rssi) dBm").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    LabeledContent("Alertes instantanées (ntfy)", value: w.alertTopic)
                    Button("Copier le sujet ntfy", systemImage: "doc.on.doc") { UIPasteboard.general.string = w.alertTopic }
                    Button("Ma roue est retrouvée", systemImage: "checkmark.shield") { net.markFound(w) }
                } header: {
                    Text("🚨 \(w.name)")
                } footer: {
                    Text("Abonne-toi à ce sujet dans l'appli ntfy pour être prévenu à la seconde. Un signal fort (près de −50 dBm) veut dire que la roue était tout près. Ne va jamais la récupérer seul : donne les positions à la police.")
                }
            }

            Section {
                if myWheels.isEmpty {
                    Text("Connecte d'abord tes roues une fois pour pouvoir les déclarer.").foregroundStyle(.secondary)
                }
                ForEach(myWheels.filter { n in !net.mine.contains { $0.name == n } }, id: \.self) { name in
                    Button(role: .destructive) { confirm = name } label: {
                        HStack {
                            Label("Déclarer « \(name) » volée", systemImage: "exclamationmark.shield")
                            if TheftNetwork.isGeneric(name) {
                                Spacer()
                                Text("nom peu unique").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("Mes roues")
            } footer: {
                Text("La roue est repérée quand elle est allumée sans être connectée à un téléphone (garée, en charge, en vente). Garde aussi l'AirTag : les deux se complètent.")
            }
        }
        .themedList()
        .navigationTitle("Réseau anti-vol")
        .onAppear { net.refresh() }
        .confirmationDialog("Déclarer cette roue volée ?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible) {
            Button("Oui, elle a été volée", role: .destructive) { if let c = confirm { net.declareStolen(c) } }
        } message: {
            Text("Tous les utilisateurs de l'appli vont la rechercher autour d'eux. Pense aussi à porter plainte.")
        }
    }
}
