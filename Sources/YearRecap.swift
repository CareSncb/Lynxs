import SwiftUI

// MARK: - « Ton année en gyroroue » (images à partager en story)

struct YearStats {
    var year: Int
    var km: Double
    var rides: Int
    var days: Int
    var hours: Double
    var longest: Trip?
    var maxSpeed: Double
    var bestMonth: (String, Double)?
    var favoriteWeekday: String?
    var bestStreak: Int
    var energyKWh: Double
    var co2Kg: Double { km * 0.12 }           // vs voiture moyenne (≈ 120 g/km)
    var savedEuros: Double { km * 0.10 }      // carburant économisé (≈ 6,5 L/100 km)

    static func compute(year: Int) -> YearStats {
        let cal = Calendar.current
        let trips = TripStore.shared.trips.filter { cal.component(.year, from: $0.start) == year }
        let days = Set(trips.map { cal.startOfDay(for: $0.start) })
        var months: [Int: Double] = [:]
        var weekdays: [Int: Int] = [:]
        for t in trips {
            months[cal.component(.month, from: t.start), default: 0] += t.distance
            weekdays[cal.component(.weekday, from: t.start), default: 0] += 1
        }
        let fmt = DateFormatter(); fmt.locale = Locale(identifier: "fr_BE")
        let bm = months.max { $0.value < $1.value }.map { (fmt.standaloneMonthSymbols[$0.key - 1].capitalized, $0.value) }
        let wd = weekdays.max { $0.value < $1.value }.map { fmt.standaloneWeekdaySymbols[$0.key - 1] }
        return YearStats(year: year,
                         km: trips.reduce(0) { $0 + $1.distance },
                         rides: trips.count,
                         days: days.count,
                         hours: trips.reduce(0) { $0 + ($1.rideSeconds ?? $1.end.timeIntervalSince($1.start)) } / 3600,
                         longest: trips.max { $0.distance < $1.distance },
                         maxSpeed: trips.map(\.maxSpeed).max() ?? 0,
                         bestMonth: bm, favoriteWeekday: wd,
                         bestStreak: Streak.best(in: days),
                         energyKWh: trips.reduce(0) { $0 + ($1.energyWh ?? 0) } / 1000)
    }
}

/// Séries de jours consécutifs à rouler.
enum Streak {
    static func best(in days: Set<Date>) -> Int {
        let cal = Calendar.current
        var best = 0, run = 0
        var prev: Date?
        for d in days.sorted() {
            if let p = prev, cal.dateComponents([.day], from: p, to: d).day == 1 { run += 1 } else { run = 1 }
            best = max(best, run)
            prev = d
        }
        return best
    }

    /// Série en cours (aujourd'hui ou hier compris).
    static func current(trips: [Trip]) -> Int {
        let cal = Calendar.current
        let days = Set(trips.map { cal.startOfDay(for: $0.start) })
        var day = cal.startOfDay(for: Date())
        if !days.contains(day) { day = cal.date(byAdding: .day, value: -1, to: day) ?? day }
        var n = 0
        while days.contains(day) {
            n += 1
            day = cal.date(byAdding: .day, value: -1, to: day) ?? day
        }
        return n
    }
}

/// Une carte au format story (9:16).
struct RecapCard: View {
    var icon: String
    var big: String
    var caption: String
    var detail: String
    var year: Int

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.08, green: 0.05, blue: 0.04), Color(red: 0.25, green: 0.08, blue: 0.03)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Theme.accent.opacity(0.45), .clear], center: .center, startRadius: 10, endRadius: 520)
            VStack(spacing: 28) {
                Text("MON ANNÉE \(String(year)) EN GYROROUE")
                    .font(.system(size: 34, weight: .heavy, design: .rounded)).foregroundStyle(Theme.gold)
                    .multilineTextAlignment(.center)
                Spacer()
                Image(systemName: icon).font(.system(size: 120, weight: .bold)).foregroundStyle(Theme.brandGradient)
                Text(big).font(.system(size: 150, weight: .black, design: .rounded)).foregroundStyle(.white)
                    .minimumScaleFactor(0.3).lineLimit(1)
                Text(caption).font(.system(size: 48, weight: .bold, design: .rounded)).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text(detail).font(.system(size: 34, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                Spacer()
                HStack(spacing: 14) {
                    Image("Logo").resizable().scaledToFit().frame(height: 70)
                    Text(Business.name).font(.system(size: 36, weight: .bold)).foregroundStyle(.white)
                }
            }
            .padding(70)
        }
        .frame(width: 1080, height: 1920)
    }
}

struct YearRecapView: View {
    @State private var year = Calendar.current.component(.year, from: Date())
    @State private var images: [UIImage] = []

    private var years: [Int] {
        let cal = Calendar.current
        let ys = Set(TripStore.shared.trips.map { cal.component(.year, from: $0.start) })
        return ys.isEmpty ? [year] : ys.sorted(by: >)
    }

    private func cards(_ s: YearStats) -> [RecapCard] {
        var c: [RecapCard] = [
            RecapCard(icon: "road.lanes", big: String(format: "%.0f", s.km), caption: "kilomètres parcourus",
                      detail: "\(s.rides) trajets sur \(s.days) jours · \(Int(s.hours)) h en selle", year: s.year),
            RecapCard(icon: "leaf.fill", big: String(format: "%.0f kg", s.co2Kg), caption: "de CO₂ évités",
                      detail: String(format: "≈ %.0f € de carburant économisés · %.0f kWh consommés", s.savedEuros, s.energyKWh), year: s.year),
            RecapCard(icon: "flame.fill", big: "\(s.bestStreak)", caption: s.bestStreak > 1 ? "jours d'affilée" : "jour d'affilée",
                      detail: "ma plus longue série" + (s.favoriteWeekday.map { " · jour préféré : \($0)" } ?? ""), year: s.year),
        ]
        if let l = s.longest {
            c.append(RecapCard(icon: "point.topleft.down.to.point.bottomright.curvepath.fill",
                               big: String(format: "%.0f km", l.distance), caption: "ma plus longue sortie",
                               detail: l.start.formatted(date: .long, time: .omitted), year: s.year))
        }
        if let m = s.bestMonth {
            c.append(RecapCard(icon: "calendar", big: m.0, caption: "mon meilleur mois",
                               detail: String(format: "%.0f km", m.1), year: s.year))
        }
        return c
    }

    var body: some View {
        let s = YearStats.compute(year: year)
        List {
            Section {
                Picker("Année", selection: $year) { ForEach(years, id: \.self) { Text(String($0)).tag($0) } }
                if s.rides == 0 {
                    Text("Aucun trajet enregistré cette année.").foregroundStyle(.secondary)
                } else {
                    LabeledContent("Distance", value: String(format: "%.0f km", s.km))
                    LabeledContent("Trajets", value: "\(s.rides)")
                    LabeledContent("Jours roulés", value: "\(s.days)")
                    LabeledContent("Plus longue série", value: "\(s.bestStreak) jour(s)")
                    LabeledContent("CO₂ évité", value: String(format: "%.0f kg", s.co2Kg))
                }
            }
            if s.rides > 0 {
                Section {
                    ScrollView(.horizontal) {
                        HStack(spacing: 12) {
                            ForEach(images.indices, id: \.self) { i in
                                Image(uiImage: images[i]).resizable().scaledToFit().frame(height: 300)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                    if !images.isEmpty {
                        ShareLink(items: images.map { Image(uiImage: $0) }, preview: { _ in
                            SharePreview("Mon année en gyroroue", image: Image(systemName: "sparkles"))
                        }) {
                            Label("Partager les \(images.count) images (story)", systemImage: "square.and.arrow.up")
                        }
                    }
                } header: {
                    Text("Images à partager")
                }
            }
        }
        .themedList()
        .navigationTitle("Ton année")
        .task(id: year) { render(s) }
    }

    @MainActor
    private func render(_ s: YearStats) {
        images = cards(s).compactMap { card in
            let r = ImageRenderer(content: card)
            r.scale = 1
            return r.uiImage
        }
    }
}
