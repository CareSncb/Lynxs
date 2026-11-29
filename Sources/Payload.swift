import SwiftUI

// MARK: - Poids embarqué estimé
//
// Pour accélérer, le moteur doit fournir une force proportionnelle à la masse totale
// (roue + pilote + sac). Le courant moteur (courant de phase) est proportionnel à cette force.
// En roulant, on mesure la pente « courant ↔ accélération » : plus elle est forte, plus c'est lourd.
// Un calibrage seul, sans sac, avec ton poids, sert de référence ; ensuite l'appli estime
// les kilos en plus à chaque sortie.

final class PayloadEstimator: ObservableObject {
    static let shared = PayloadEstimator()

    @AppStorage("riderWeight") var riderWeight = 75.0
    @AppStorage("wheelWeight") var wheelWeight = 30.0
    @AppStorage("payloadAlerts") var alerts = true
    @Published private(set) var extraKg: Double?
    @Published private(set) var samples = 0
    @Published private(set) var calibrating = false
    @Published private(set) var quality: Double = 0           // r² de la régression

    private var pts: [(a: Double, i: Double)] = []
    private var last: (t: Date, v: Double)?
    private var wheelID: String?
    private var announced = false
    private static let needed = 60

    /// Consommation ×(masse actuelle / masse de référence), limité à +40 %.
    var consumptionFactor: Double {
        guard let x = extraKg, x > 5 else { return 1 }
        let ref = riderWeight + wheelWeight
        return min(1.4, (ref + x * 0.8) / ref)        // 80 % : la résistance au roulement ne suit pas tout à fait la masse
    }

    /// Marge de sécurité avancée (points) quand la charge est lourde.
    var extraMargin: Double { (extraKg ?? 0) >= 15 ? 5 : 0 }

    func startCalibration() {
        pts = []; samples = 0; calibrating = true
    }

    func ingest(_ d: WheelData, manager: BLEManager) {
        let now = Date()
        if wheelID != manager.currentWheelID {
            wheelID = manager.currentWheelID
            pts = []; samples = 0; extraKg = nil; announced = false; quality = 0
        }
        let v = abs(d.speed) / 3.6
        defer { last = (now, v) }
        guard let l = last else { return }
        let dt = now.timeIntervalSince(l.t)
        guard dt > 0.08, dt < 0.6 else { return }
        let a = (v - l.v) / dt                                    // m/s²
        // Plage utile : 6–25 km/h, accélérations franches, pas de freinage
        guard abs(d.speed) >= 6, abs(d.speed) <= 25, a > -0.3, a < 3 else { return }
        let i = abs(d.phaseCurrent)
        guard i > 0.5 else { return }
        pts.append((a, i))
        if pts.count > 400 { pts.removeFirst(pts.count - 400) }
        samples = pts.count
        guard pts.count >= Self.needed, pts.count % 10 == 0, let (beta, r2) = Self.slope(pts) else { return }
        quality = r2
        guard r2 > 0.35, beta > 0 else { return }
        let ref = riderWeight + wheelWeight
        if calibrating {
            if pts.count >= 120 {
                calibrating = false
                if let id = wheelID { ProfileStore.shared.update(id) { $0.payloadBetaCal = beta; $0.payloadMassCal = ref } }
                extraKg = 0
                VoiceAnnouncer.shared.speak("Calibrage du poids terminé")
            }
            return
        }
        guard let id = wheelID, let p = ProfileStore.shared.profile(id), let bc = p.payloadBetaCal, let mc = p.payloadMassCal else { return }
        let mass = beta / bc * mc
        let extra = max(0, mass - ref)
        extraKg = extraKg.map { $0 * 0.7 + extra * 0.3 } ?? extra
        if alerts, !announced, let x = extraKg, x >= 15, pts.count >= 100 {
            announced = true
            VoiceAnnouncer.shared.speak(String(format: "Charge lourde, environ %.0f kilos en plus : réserve de puissance réduite, freine plus tôt.", x), urgent: true)
        }
    }

    /// Régression linéaire courant = α + β × accélération. Renvoie (β, r²).
    static func slope(_ p: [(a: Double, i: Double)]) -> (Double, Double)? {
        let n = Double(p.count)
        let ma = p.map(\.a).reduce(0, +) / n, mi = p.map(\.i).reduce(0, +) / n
        var sxx = 0.0, sxy = 0.0, syy = 0.0
        for x in p { sxx += (x.a - ma) * (x.a - ma); sxy += (x.a - ma) * (x.i - mi); syy += (x.i - mi) * (x.i - mi) }
        // Il faut des accélérations variées pour une mesure fiable
        guard sxx / n > 0.04, syy > 0 else { return nil }
        let b = sxy / sxx
        return (b, (sxy * sxy) / (sxx * syy))
    }
}

struct PayloadView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var est = PayloadEstimator.shared

    private var calibrated: Bool { ble.currentWheelID.flatMap { ProfileStore.shared.profile($0)?.payloadBetaCal } != nil }

    var body: some View {
        List {
            Section {
                if !calibrated {
                    Text("Pas encore calibré pour cette roue.").foregroundStyle(.secondary)
                } else if let x = est.extraKg {
                    LabeledContent("Charge en plus estimée", value: x < 5 ? "aucune" : String(format: "≈ %.0f kg", x))
                    if x >= 5 {
                        LabeledContent("Autonomie", value: String(format: "−%.0f %%", (1 - 1 / est.consumptionFactor) * 100))
                    }
                    if x >= 15 { Label("Charge lourde : alarmes de marge avancées de 5 points", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.gold) }
                } else {
                    Text("Mesure en cours : roule normalement quelques minutes.").foregroundStyle(.secondary)
                }
                ProgressView(value: Double(min(est.samples, 100)), total: 100).tint(Theme.accent)
                Text("\(est.samples) mesures · fiabilité \(Int(est.quality * 100)) %").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } header: {
                Text("Maintenant")
            }
            Section {
                Stepper(String(format: "Ton poids : %.0f kg", est.riderWeight), value: $est.riderWeight, in: 30...160)
                Stepper(String(format: "Poids de la roue : %.0f kg", est.wheelWeight), value: $est.wheelWeight, in: 10...70)
                Button {
                    est.startCalibration()
                } label: {
                    Label(est.calibrating ? "Calibrage en cours… roule 3 à 5 min" : "Calibrer (je roule seul, sans sac)", systemImage: "scope")
                }
                .disabled(est.calibrating)
                Toggle("Prévenir si la charge est lourde", isOn: $est.alerts)
            } header: {
                Text("Calibrage")
            } footer: {
                Text("Pour calibrer : sans sac, sur du plat, roule normalement avec quelques accélérations. Ensuite, à chaque sortie, l'appli compare l'effort du moteur pour accélérer et en déduit les kilos en plus (sac, courses, enfant sur les épaules…). Précision de l'ordre de ±5 kg : c'est une indication.")
            }
        }
        .themedList()
        .navigationTitle("Poids embarqué")
    }
}
