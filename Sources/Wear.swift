import Charts
import SwiftUI

// MARK: - Détection d'usure anormale (pneu dégonflé, roulement, moteur)
//
// À vitesse égale, une roue en bon état consomme toujours à peu près la même énergie par km.
// On apprend la consommation de référence de la roue (Wh/km selon la vitesse moyenne) sur
// ses premiers trajets, puis on compare les derniers trajets à cette référence.

enum WearMonitor {
    struct Point: Identifiable { var id: UUID; var date: Date; var speed: Double; var whPerKm: Double; var ratio: Double? }
    struct Result {
        var points: [Point]
        var baselineCount: Int
        var recentRatio: Double?
        var verdict: (String, Color)
    }

    static func usable(_ wheel: String?) -> [Trip] {
        TripStore.shared.trips
            .filter { ($0.wheelName == wheel || wheel == nil) && $0.distance >= 2 && ($0.energyWh ?? 0) > 5 && ($0.rideSeconds ?? 0) > 300 }
            .sorted { $0.start < $1.start }
    }

    static func analyze(wheelName: String?) -> Result {
        let trips = usable(wheelName)
        let base = Array(trips.prefix(12))
        guard base.count >= 6 else {
            return Result(points: [], baselineCount: base.count, recentRatio: nil,
                          verdict: ("Pas assez de trajets (\(base.count)/6 de plus de 2 km)", .secondary))
        }
        func speed(_ t: Trip) -> Double { t.distance / ((t.rideSeconds ?? 1) / 3600) }
        func wh(_ t: Trip) -> Double { (t.energyWh ?? 0) / t.distance }
        // Régression linéaire Wh/km = a + b × vitesse
        let xs = base.map(speed), ys = base.map(wh)
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        let sxx = zip(xs, xs).map { ($0 - mx) * ($1 - mx) }.reduce(0, +)
        let sxy = zip(xs, ys).map { ($0 - mx) * ($1 - my) }.reduce(0, +)
        let b = sxx > 0 ? sxy / sxx : 0
        let a = my - b * mx
        func expected(_ v: Double) -> Double { max(1, a + b * v) }
        let points = trips.map { t in
            Point(id: t.id, date: t.start, speed: speed(t), whPerKm: wh(t), ratio: wh(t) / expected(speed(t)))
        }
        let recent = trips.count > base.count ? Array(points.suffix(min(6, trips.count - base.count))) : []
        guard recent.count >= 3 else {
            return Result(points: points, baselineCount: base.count, recentRatio: nil,
                          verdict: ("Référence apprise — comparaison après 3 nouveaux trajets", .secondary))
        }
        let ratios = recent.compactMap(\.ratio).sorted()
        let med = ratios[ratios.count / 2]
        let verdict: (String, Color)
        if med > 1.3 { verdict = ("Consommation anormale : à faire contrôler", Theme.ember) }
        else if med > 1.15 { verdict = ("Consommation en hausse : vérifie la pression du pneu", Theme.gold) }
        else { verdict = ("Normale", .green) }
        return Result(points: points, baselineCount: base.count, recentRatio: med, verdict: verdict)
    }

    /// Notification au plus une fois par semaine si l'usure est anormale.
    static func check(wheelName: String?) {
        guard let name = wheelName else { return }
        let r = analyze(wheelName: name)
        guard let ratio = r.recentRatio, ratio > 1.15 else { return }
        let key = "wearNotified.\(name)"
        let last = UserDefaults.standard.double(forKey: key)
        guard Date().timeIntervalSince1970 - last > 7 * 86400 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        SafetyMonitor.shared.notify(title: "Usure à vérifier — \(name)",
                                    body: String(format: "La roue consomme %.0f %% de plus que d'habitude à vitesse égale. Vérifie la pression du pneu ; si elle est bonne, fais contrôler roulements et moteur chez %@.", (ratio - 1) * 100, Business.name))
    }
}

struct WearView: View {
    @EnvironmentObject var ble: BLEManager

    var body: some View {
        let r = WearMonitor.analyze(wheelName: ble.connectedName)
        List {
            Section {
                LabeledContent("État", value: r.verdict.0).foregroundStyle(r.verdict.1)
                if let ratio = r.recentRatio {
                    LabeledContent("Consommation récente", value: String(format: "%+.0f %% vs référence", (ratio - 1) * 100))
                }
                LabeledContent("Trajets de référence", value: "\(r.baselineCount)")
            }
            if !r.points.isEmpty {
                Section("Énergie par km (à vitesse égale)") {
                    Chart(r.points) { p in
                        if let ratio = p.ratio {
                            PointMark(x: .value("Date", p.date), y: .value("Écart", (ratio - 1) * 100))
                                .foregroundStyle(ratio > 1.3 ? Theme.ember : (ratio > 1.15 ? Theme.gold : Theme.accent))
                        }
                        RuleMark(y: .value("Référence", 0)).foregroundStyle(.secondary)
                    }
                    .chartYAxisLabel("% vs référence")
                    .frame(height: 180)
                }
            }
            Section {
                Text("Causes possibles d'une hausse : pneu sous-gonflé (le plus fréquent), pneu usé, roulement fatigué, moteur qui frotte, ou batterie fatiguée. Le froid et le vent augmentent aussi la consommation pendant quelques trajets : seule une hausse qui dure compte.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .themedList()
        .navigationTitle("Usure")
    }
}
