import Charts
import SwiftUI

// MARK: - Vrai pourcentage de batterie (comptage d'énergie)
//
// Le % envoyé par la roue est calculé sur la tension : il plonge en côte et remonte à l'arrêt.
// Ici : à l'arrêt (courant nul depuis 20 s), on lit la tension « au repos », qui donne le vrai
// niveau de charge (courbe des cellules lithium). En roulant, on retire l'énergie réellement
// consommée (tension × courant batterie). La capacité du pack (Wh) est apprise toute seule
// entre deux arrêts éloignés.

final class BatteryGauge: ObservableObject {
    static let shared = BatteryGauge()

    @Published private(set) var percent: Double?
    @Published private(set) var capacityWh: Double?
    @Published private(set) var remainingWh: Double?

    private var wheelID: String?
    private var usedWh = 0.0                         // énergie nette depuis la connexion
    private var anchor: (soc: Double, used: Double)?
    private var restSince: Date?
    private var lastTick = Date.distantPast

    /// Tension au repos d'une cellule lithium (NMC) → niveau de charge 0…1.
    static func soc(perCell v: Double) -> Double {
        let table: [(Double, Double)] = [(3.00, 0), (3.30, 0.04), (3.45, 0.09), (3.55, 0.16), (3.62, 0.25), (3.68, 0.35),
                                         (3.74, 0.45), (3.80, 0.55), (3.87, 0.65), (3.94, 0.74), (4.01, 0.82),
                                         (4.08, 0.90), (4.14, 0.96), (4.20, 1.0)]
        if v <= table.first!.0 { return 0 }
        if v >= table.last!.0 { return 1 }
        for i in 1..<table.count where v <= table[i].0 {
            let (v0, s0) = table[i - 1], (v1, s1) = table[i]
            return s0 + (v - v0) / (v1 - v0) * (s1 - s0)
        }
        return 1
    }

    func ingest(_ d: WheelData, manager: BLEManager) {
        let now = Date()
        if wheelID != manager.currentWheelID {
            wheelID = manager.currentWheelID
            usedWh = 0; anchor = nil; restSince = nil; percent = nil
            capacityWh = wheelID.flatMap { ProfileStore.shared.profile($0)?.capacityWh }
        }
        let dt = lastTick == .distantPast ? 0 : min(2, now.timeIntervalSince(lastTick))
        lastTick = now
        guard let power = d.power, manager.cellCount > 0, d.voltage > 10 else { percent = nil; return }
        if ChargeAssistant.shared.charging { anchor = nil; restSince = nil; percent = nil; return }
        usedWh += power * dt / 3600

        let cells = Double(manager.cellCount)
        let resting = abs(d.speed) < 1 && abs(power / max(1, d.voltage)) < 0.8
        if resting {
            if restSince == nil { restSince = now }
            if let s = restSince, now.timeIntervalSince(s) >= 20 {
                let soc = Self.soc(perCell: d.voltage / cells)
                learnCapacity(newSoc: soc)
                anchor = (soc, usedWh)
            }
        } else {
            restSince = nil
        }

        guard let a = anchor else { percent = nil; return }
        if let cap = capacityWh, cap > 50 {
            let soc = max(0, min(1, a.soc - (usedWh - a.used) / cap))
            percent = soc * 100
            remainingWh = soc * cap
        } else {
            // Capacité pas encore apprise : à l'arrêt seulement (valeur sûre)
            percent = restSince != nil ? a.soc * 100 : nil
            remainingWh = nil
        }
    }

    /// Entre deux mesures au repos espacées d'au moins 15 % : capacité = énergie / écart.
    private func learnCapacity(newSoc: Double) {
        guard let a = anchor, let id = wheelID else { return }
        let dSoc = a.soc - newSoc, wh = usedWh - a.used
        guard dSoc >= 0.15, wh > 20 else { return }
        let measured = wh / dSoc
        guard measured > 100, measured < 10_000 else { return }
        let cap = capacityWh.map { $0 * 0.7 + measured * 0.3 } ?? measured
        capacityWh = cap
        ProfileStore.shared.update(id) { $0.capacityWh = cap }
    }
}

// MARK: - Vitesse la plus économe

enum EcoSpeed {
    struct Bin: Identifiable { var id: Int { speed }; var speed: Int; var whPerKm: Double; var seconds: Int }

    /// Consommation (Wh/km) par tranche de 2 km/h, à partir des relevés des trajets.
    static func bins(wheelName: String?) -> [Bin] {
        var wh: [Int: Double] = [:], km: [Int: Double] = [:], secs: [Int: Int] = [:]
        for t in TripStore.shared.trips.prefix(150) where wheelName == nil || t.wheelName == wheelName {
            let s = t.samples
            guard s.count > 10 else { continue }
            for i in 1..<s.count {
                let dt = s[i].t - s[i - 1].t
                guard dt > 0.3, dt < 3, s[i].speed >= 6 else { continue }
                // Vitesse stable uniquement (pas les accélérations)
                guard abs(s[i].speed - s[i - 1].speed) < 1.5 else { continue }
                let p = s[i].voltage * s[i].current
                guard p > -200, p < 6000 else { continue }
                let b = Int(s[i].speed / 2) * 2
                wh[b, default: 0] += p * dt / 3600
                km[b, default: 0] += s[i].speed * dt / 3600
                secs[b, default: 0] += Int(dt)
            }
        }
        return wh.keys.sorted().compactMap { b in
            guard let k = km[b], k > 0.3, (secs[b] ?? 0) >= 60 else { return nil }
            return Bin(speed: b, whPerKm: max(0, wh[b]! / k), seconds: secs[b] ?? 0)
        }
    }

    static func best(_ bins: [Bin]) -> Bin? { bins.filter { $0.speed >= 12 }.min { $0.whPerKm < $1.whPerKm } }
}

struct EcoSpeedView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var gauge = BatteryGauge.shared
    @State private var bins: [EcoSpeed.Bin] = []
    @State private var distance = 15.0
    @State private var reserve = 15.0

    var body: some View {
        List {
            Section {
                if let p = gauge.percent {
                    LabeledContent("Batterie réelle", value: String(format: "%.0f %%", p))
                } else {
                    Text("Le vrai pourcentage s'affiche après 20 s à l'arrêt, roue connectée.").font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("Batterie annoncée par la roue", value: ble.state == .connected ? String(format: "%.0f %%", ble.data.batteryPercent) : "—")
                LabeledContent("Capacité apprise du pack", value: gauge.capacityWh.map { String(format: "%.0f Wh", $0) } ?? "en cours d'apprentissage")
            } header: {
                Text("Batterie")
            } footer: {
                Text("Le pourcentage de la roue suit la tension : il chute en côte et remonte à l'arrêt. Le vrai pourcentage compte l'énergie réellement consommée. La capacité du pack s'apprend toute seule après une sortie qui vide au moins 15 % de la batterie.")
            }

            if bins.isEmpty {
                Text("Roule encore un peu à différentes vitesses : il faut au moins une minute de roulage stable par vitesse.")
                    .foregroundStyle(.secondary)
            } else {
                Section("Consommation selon la vitesse") {
                    Chart(bins) { b in
                        BarMark(x: .value("km/h", b.speed), y: .value("Wh/km", b.whPerKm))
                            .foregroundStyle(b.speed == EcoSpeed.best(bins)?.speed ? Color.green : Theme.accent)
                    }
                    .chartXAxisLabel("km/h").chartYAxisLabel("Wh/km")
                    .frame(height: 180)
                    if let b = EcoSpeed.best(bins) {
                        Label(String(format: "Vitesse la plus économe : %d–%d km/h (%.0f Wh/km)", b.speed, b.speed + 2, b.whPerKm),
                              systemImage: "leaf.fill").foregroundStyle(.green)
                    }
                }
                Section {
                    Stepper(String(format: "Distance à parcourir : %.0f km", distance), value: $distance, in: 1...150)
                    Stepper(String(format: "Réserve à l'arrivée : %.0f %%", reserve), value: $reserve, in: 0...50, step: 5)
                    if let rem = remainingWh {
                        ForEach(bins.filter { $0.speed >= 12 }) { b in
                            let arrival = (rem - b.whPerKm * distance) / capacity * 100
                            HStack {
                                Text("\(b.speed)–\(b.speed + 2) km/h")
                                Spacer()
                                Text(arrival >= reserve ? String(format: "arrivée à %.0f %%", arrival) : "pas assez ✗")
                                    .foregroundStyle(arrival >= reserve ? .green : Theme.ember)
                                    .monospacedDigit()
                            }
                        }
                        if let fastest = bins.filter({ $0.speed >= 12 && (rem - $0.whPerKm * distance) / capacity * 100 >= reserve }).max(by: { $0.speed < $1.speed }) {
                            Label("Roule au plus à \(fastest.speed + 2) km/h pour arriver avec \(Int(reserve)) % ou plus.", systemImage: "flag.checkered")
                                .font(.callout.bold())
                        }
                    } else {
                        Text("Connecte la roue pour calculer avec sa batterie actuelle.").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Pour arriver à destination")
                }
            }
        }
        .themedList()
        .navigationTitle("Batterie et vitesse économe")
        .onAppear { bins = EcoSpeed.bins(wheelName: ble.connectedName) }
    }

    /// Énergie restante : jauge réelle si connue, sinon % de la roue × capacité (apprise ou estimée).
    private var capacity: Double {
        gauge.capacityWh ?? Double(max(1, ble.cellCount)) * 3.6 * 6      // ≈ 6 Ah par série si rien d'appris
    }
    private var remainingWh: Double? {
        guard ble.state == .connected else { return nil }
        return gauge.remainingWh ?? capacity * ((gauge.percent ?? ble.data.batteryPercent) / 100)
    }
}
