import CoreLocation
import SwiftUI

// MARK: - « Je rentre » automatique

/// Détecte que tu prends le chemin de la maison et prévient un proche (appli ntfy) avec l'heure d'arrivée.
final class HeadingHome: ObservableObject {
    static let shared = HeadingHome()

    @AppStorage("headingHome") var enabled = true
    @AppStorage("headingHomeTopic") var topic = ""         // sujet ntfy du proche (vide = contact d'urgence)
    @AppStorage("headingHomeName") var name = ""
    @Published private(set) var lastMessage: String?

    private var history: [(Date, Double)] = []              // distance à la maison au fil du temps
    private var sentETA: Date?
    private var arrived = false
    private var lastTick = Date.distantPast
    private var startDistance: Double?

    private var target: String {
        let t = topic.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? Prefs.ntfyTopic.trimmingCharacters(in: .whitespaces) : t
    }

    func tick(_ d: WheelData) {
        let now = Date()
        guard enabled, now.timeIntervalSince(lastTick) >= 10, !target.isEmpty,
              let home = ReturnHome.shared.home, let loc = TripRecorder.shared.lastLocation,
              now.timeIntervalSince(loc.timestamp) < 30 else { return }
        lastTick = now
        let dist = loc.distance(from: home)
        if startDistance == nil { startDistance = dist }
        history.append((now, dist))
        history.removeAll { now.timeIntervalSince($0.0) > 300 }

        // Arrivée
        if dist < 150 {
            if sentETA != nil, !arrived {
                arrived = true
                send("✅ \(who) est bien arrivé à la maison.")
            }
            return
        }
        guard dist > 1000, (startDistance ?? 0) > 1500, abs(d.speed) > 5 else { return }
        // En route vers la maison : la distance baisse d'au moins 400 m sur les 3 dernières minutes
        guard let old = history.first(where: { now.timeIntervalSince($0.0) >= 150 }), old.1 - dist >= 400 else { return }
        let approachSpeed = (old.1 - dist) / now.timeIntervalSince(old.0)              // m/s vers la maison
        let speed = max(approachSpeed, 3)
        let eta = now.addingTimeInterval(dist * 1.25 / speed)
        let minutes = Int(eta.timeIntervalSince(now) / 60)
        let hour = eta.formatted(date: .omitted, time: .shortened)
        if sentETA == nil {
            sentETA = eta
            send("🛞 \(who) rentre à la maison : arrivée vers \(hour) (dans \(minutes) min).")
        } else if let s = sentETA, eta.timeIntervalSince(s) > 5 * 60 {
            sentETA = eta
            send("⏱️ \(who) a un peu de retard : arrivée maintenant vers \(hour).")
        }
    }

    func wheelDisconnected() {
        history = []; startDistance = nil
        if arrived || ReturnHome.shared.home.flatMap({ h in TripRecorder.shared.lastLocation.map { $0.distance(from: h) < 300 } }) == true {
            sentETA = nil; arrived = false
        }
    }

    private var who: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { return n }
        return Leaderboard.shared.myName.isEmpty ? "Ton proche" : Leaderboard.shared.myName
    }

    private func send(_ text: String) {
        lastMessage = text
        guard let url = URL(string: "https://ntfy.sh/\(target)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Trajet gyroroue", forHTTPHeaderField: "Title")
        req.setValue("house", forHTTPHeaderField: "Tags")
        if let live = LiveShare.shared.link, LiveShare.shared.active { req.setValue(live.absoluteString, forHTTPHeaderField: "Click") }
        req.httpBody = text.data(using: .utf8)
        URLSession.shared.dataTask(with: req).resume()
    }
}

struct HeadingHomeView: View {
    @ObservedObject private var h = HeadingHome.shared

    var body: some View {
        List {
            Section {
                Toggle("Prévenir quand je rentre", isOn: $h.enabled)
                TextField("Ton prénom (dans le message)", text: $h.name)
                TextField("Sujet ntfy du proche (vide = contact d'urgence)", text: $h.topic)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                if ReturnHome.shared.home == nil {
                    Label("Définis d'abord ta maison dans « Retour à la maison »", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.gold)
                }
                if let m = h.lastMessage { LabeledContent("Dernier message", value: m) }
            } footer: {
                Text("Quand l'appli voit que tu te rapproches de la maison (au moins 400 m en 3 minutes, à plus d'1 km), elle envoie l'heure d'arrivée à ton proche par l'appli gratuite ntfy, puis une mise à jour en cas de retard de plus de 5 min, et « bien arrivé » à la fin. Ton proche s'abonne au sujet dans ntfy.")
            }
        }
        .themedList()
        .navigationTitle("« Je rentre »")
    }
}

// MARK: - Groupe qui s'étire (sortie de groupe en direct)

final class GroupStretch {
    static let shared = GroupStretch()
    private var lastWarn: [String: Date] = [:]
    static var gap: Double { UserDefaults.standard.object(forKey: "groupGap") as? Double ?? 400 }

    func evaluate(_ members: [GroupMember]) {
        guard let me = TripRecorder.shared.lastLocation, me.course >= 0, me.speed > 2,
              BLEManager.shared.state == .connected else { return }
        let now = Date()
        let fresh = members.filter { now.timeIntervalSince($0.lastSeen) < 60 }
        guard !fresh.isEmpty else { return }
        var behind: [(GroupMember, Double)] = [], ahead: [(GroupMember, Double)] = []
        for m in fresh {
            let loc = CLLocation(latitude: m.lat, longitude: m.lon)
            let d = me.distance(from: loc)
            guard d > Self.gap else { continue }
            let bearing = HazardReporter.bearing(from: me.coordinate, to: m.coordinate)
            var diff = abs(bearing - me.course); if diff > 180 { diff = 360 - diff }
            if diff > 120 { behind.append((m, d)) } else if diff < 60 { ahead.append((m, d)) }
        }
        // Je suis devant : quelqu'un décroche derrière
        if let (m, d) = behind.max(by: { $0.1 < $1.1 }), due("b-\(m.name)") {
            VoiceAnnouncer.shared.speak("\(m.name) est à \(Int(d / 50) * 50) mètres derrière, ralentis.", urgent: true)
        }
        // Je suis derrière tout le groupe : direction prise par le groupe
        if behind.isEmpty, ahead.count == fresh.count, let (m, d) = ahead.min(by: { $0.1 < $1.1 }), due("a-group") {
            let dir = Self.direction(HazardReporter.bearing(from: me.coordinate, to: m.coordinate))
            VoiceAnnouncer.shared.speak("Le groupe est à \(Int(d / 50) * 50) mètres devant, direction \(dir).", urgent: true)
        }
    }

    private func due(_ key: String) -> Bool {
        if let l = lastWarn[key], Date().timeIntervalSince(l) < 120 { return false }
        lastWarn[key] = Date()
        return true
    }

    static func direction(_ b: Double) -> String {
        ["nord", "nord-est", "est", "sud-est", "sud", "sud-ouest", "ouest", "nord-ouest"][Int((b + 22.5) / 45) % 8]
    }
}

// MARK: - Phare automatique en tunnel

/// En journée, quand le GPS décroche d'un coup en roulant (tunnel, parking souterrain) :
/// phare allumé ; il s'éteint 5 s après le retour du GPS (si c'est l'appli qui l'avait allumé).
final class TunnelLight {
    static let shared = TunnelLight()
    private var turnedOn = false
    private var gpsBackSince: Date?
    private var lostSince: Date?

    static var enabled: Bool { UserDefaults.standard.object(forKey: "tunnelLight") as? Bool ?? true }

    func ingest(_ d: WheelData, manager: BLEManager) {
        guard Self.enabled, manager.supportsLight else { return }
        let now = Date()
        let loc = TripRecorder.shared.lastLocation
        let gpsOK = loc.map { now.timeIntervalSince($0.timestamp) < 4 && $0.horizontalAccuracy < 40 } ?? false
        let dark = loc.map { SolarTimes.isDark(location: CLLocationLike(lat: $0.coordinate.latitude, lon: $0.coordinate.longitude)) } ?? false
        if !gpsOK && abs(d.speed) > 8 && !dark && loc != nil {
            gpsBackSince = nil
            if lostSince == nil { lostSince = now }
            if !turnedOn, let l = lostSince, now.timeIntervalSince(l) >= 3 {
                turnedOn = true
                manager.setLight(.on)
            }
        } else if gpsOK {
            lostSince = nil
            if turnedOn {
                if gpsBackSince == nil { gpsBackSince = now }
                if let b = gpsBackSince, now.timeIntervalSince(b) >= 5 {
                    turnedOn = false
                    gpsBackSince = nil
                    if !dark { manager.setLight(.off) }
                }
            }
        }
    }
}
