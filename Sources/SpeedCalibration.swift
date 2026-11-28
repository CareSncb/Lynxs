import CoreLocation
import SwiftUI

// MARK: - Calibrage de la vitesse par GPS (25 km/h RÉELS)

/// Compare, en roulant à vitesse stable, la vitesse GPS à celle annoncée par la roue.
/// Le facteur (GPS / roue) corrige le bridage : une roue qui affiche 25 alors qu'elle roule
/// à 27 réels sera bridée à 23 « roue » pour rester à 25 réels.
final class SpeedCalibration: ObservableObject {
    static let shared = SpeedCalibration()

    @Published private(set) var liveRatio: Double?
    @Published private(set) var samples: [Double] = []
    private var recentSpeeds: [(Date, Double)] = []
    private var lastSample = Date.distantPast
    private var wheelID: String?

    static let needed = 60

    func ingest(_ d: WheelData, manager: BLEManager) {
        let now = Date()
        if wheelID != manager.currentWheelID { samples = []; wheelID = manager.currentWheelID }
        let speed = abs(d.speed)
        recentSpeeds.append((now, speed))
        recentSpeeds.removeAll { now.timeIntervalSince($0.0) > 3 }
        guard speed >= 12, now.timeIntervalSince(lastSample) >= 1,
              let loc = TripRecorder.shared.lastLocation,
              now.timeIntervalSince(loc.timestamp) < 2,
              loc.horizontalAccuracy > 0, loc.horizontalAccuracy <= 12,
              loc.speed > 0, loc.speedAccuracy >= 0, loc.speedAccuracy <= 0.6 else { return }
        // Vitesse stable sur 3 s (sinon le décalage GPS fausse la mesure)
        let vs = recentSpeeds.map(\.1)
        guard let mn = vs.min(), let mx = vs.max(), mx - mn < 1.2 else { return }
        let gps = loc.speed * 3.6
        let ratio = gps / speed
        guard ratio > 0.8, ratio < 1.25 else { return }
        lastSample = now
        liveRatio = ratio
        samples.append(ratio)
        if samples.count > 400 { samples.removeFirst(samples.count - 400) }
        if samples.count >= Self.needed, samples.count % 20 == 0, let id = manager.currentWheelID {
            let m = Self.median(samples)
            ProfileStore.shared.update(id) { p in
                p.speedFactor = m
                p.speedFactorSamples = (p.speedFactorSamples ?? 0) + 20
            }
        }
    }

    static func median(_ xs: [Double]) -> Double {
        let s = xs.sorted()
        return s.isEmpty ? 1 : (s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2)
    }

    func reset(manager: BLEManager) {
        samples = []
        liveRatio = nil
        if let id = manager.currentWheelID {
            ProfileStore.shared.update(id) { p in p.speedFactor = nil; p.speedFactorSamples = nil }
        }
    }
}

struct SpeedCalibrationView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var cal = SpeedCalibration.shared

    private var factor: Double? { ble.currentWheelID.flatMap { ProfileStore.shared.profile($0)?.speedFactor } }

    var body: some View {
        List {
            Section {
                if let f = factor {
                    let pct = (f - 1) * 100
                    LabeledContent("Écart mesuré", value: String(format: "%+.1f %%", pct))
                    Text(pct > 0.5 ? String(format: "La roue sous-estime sa vitesse : à 25 km/h affichés, tu roules à %.1f km/h réels.", 25 * f)
                         : (pct < -0.5 ? String(format: "La roue surestime sa vitesse : à 25 km/h affichés, tu roules à %.1f km/h réels.", 25 * f)
                            : "La vitesse de la roue est juste."))
                        .font(.callout)
                    LabeledContent("Bridage envoyé à la roue", value: "\(ble.restrictedTarget) km/h → 25 km/h réels")
                } else {
                    Text("Pas encore de calibrage pour cette roue.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Résultat")
            }
            Section {
                ProgressView(value: Double(min(cal.samples.count, SpeedCalibration.needed)), total: Double(SpeedCalibration.needed))
                    .tint(Theme.accent)
                Text("\(min(cal.samples.count, SpeedCalibration.needed)) / \(SpeedCalibration.needed) mesures")
                    .font(.caption.monospacedDigit())
                if let r = cal.liveRatio {
                    Text(String(format: "Dernière mesure : GPS = roue × %.3f", r)).font(.caption).foregroundStyle(.secondary)
                }
                Button("Recommencer le calibrage", role: .destructive) { cal.reset(manager: ble) }
            } header: {
                Text("Mesure en cours")
            } footer: {
                Text("Roule à vitesse stable (au moins 12 km/h), en ligne droite, à ciel ouvert, pendant 2 à 3 minutes. La mesure se fait toute seule et s'affine à chaque sortie. Le bridage n'est jamais réglé au-dessus de 25 km/h.")
            }
        }
        .themedList()
        .navigationTitle("Calibrage GPS")
    }
}
