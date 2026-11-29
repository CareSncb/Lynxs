import CoreLocation
import MapKit
import SwiftUI
import UserNotifications

// MARK: - Comparaison avec les roues du même modèle (anonyme)

struct ModelStats: Codable {
    var whPerKm: Double?          // consommation à 18–26 km/h stables
    var milliohmPerSeries: Double?
    var km: Double
    var updated: Double
}

enum ModelCompare {
    static func slug(_ ble: BLEManager) -> String? {
        let raw = (ble.data.model?.isEmpty == false ? ble.data.model! : (ble.connectedName ?? ""))
        // « LK2345 » / « Lynx S-01AB » → lettres et chiffres du modèle, sans numéro de série
        let letters_ = raw.lowercased().replacingOccurrences(of: "[^a-z0-9 ]", with: " ", options: .regularExpression)
            .split(separator: " ").filter { w in !(w.count >= 4 && w.allSatisfy { $0.isNumber || $0.isHexDigit } && w.contains(where: \.isNumber)) }
            .joined(separator: "-")
        let letters = String(letters_)
        let s = "\(ble.activeBrand.rawValue)-\(letters)"
        return letters.isEmpty ? nil : s
    }

    static func mine(_ ble: BLEManager) -> ModelStats {
        let bins = EcoSpeed.bins(wheelName: ble.connectedName).filter { $0.speed >= 18 && $0.speed <= 26 }
        let wh = bins.isEmpty ? nil : bins.map(\.whPerKm).reduce(0, +) / Double(bins.count)
        var r: Double?
        if let id = ble.currentWheelID, let h = ProfileStore.shared.profile(id)?.batteryHistory, h.count >= 3, ble.cellCount > 0 {
            r = h.suffix(5).map(\.milliohm).reduce(0, +) / Double(min(5, h.count)) / Double(ble.cellCount)
        }
        return ModelStats(whPerKm: wh, milliohmPerSeries: r, km: ble.data.totalDistance, updated: Date().timeIntervalSince1970)
    }

    static func publish(_ ble: BLEManager) {
        guard let s = slug(ble) else { return }
        let key = "modelPublished.\(s)"
        guard Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: key) > 86400 else { return }
        let m = mine(ble)
        guard m.whPerKm != nil || m.milliohmPerSeries != nil, let json = try? JSONEncoder().encode(m) else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        MQTTPublisher.shared.publish(topic: "lynxdash/modeles/\(s)/\(Leaderboard.shared.memberID.prefix(10))", payload: json, retain: true) { _ in }
    }
}

struct ModelCompareView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var others: [ModelStats] = []
    @State private var loading = false
    @State private var fetcher: MQTTFetcher?

    var body: some View {
        let me = ModelCompare.mine(ble)
        List {
            Section {
                LabeledContent("Modèle", value: ModelCompare.slug(ble) ?? "connecte la roue")
                LabeledContent("Autres roues comparées", value: loading ? "…" : "\(others.count)")
            }
            if others.count < 3 && !loading {
                Text("Il faut au moins 3 autres roues du même modèle avec l'appli pour comparer. Ta roue est déjà partagée (anonymement) pour les suivants.")
                    .foregroundStyle(.secondary)
            } else if !loading {
                compare("Consommation à 18–26 km/h", mine: me.whPerKm, values: others.compactMap(\.whPerKm), unit: "Wh/km",
                        worse: "consomme plus que la moyenne : vérifie la pression du pneu et les roulements")
                compare("Résistance de la batterie (par série)", mine: me.milliohmPerSeries, values: others.compactMap(\.milliohmPerSeries), unit: "mΩ",
                        worse: "batterie plus fatiguée que la moyenne de ce modèle")
                let kms = others.map(\.km).sorted()
                if !kms.isEmpty {
                    Section("Kilométrage") {
                        LabeledContent("Ta roue", value: String(format: "%.0f km", me.km))
                        LabeledContent("Médiane du modèle", value: String(format: "%.0f km", kms[kms.count / 2]))
                    }
                }
            }
            Section {
                Text("Chaque roue envoie une fois par jour sa consommation, la résistance de sa batterie et son kilométrage, sans nom ni position. Aucune donnée personnelle.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .themedList()
        .navigationTitle("Comparer au modèle")
        .onAppear(perform: load)
    }

    private func compare(_ title: String, mine: Double?, values: [Double], unit: String, worse: String) -> some View {
        Section(title) {
            if let m = mine, values.count >= 3 {
                let avg = values.reduce(0, +) / Double(values.count)
                let diff = (m - avg) / avg * 100
                LabeledContent("Ta roue", value: String(format: "%.1f %@", m, unit))
                LabeledContent("Moyenne (\(values.count) roues)", value: String(format: "%.1f %@", avg, unit))
                Label(String(format: "%+.0f %% : ", diff) + (diff > 12 ? worse : (diff < -12 ? "mieux que la moyenne 👍" : "dans la moyenne")),
                      systemImage: diff > 12 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(diff > 12 ? Theme.ember : .green)
            } else {
                Text("Pas encore assez de mesures.").foregroundStyle(.secondary)
            }
        }
    }

    private func load() {
        ModelCompare.publish(ble)
        guard let s = ModelCompare.slug(ble) else { return }
        loading = true
        let f = MQTTFetcher()
        fetcher = f
        let me = String(Leaderboard.shared.memberID.prefix(10))
        f.fetch(filter: "lynxdash/modeles/\(s)/+", seconds: 4) { results, _ in
            others = results.filter { !$0.key.hasSuffix("/\(me)") }.compactMap { try? JSONDecoder().decode(ModelStats.self, from: $0.value) }
            loading = false
            fetcher = nil
        }
    }
}

// MARK: - Sorties de groupe

struct ClubRide: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var date: Date
    var meetName: String
    var lat: Double
    var lon: Double
    var distanceKm: Double
    var organizer: String
}

struct RideParticipant: Codable, Hashable {
    var name: String
    var battery: Double?
    var rangeKm: Double?
    var updated: Double
    var coming: Bool
}

final class GroupRides: ObservableObject {
    static let shared = GroupRides()

    @Published private(set) var rides: [ClubRide] = []
    @Published private(set) var participants: [String: [String: RideParticipant]] = [:]
    @Published private(set) var loading = false
    @AppStorage("ridesJoined") private var joinedRaw = ""
    private var fetcher: MQTTFetcher?
    private var lastStatus = Date.distantPast

    var joined: Set<String> { Set(joinedRaw.split(separator: ",").map(String.init)) }
    var hasClub: Bool { !Leaderboard.shared.code.trimmingCharacters(in: .whitespaces).isEmpty }
    private var code: String { "sortie:" + Leaderboard.shared.code.trimmingCharacters(in: .whitespaces).lowercased() }
    private var base: String { "lynxdash/sortie/\(LiveCrypto.channel(for: code))" }
    var myName: String { Intercom.shared.name.isEmpty ? (Leaderboard.shared.myName.isEmpty ? "Rider" : Leaderboard.shared.myName) : Intercom.shared.name }

    func refresh() {
        guard hasClub, fetcher == nil else { return }
        loading = true
        let f = MQTTFetcher()
        fetcher = f
        let key = code
        f.fetch(filter: "\(base)/#", seconds: 4) { [weak self] results, _ in
            guard let self else { return }
            var rides: [ClubRide] = []
            var parts: [String: [String: RideParticipant]] = [:]
            for (topic, payload) in results {
                guard let text = String(data: payload, encoding: .utf8), let clear = Leaderboard.decrypt(text, code: key) else { continue }
                let comps = topic.split(separator: "/").map(String.init)
                if topic.hasSuffix("/info"), let r = try? JSONDecoder().decode(ClubRide.self, from: clear) {
                    rides.append(r)
                } else if comps.count >= 2, comps[comps.count - 2] == "p", let p = try? JSONDecoder().decode(RideParticipant.self, from: clear) {
                    let rideID = comps[comps.count - 3]
                    parts[rideID, default: [:]][comps.last!] = p
                }
            }
            self.rides = rides.filter { $0.date > Date().addingTimeInterval(-6 * 3600) }.sorted { $0.date < $1.date }
            self.participants = parts
            self.loading = false
            self.fetcher = nil
        }
    }

    private func publish<T: Encodable>(_ value: T, topic: String) {
        guard let json = try? JSONEncoder().encode(value), let sealed = LiveCrypto.seal(json, code: code) else { return }
        MQTTPublisher.shared.publish(topic: topic, payload: Data(sealed.utf8), retain: true) { _ in }
    }

    func create(_ r: ClubRide) {
        publish(r, topic: "\(base)/\(r.id)/info")
        rides.append(r); rides.sort { $0.date < $1.date }
        join(r)
    }

    func cancel(_ r: ClubRide) {
        MQTTPublisher.shared.publish(topic: "\(base)/\(r.id)/info", payload: Data(), retain: true) { _ in }
        rides.removeAll { $0.id == r.id }
    }

    func join(_ r: ClubRide) {
        joinedRaw = (joined.union([r.id])).joined(separator: ",")
        sendStatus(r, coming: true)
        // Rappel 1 h avant (et vérification de la batterie)
        let c = UNMutableNotificationContent()
        c.title = "🛞 Sortie « \(r.title) » dans 1 h"
        c.body = "Rendez-vous : \(r.meetName). Vérifie ta batterie : \(Int(r.distanceKm)) km prévus."
        c.sound = .default
        let when = r.date.addingTimeInterval(-3600)
        if when > Date() {
            let trigger = UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: when), repeats: false)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ride-\(r.id)", content: c, trigger: trigger))
        }
    }

    func leave(_ r: ClubRide) {
        joinedRaw = joined.subtracting([r.id]).joined(separator: ",")
        sendStatus(r, coming: false)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["ride-\(r.id)"])
    }

    func sendStatus(_ r: ClubRide, coming: Bool) {
        let ble = BLEManager.shared
        let connected = ble.state == .connected
        let battery = connected ? (BatteryGauge.shared.percent ?? ble.data.batteryPercent) : nil
        let range = battery.flatMap { RangePredictor.estimate(battery: $0, wheelName: ble.connectedName)?.km }
        let p = RideParticipant(name: myName, battery: battery, rangeKm: range, updated: Date().timeIntervalSince1970, coming: coming)
        publish(p, topic: "\(base)/\(r.id)/p/\(Leaderboard.shared.memberID.prefix(10))")
    }

    /// Avec la télémétrie : met à jour ma batterie pour les sorties des prochaines 24 h (toutes les 5 min).
    func tick() {
        guard hasClub, Date().timeIntervalSince(lastStatus) > 300 else { return }
        lastStatus = Date()
        for r in rides where joined.contains(r.id) && r.date.timeIntervalSinceNow < 86400 && r.date.timeIntervalSinceNow > -3600 {
            sendStatus(r, coming: true)
        }
    }
}

struct GroupRidesView: View {
    @ObservedObject private var store = GroupRides.shared
    @State private var creating = false

    var body: some View {
        List {
            if !store.hasClub {
                Text("Rejoins ou crée un club (Trajets → Classement) pour organiser des sorties.").foregroundStyle(.secondary)
            } else {
                Section {
                    Button { creating = true } label: { Label("Organiser une sortie", systemImage: "plus.circle.fill") }
                }
                if store.rides.isEmpty && !store.loading {
                    Text("Aucune sortie prévue.").foregroundStyle(.secondary)
                }
                ForEach(store.rides) { r in
                    NavigationLink { GroupRideDetail(ride: r) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(r.title).font(.headline)
                            Text("\(r.date.formatted(date: .abbreviated, time: .shortened)) · \(r.meetName)").font(.caption)
                            Text("\(Int(r.distanceKm)) km · \(store.participants[r.id]?.values.filter(\.coming).count ?? 0) inscrit(s)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .themedList()
        .navigationTitle("Sorties de groupe")
        .refreshable { store.refresh() }
        .onAppear { store.refresh() }
        .sheet(isPresented: $creating) { NavigationStack { CreateRideView() } }
    }
}

struct CreateRideView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = "Balade du club"
    @State private var date = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
    @State private var meet = ""
    @State private var distance = 30.0
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        Form {
            TextField("Titre", text: $title)
            DatePicker("Date et heure", selection: $date, in: Date()...)
            TextField("Lieu de rendez-vous (adresse ou lieu)", text: $meet)
            Stepper("Distance : \(Int(distance)) km", value: $distance, in: 5...200, step: 5)
            if let error { Text(error).foregroundStyle(Theme.ember) }
            Button {
                busy = true
                Task {
                    var coord = TripRecorder.shared.lastLocation?.coordinate
                    var name = meet.isEmpty ? "Ma position" : meet
                    if !meet.isEmpty {
                        if let p = try? await CLGeocoder().geocodeAddressString(meet + ", Belgique").first, let c = p.location?.coordinate {
                            coord = c; name = p.name ?? meet
                        }
                    }
                    guard let c = coord else { error = "Lieu introuvable"; busy = false; return }
                    GroupRides.shared.create(ClubRide(id: String(UUID().uuidString.prefix(8)).lowercased(), title: title, date: date,
                                                       meetName: name, lat: c.latitude, lon: c.longitude, distanceKm: distance,
                                                       organizer: GroupRides.shared.myName))
                    dismiss()
                }
            } label: { if busy { ProgressView() } else { Text("Publier la sortie").bold() } }
            .disabled(busy || title.isEmpty)
        }
        .navigationTitle("Nouvelle sortie")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } } }
    }
}

struct GroupRideDetail: View {
    let ride: ClubRide
    @ObservedObject private var store = GroupRides.shared

    private var people: [(String, RideParticipant)] {
        (store.participants[ride.id] ?? [:]).filter { $0.value.coming }.sorted { $0.value.name < $1.value.name }
    }

    var body: some View {
        List {
            Section {
                Map(initialPosition: .region(MKCoordinateRegion(center: .init(latitude: ride.lat, longitude: ride.lon),
                                                                span: .init(latitudeDelta: 0.01, longitudeDelta: 0.01)))) {
                    Marker(ride.meetName, systemImage: "flag.fill", coordinate: .init(latitude: ride.lat, longitude: ride.lon)).tint(Theme.accent)
                }
                .frame(height: 180)
                .listRowInsets(EdgeInsets())
                LabeledContent("Quand", value: ride.date.formatted(date: .complete, time: .shortened))
                LabeledContent("Distance prévue", value: "\(Int(ride.distanceKm)) km")
                LabeledContent("Organisée par", value: ride.organizer)
                Link(destination: URL(string: "https://maps.apple.com/?daddr=\(ride.lat),\(ride.lon)")!) {
                    Label("Itinéraire vers le rendez-vous", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                }
                if store.joined.contains(ride.id) {
                    Button("Je ne viens plus", role: .destructive) { store.leave(ride); store.refresh() }
                } else {
                    Button { store.join(ride); store.refresh() } label: { Label("Je viens !", systemImage: "hand.raised.fill").bold() }
                }
            }
            Section {
                if people.isEmpty { Text("Personne pour l'instant.").foregroundStyle(.secondary) }
                ForEach(people, id: \.0) { _, p in
                    let needed = ride.distanceKm * 1.15
                    let ok = p.rangeKm.map { $0 >= needed }
                    HStack {
                        Image(systemName: ok == nil ? "questionmark.circle" : (ok! ? "checkmark.circle.fill" : "bolt.trianglebadge.exclamationmark.fill"))
                            .foregroundStyle(ok == nil ? .secondary : (ok! ? Color.green : Theme.ember))
                        VStack(alignment: .leading) {
                            Text(p.name)
                            if let b = p.battery {
                                Text(String(format: "%.0f %% · autonomie ≈ %.0f km", b, p.rangeKm ?? 0)
                                     + (ok == false ? " · doit recharger" : "")).font(.caption)
                                    .foregroundStyle(ok == false ? Theme.ember : .secondary)
                            } else {
                                Text("Batterie inconnue (roue pas encore connectée)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("Participants")
            } footer: {
                Text("La batterie de chacun se met à jour quand sa roue est connectée, dans les 24 h avant la sortie. Il faut l'autonomie du parcours + 15 % de réserve.")
            }
            if ride.organizer == store.myName {
                Button("Annuler la sortie", role: .destructive) { store.cancel(ride) }
            }
        }
        .themedList()
        .navigationTitle(ride.title)
        .onAppear { store.refresh() }
    }
}
