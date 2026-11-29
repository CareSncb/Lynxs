import CoreLocation
import MapKit
import SwiftUI
import UserNotifications

// MARK: - « Tu ne pourras pas rentrer »

final class ReturnHome: ObservableObject {
    static let shared = ReturnHome()

    @AppStorage("homeLat") var homeLat = 0.0
    @AppStorage("homeLon") var homeLon = 0.0
    @AppStorage("homeName") var homeName = ""
    @AppStorage("returnHomeAlert") var enabled = true
    @Published private(set) var lastCheck: String?

    var home: CLLocation? { homeLat == 0 && homeLon == 0 ? nil : CLLocation(latitude: homeLat, longitude: homeLon) }

    func setHere() {
        guard let l = TripRecorder.shared.lastLocation else { return }
        homeLat = l.coordinate.latitude; homeLon = l.coordinate.longitude
        homeName = "Position actuelle"
    }

    func setAddress(_ text: String) async -> Bool {
        guard let p = try? await CLGeocoder().geocodeAddressString(text + ", Belgique").first, let c = p.location?.coordinate else { return false }
        await MainActor.run { homeLat = c.latitude; homeLon = c.longitude; homeName = p.name ?? text }
        return true
    }

    /// À la déconnexion (roue garée) : l'autonomie suffit-elle pour rentrer ?
    func wheelParked(battery: Double, wheelName: String?) {
        guard enabled, let home, let here = TripRecorder.shared.lastLocation,
              Date().timeIntervalSince(here.timestamp) < 300 else { return }
        let straight = here.distance(from: home)
        guard straight > 500 else { return }              // déjà à la maison
        let pct = BatteryGauge.shared.percent ?? battery
        guard let range = RangePredictor.estimate(battery: pct, wheelName: wheelName)?.km else { return }
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: here.coordinate))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: home.coordinate))
        req.transportType = .walking                      // proche des pistes et rues empruntées en gyroroue
        MKDirections(request: req).calculate { [weak self] resp, _ in
            let km = (resp?.routes.first?.distance ?? straight * 1.3) / 1000
            DispatchQueue.main.async { self?.evaluate(km: km, range: range, pct: pct) }
        }
    }

    private func evaluate(km: Double, range: Double, pct: Double) {
        let needed = km * 1.15 + 0.5                       // 15 % de marge
        lastCheck = String(format: "%.0f %% = %.0f km, retour %.1f km", pct, range, km)
        if range < needed {
            SafetyMonitor.shared.notify(title: "🔋 Recharge avant de repartir",
                                        body: String(format: "%.0f %% ≈ %.0f km d'autonomie, il en faut %.0f pour rentrer chez toi. Recharge ici avant de repartir.", pct, range, needed))
            VoiceAnnouncer.shared.speak("Attention, pas assez de batterie pour rentrer. Recharge avant de repartir.", urgent: true)
        } else if range < needed * 1.3 {
            SafetyMonitor.shared.notify(title: "🔋 Retour un peu juste",
                                        body: String(format: "%.0f km d'autonomie pour %.0f km de retour : roule tranquille ou recharge un peu.", range, km))
        }
    }
}

// MARK: - Rappel d'équilibrage des cellules

enum CellBalance {
    private static func key(_ id: String) -> String { "cellDiff.\(id)" }

    /// Relevé de l'écart entre cellules, roue au repos et bien chargée (là où l'écart est significatif).
    static func ingest(_ d: WheelData, manager: BLEManager) {
        guard let id = manager.currentWheelID, abs(d.speed) < 0.5, abs(d.phaseCurrent) < 1.5, d.batteryPercent >= 80,
              let packs = d.bmsCells else { return }
        let diffs = packs.compactMap { CellStats($0, count: manager.cellCount)?.diff }
        guard let worst = diffs.max(), worst > 0 else { return }
        var h = UserDefaults.standard.array(forKey: key(id)) as? [Double] ?? []
        let lastAt = UserDefaults.standard.double(forKey: key(id) + ".t")
        guard Date().timeIntervalSince1970 - lastAt > 6 * 3600 else { return }   // un relevé par session
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key(id) + ".t")
        h.append(worst * 1000)
        UserDefaults.standard.set(Array(h.suffix(12)), forKey: key(id))
    }

    static func history(_ id: String) -> [Double] { UserDefaults.standard.array(forKey: key(id)) as? [Double] ?? [] }

    /// Faut-il équilibrer ? (écart ≥ 40 mV, ou en nette hausse)
    static func needsBalancing(_ id: String) -> (Bool, Double?) {
        let h = history(id)
        guard let last = h.last else { return (false, nil) }
        if last >= 40 { return (true, last) }
        if h.count >= 6 {
            let first = h.prefix(3).reduce(0, +) / 3, recent = h.suffix(3).reduce(0, +) / 3
            if recent >= 25 && recent > first * 1.5 { return (true, last) }
        }
        return (false, last)
    }

    static func wheelDisconnected(_ manager: BLEManager) {
        guard let id = manager.currentWheelID else { return }
        let (need, mv) = needsBalancing(id)
        guard need, let mv else { return }
        let k = key(id) + ".notified"
        guard Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: k) > 7 * 86400 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: k)
        let c = UNMutableNotificationContent()
        c.title = "🔋 Équilibrage des cellules — \(manager.connectedName ?? "ta roue")"
        c.body = String(format: "Écart de %.0f mV entre cellules. Ce soir, charge à 100 %% et laisse branché 2 h de plus après la fin de charge : le BMS va rééquilibrer les cellules.", mv)
        c.sound = .default
        // Le soir (19 h) si on est avant, sinon maintenant
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = 19
        let when = Calendar.current.date(from: comps) ?? Date()
        let trigger: UNNotificationTrigger = when > Date()
            ? UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: when), repeats: false)
            : UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "balance-\(id)", content: c, trigger: trigger))
    }
}

// MARK: - Journal de bord mensuel

struct MonthJournal: Identifiable {
    var id: String { key }
    var key: String               // « 2026-11 »
    var title: String
    var text: String
}

enum Journal {
    static func monthKey(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month], from: d)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// Rédige le résumé d'un mois (nil si aucun trajet).
    static func write(month: Date) async -> MonthJournal? {
        let cal = Calendar.current
        guard let interval = cal.dateInterval(of: .month, for: month) else { return nil }
        let trips = TripStore.shared.trips.filter { interval.contains($0.start) }
        guard !trips.isEmpty else { return nil }
        let fmt = DateFormatter(); fmt.locale = Locale(identifier: "fr_BE"); fmt.dateFormat = "MMMM yyyy"
        let monthName = fmt.string(from: month)
        let km = trips.reduce(0) { $0 + $1.distance }
        let days = Set(trips.map { cal.startOfDay(for: $0.start) }).count
        let hours = trips.reduce(0) { $0 + ($1.rideSeconds ?? $1.duration) } / 3600
        var lines: [String] = []
        lines.append(String(format: "Ton mois de %@ : %.0f km en %d trajet%@, sur %d jour%@ (%.0f h en selle).",
                            monthName, km, trips.count, trips.count > 1 ? "s" : "", days, days > 1 ? "s" : "", hours))

        // Comparaison avec le mois précédent
        if let prev = cal.date(byAdding: .month, value: -1, to: month), let pi = cal.dateInterval(of: .month, for: prev) {
            let pkm = TripStore.shared.trips.filter { pi.contains($0.start) }.reduce(0) { $0 + $1.distance }
            if pkm > 10 {
                let d = (km - pkm) / pkm * 100
                if abs(d) < 5 {
                    lines.append("Autant que le mois dernier.")
                } else {
                    lines.append(String(format: "%.0f %% %@ que le mois dernier.", abs(d), d > 0 ? "de plus" : "de moins"))
                }
            }
        }

        // Plus belle sortie (la plus longue) + lieu le plus éloigné
        if let best = trips.max(by: { $0.distance < $1.distance }) {
            let dayFmt = DateFormatter(); dayFmt.locale = Locale(identifier: "fr_BE"); dayFmt.dateFormat = "EEEE d"
            var place = ""
            let coords = best.coordinates
            if let start = coords.first,
               let far = coords.max(by: { CLLocation(latitude: $0.latitude, longitude: $0.longitude).distance(from: CLLocation(latitude: start.latitude, longitude: start.longitude)) < CLLocation(latitude: $1.latitude, longitude: $1.longitude).distance(from: CLLocation(latitude: start.latitude, longitude: start.longitude)) }),
               let p = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: far.latitude, longitude: far.longitude), preferredLocale: Locale(identifier: "fr_BE")).first {
                place = p.areasOfInterest?.first ?? p.subLocality ?? p.locality ?? ""
            }
            lines.append(String(format: "Ta plus belle sortie : %@, %.1f km", dayFmt.string(from: best.start), best.distance)
                         + (place.isEmpty ? "." : ", jusqu'à \(place)."))
        }

        if let fastest = trips.max(by: { $0.maxSpeed < $1.maxSpeed }) {
            lines.append(String(format: "Vitesse max du mois : %.0f km/h.", fastest.maxSpeed))
        }
        let wh = trips.compactMap(\.energyWh).reduce(0, +)
        if wh > 0 { lines.append(String(format: "Énergie consommée : %.1f kWh, soit environ %.2f € d'électricité.", wh / 1000, wh / 1000 * 0.35)) }
        lines.append(String(format: "Tu as évité environ %.0f kg de CO₂ par rapport à la voiture.", km * 0.12))

        // Trophées débloqués ce mois-ci
        let dates = Trophies.unlockDates()
        let names = Trophies.all().filter { t in dates[t.id].map { interval.contains($0) } ?? false }.map(\.title)
        if !names.isEmpty {
            lines.append("\(names.count) nouveau\(names.count > 1 ? "x" : "") trophée\(names.count > 1 ? "s" : "") : \(names.joined(separator: ", ")).")
        }
        let wheels = Set(trips.map(\.wheelName))
        if wheels.count > 1 { lines.append("Roues utilisées : \(wheels.sorted().joined(separator: ", ")).") }

        return MonthJournal(key: monthKey(month), title: monthName.capitalized, text: lines.joined(separator: " "))
    }

    /// Au début d'un nouveau mois : prévient que le journal du mois écoulé est prêt.
    static func checkNewMonth() {
        let cal = Calendar.current
        guard let prev = cal.date(byAdding: .month, value: -1, to: Date()) else { return }
        let k = monthKey(prev)
        guard UserDefaults.standard.string(forKey: "journalNotified") != k else { return }
        Task {
            guard let j = await write(month: prev) else { return }
            UserDefaults.standard.set(k, forKey: "journalNotified")
            await MainActor.run {
                SafetyMonitor.shared.notify(title: "📖 Ton journal de \(j.title) est prêt", body: String(j.text.prefix(160)) + "…")
            }
        }
    }
}

struct JournalView: View {
    @State private var months: [MonthJournal] = []
    @State private var loading = true

    var body: some View {
        List {
            if loading { HStack { ProgressView(); Text("Rédaction du journal…") } }
            if !loading && months.isEmpty { Text("Pas encore de trajet enregistré.").foregroundStyle(.secondary) }
            ForEach(months) { m in
                Section(m.title) {
                    Text(m.text).font(.callout)
                    ShareLink(item: "\(m.title) en gyroroue 🛞\n\n\(m.text)\n\n— LynxDash · \(Business.name)") {
                        Label("Partager", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .themedList()
        .navigationTitle("Journal de bord")
        .task {
            let cal = Calendar.current
            var out: [MonthJournal] = []
            for i in 0..<12 {
                guard let m = cal.date(byAdding: .month, value: -i, to: Date()) else { continue }
                if let j = await Journal.write(month: m) { out.append(j) }
            }
            months = out
            loading = false
        }
    }
}

struct ReturnHomeView: View {
    @ObservedObject private var r = ReturnHome.shared
    @State private var address = ""
    @State private var message: String?

    var body: some View {
        List {
            Section {
                Toggle("Prévenir si je ne peux pas rentrer", isOn: $r.enabled)
                LabeledContent("Ma maison", value: r.home == nil ? "pas définie" : r.homeName)
                Button("Ma maison = ma position actuelle", systemImage: "house.fill") { r.setHere(); message = "Maison enregistrée ✓" }
                TextField("ou son adresse", text: $address)
                Button("Enregistrer cette adresse") {
                    Task { message = await r.setAddress(address) ? "Maison enregistrée ✓" : "Adresse introuvable" }
                }
                .disabled(address.isEmpty)
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                if let c = r.lastCheck { LabeledContent("Dernière vérification", value: c) }
                NavigationLink { HeadingHomeView() } label: { Label("« Je rentre » : prévenir un proche", systemImage: "message.badge.fill") }
            } footer: {
                Text("Quand tu gares la roue loin de chez toi, l'appli calcule le trajet du retour et le compare à l'autonomie restante (avec 15 % de marge). Si ça ne suffit pas : notification et annonce vocale pour recharger avant de repartir.")
            }
        }
        .themedList()
        .navigationTitle("Retour à la maison")
    }
}
