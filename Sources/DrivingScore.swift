import Charts
import SwiftUI

// MARK: - Score de conduite (par trajet, sur 100)

struct DrivingScore {
    var score: Int
    var harshAccel: Int
    var harshBrake: Int
    var highPWMSeconds: Int
    var overSpeedSeconds: Int
    var tips: [String]

    /// Calcul à partir des échantillons du trajet (≈ 1 par seconde).
    static func compute(_ trip: Trip) -> DrivingScore? {
        let s = trip.samples
        guard s.count >= 30, trip.distance >= 0.5 else { return nil }
        var accel = 0, brake = 0, pwm = 0, over = 0
        for i in 1..<s.count {
            let dt = s[i].t - s[i - 1].t
            guard dt > 0.3, dt < 3 else { continue }
            let a = (s[i].speed - s[i - 1].speed) / dt          // km/h par seconde
            if a > 7 { accel += 1 }
            if a < -9 { brake += 1 }
            if let p = s[i].pwm, p >= 80 { pwm += 1 }
            if s[i].speed > 27 { over += 1 }
        }
        let minutes = max(1, (s.last!.t - s.first!.t) / 60)
        // Pénalités rapportées à la durée du trajet
        var penalty = Double(accel) / minutes * 6 + Double(brake) / minutes * 8
        penalty += Double(pwm) / minutes * 3 + Double(over) / minutes * 2
        let score = Int(max(0, min(100, 100 - penalty)).rounded())
        var tips: [String] = []
        if brake > 0 { tips.append("Anticipe davantage : \(brake) freinage(s) brusque(s). Freiner tôt et progressivement évite les chutes par l'avant.") }
        if accel > 0 { tips.append("\(accel) accélération(s) brutale(s) : accélère plus progressivement, surtout sur sol mouillé.") }
        if pwm > 0 { tips.append("\(pwm) s au-dessus de 80 % de PWM : tu approches la limite de puissance de la roue. Ralentis en montée.") }
        if over > 0 { tips.append("\(over) s au-dessus de 27 km/h : sur la voie publique, la limite est de 25 km/h.") }
        if tips.isEmpty { tips.append("Conduite souple et régulière, bravo !") }
        return DrivingScore(score: score, harshAccel: accel, harshBrake: brake, highPWMSeconds: pwm, overSpeedSeconds: over, tips: tips)
    }

    var color: Color { score >= 85 ? .green : (score >= 65 ? Theme.gold : Theme.ember) }
}

struct DrivingScoreView: View {
    @ObservedObject private var store = TripStore.shared

    private var scored: [(Trip, DrivingScore)] {
        store.trips.prefix(30).compactMap { t in DrivingScore.compute(t).map { (t, $0) } }
    }

    var body: some View {
        let list = scored
        List {
            if list.isEmpty {
                Text("Fais quelques trajets de plus de 500 m pour obtenir ton score de conduite.").foregroundStyle(.secondary)
            } else {
                let avg = list.map(\.1.score).reduce(0, +) / list.count
                Section {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Score moyen").font(.caption).foregroundStyle(.secondary)
                            Text("\(avg)/100").font(.system(size: 48, weight: .heavy, design: .rounded))
                                .foregroundStyle(avg >= 85 ? .green : (avg >= 65 ? Theme.gold : Theme.ember))
                        }
                        Spacer()
                        Image(systemName: avg >= 85 ? "star.circle.fill" : "steeringwheel").font(.system(size: 44)).foregroundStyle(Theme.accent)
                    }
                    Chart(Array(list.reversed().enumerated()), id: \.offset) { i, e in
                        BarMark(x: .value("Trajet", i + 1), y: .value("Score", e.1.score)).foregroundStyle(e.1.color)
                    }
                    .chartYScale(domain: 0...100)
                    .frame(height: 140)
                }
                if let last = list.first {
                    Section("Dernier trajet — \(last.1.score)/100") {
                        ForEach(last.1.tips, id: \.self) { Label($0, systemImage: "lightbulb").font(.callout) }
                    }
                }
                Section("Trajets récents") {
                    ForEach(list, id: \.0.id) { t, sc in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(t.start.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                                Text(String(format: "%.1f km", t.distance)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(sc.score)").font(.title3.bold().monospacedDigit()).foregroundStyle(sc.color)
                        }
                    }
                }
            }
            Section {
                Text("Le score tient compte des accélérations et freinages brusques, du temps passé près de la limite de puissance (PWM) et des dépassements de vitesse, rapportés à la durée du trajet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .themedList()
        .navigationTitle("Score de conduite")
    }
}
