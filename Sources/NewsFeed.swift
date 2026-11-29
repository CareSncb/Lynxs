import BackgroundTasks
import SafariServices
import SwiftUI
import Translation

// MARK: - News gyroroues (nouveautés, rumeurs, firmwares)
//
// L'appli lit directement les flux RSS / Atom publics (sites d'actu, Reddit, forums, YouTube)
// et Google Actualités sur les marques. On garde le titre, la source, la date et un court
// résumé fourni par le flux ; l'article complet s'ouvre sur le site d'origine.
// Rafraîchissement : à l'ouverture, toutes les 30 min quand une roue est connectée
// (l'appli tourne alors en arrière-plan), et par la tâche d'arrière-plan d'iOS.

struct NewsSource: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String
    var enabled = true
    /// Flux généraliste : on ne garde que les articles qui parlent de gyroroues.
    var filterEUC = false
}

struct NewsItem: Codable, Identifiable, Hashable {
    enum Tag: String, Codable, CaseIterable { case recall, rumor, launch, firmware, deal, other
        var label: String {
            switch self {
            case .recall: return "Rappel sécurité"
            case .rumor: return "Rumeur"
            case .launch: return "Nouveau modèle"
            case .firmware: return "Firmware"
            case .deal: return "Promo"
            case .other: return "Actu"
            }
        }
        var color: Color {
            switch self {
            case .recall: return .red
            case .rumor: return .purple
            case .launch: return Theme.ember
            case .firmware: return .blue
            case .deal: return .green
            case .other: return .secondary
            }
        }
    }
    var id: String               // lien de l'article
    var title: String
    var summary: String
    var source: String
    var date: Date
    var tag: Tag
    var brand: String?
    var read = false
    var notified = false
    /// Traduction française (titre et résumé), faite sur l'iPhone.
    var titleFR: String?
    var summaryFR: String?
    var translationFailed: Bool?

    var needsTranslation: Bool { titleFR == nil && translationFailed != true }
    var displayTitle: String { titleFR ?? title }
    var displaySummary: String { summaryFR ?? summary }
}

/// Lecteur RSS 2.0 / Atom minimal.
final class FeedParser: NSObject, XMLParserDelegate {
    struct Raw { var title = "", link = "", summary = "", date = "" }
    private(set) var items: [Raw] = []
    private var current: Raw?
    private var text = ""

    static func parse(_ data: Data) -> [Raw] {
        let p = FeedParser()
        let x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        return p.items
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "item" || name == "entry" { current = Raw() }
        // Atom : <link href="…" rel="alternate"/>
        if name == "link", current != nil, let href = attributes["href"],
           attributes["rel"] == nil || attributes["rel"] == "alternate" {
            current?.link = href
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(data: CDATABlock, encoding: .utf8) ?? "" }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard current != nil else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "title": if current!.title.isEmpty { current!.title = t }
        case "link": if current!.link.isEmpty, !t.isEmpty { current!.link = t }
        case "description", "summary", "media:description", "content":
            if current!.summary.isEmpty { current!.summary = t }
        case "pubDate", "published", "updated", "dc:date":
            if current!.date.isEmpty { current!.date = t }
        case "item", "entry":
            if let c = current, !c.title.isEmpty, !c.link.isEmpty { items.append(c) }
            current = nil
        default: break
        }
    }
}

final class NewsStore: ObservableObject {
    static let shared = NewsStore()
    static let taskID = "be.gyrocare.lynxdash.news"

    @Published private(set) var items: [NewsItem] = []
    @Published var sources: [NewsSource] { didSet { saveSources() } }
    @Published private(set) var loading = false
    @Published private(set) var lastUpdate: Date?
    @AppStorage("newsNotify") var notify = true
    @AppStorage("newsNotifyAll") var notifyAll = false
    /// Robot News Cloudflare (ex. https://lynxdash-news.xxx.workers.dev) : sources lues toutes les 5 min, déjà traduites.
    @AppStorage("newsServer") var server = ""
    @Published private(set) var serverTopic: String?

    var unread: Int { items.filter { !$0.read }.count }

    static let brands = ["Begode", "Gotway", "Leaperkim", "Veteran", "InMotion", "Inmotion", "KingSong", "Kingsong",
                         "Extreme Bull", "ExtremeBull", "Nosfet", "Ninebot", "Segway", "Sherman", "Lynx", "Patton",
                         "Oryx", "Abrams", "Master", "Blitz", "Falcon", "Panther", "Tesla T4", "EX30", "S22", "S16", "S19",
                         "V14", "V13", "V12", "V11", "V9", "P6", "Apex", "Hero", "Commander", "Aero", "Mten", "MCM5", "Shark"]

    static let defaultSources: [NewsSource] = [
        NewsSource(name: "Google Actu · gyroroue", url: "https://news.google.com/rss/search?q=gyroroue&hl=fr&gl=BE&ceid=BE:fr"),
        NewsSource(name: "Google News · electric unicycle", url: "https://news.google.com/rss/search?q=%22electric+unicycle%22&hl=en-US&gl=US&ceid=US:en"),
        NewsSource(name: "Google News · marques", url: "https://news.google.com/rss/search?q=Begode+OR+Leaperkim+OR+%22Veteran+Sherman%22+OR+Kingsong+OR+%22InMotion+V%22+OR+Nosfet+OR+%22Extreme+Bull%22+unicycle&hl=en-US&gl=US&ceid=US:en", filterEUC: true),
        NewsSource(name: "Reddit r/ElectricUnicycle", url: "https://www.reddit.com/r/ElectricUnicycle/new/.rss"),
        NewsSource(name: "Reddit · rumeurs et fuites", url: "https://www.reddit.com/r/ElectricUnicycle/search.rss?q=leak+OR+rumor+OR+teaser+OR+prototype+OR+upcoming&restrict_sr=1&sort=new"),
        NewsSource(name: "Forum electricunicycle.org", url: "https://forum.electricunicycle.org/discover/all.xml/"),
        NewsSource(name: "Electrek", url: "https://electrek.co/feed/", filterEUC: true),
    ]

    private var lastFetch = Date.distantPast
    private let fileURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("news.json")

    init() {
        if let d = UserDefaults.standard.data(forKey: "newsSources"), let s = try? JSONDecoder().decode([NewsSource].self, from: d) {
            sources = s
        } else {
            sources = Self.defaultSources
        }
        if let d = try? Data(contentsOf: fileURL), let list = try? JSONDecoder().decode([NewsItem].self, from: d) {
            items = list
        }
    }

    private func saveSources() {
        if let d = try? JSONEncoder().encode(sources) { UserDefaults.standard.set(d, forKey: "newsSources") }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(items) { try? d.write(to: fileURL, options: .atomic) }
    }

    // MARK: Classement

    static func classify(_ text: String) -> NewsItem.Tag {
        let t = " " + text.lowercased() + " "
        func has(_ words: [String]) -> Bool { words.contains { t.contains($0) } }
        if has(["recall", "rappel de", "rappel produit", "safety notice", "safety warning", "safety issue", "cut-out", "cutout",
                "caught fire", "battery fire", " fire ", "incendie", "prend feu", "défaut", "defect", "do not update",
                "ne pas mettre à jour", "dangerous", "dangereux", "faulty", "défectueu"]) { return .recall }
        if has(["leak", "rumor", "rumour", "teaser", "tease", "prototype", "spotted", "upcoming", "coming soon", "sneak peek",
                "rumeur", "fuite", "bientôt", "prochain", "render", "insider"]) { return .rumor }
        if has(["firmware", "update", "mise à jour", "fw "]) { return .firmware }
        if has(["launch", "announce", "unveil", "release", "new model", "pre-order", "preorder", "pre order", "now available",
                "officially", "lancement", "nouveau", "nouvelle", "annonce", "dévoile", "précommande"]) { return .launch }
        if has(["sale", "discount", "black friday", "deal", "coupon", "promo", "soldes", "réduction"]) { return .deal }
        return .other
    }

    static func isEUC(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["unicycle", "gyroroue", "monowheel", "monoroue", "euc", "eenwieler"].contains { t.contains($0) }
            || brands.contains { t.contains($0.lowercased()) && $0.count > 4 }
    }

    static func brand(in text: String) -> String? {
        let main = ["Begode", "Gotway", "Leaperkim", "Veteran", "InMotion", "KingSong", "Extreme Bull", "Nosfet", "Ninebot"]
        return main.first { text.lowercased().contains($0.lowercased()) }
    }

    static func clean(_ html: String) -> String {
        var s = html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (a, b) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&#32;", " ")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("submitted by") { return "" }
        return s.count > 220 ? String(s.prefix(220)) + "…" : s
    }

    static func parseDate(_ s: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz", "dd MMM yyyy HH:mm:ss Z"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    // MARK: Rafraîchissement

    /// Appelé avec la télémétrie : rafraîchit toutes les 30 min pendant qu'une roue est connectée.
    func tick() {
        if Date().timeIntervalSince(lastFetch) > 1800 { refresh() }
    }

    func refresh(completion: (() -> Void)? = nil) {
        guard !loading else { completion?(); return }
        loading = true
        lastFetch = Date()
        let active = sources.filter(\.enabled)
        let srv = server.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        Task {
            var fetched: [NewsItem] = []
            if !srv.isEmpty, let r = await Self.fetchServer(srv) {
                fetched = r.items
                await MainActor.run { self.serverTopic = r.topic }
            } else {
                await withTaskGroup(of: [NewsItem].self) { group in
                    for src in active {
                        group.addTask { await Self.fetch(src) }
                    }
                    for await list in group { fetched += list }
                }
            }
            await MainActor.run {
                self.merge(fetched)
                self.loading = false
                self.lastUpdate = Date()
                completion?()
            }
        }
    }

    private struct ServerItem: Decodable {
        var id: String; var title: String; var summary: String?; var source: String; var date: Double
        var tag: String; var brand: String?; var titleFR: String?; var summaryFR: String?
    }
    private struct ServerFeed: Decodable { var topic: String?; var items: [ServerItem] }

    private static func fetchServer(_ base: String) async -> (items: [NewsItem], topic: String?)? {
        guard let url = URL(string: base + "/news.json"),
              let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 12)),
              let feed = try? JSONDecoder().decode(ServerFeed.self, from: data) else { return nil }
        let items = feed.items.map { s in
            NewsItem(id: s.id, title: s.title, summary: s.summary ?? "", source: s.source,
                     date: Date(timeIntervalSince1970: s.date), tag: NewsItem.Tag(rawValue: s.tag) ?? .other, brand: s.brand,
                     titleFR: s.titleFR, summaryFR: s.summaryFR)
        }
        return (items, feed.topic)
    }

    private static func fetch(_ src: NewsSource) async -> [NewsItem] {
        guard let url = URL(string: src.url) else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("LynxDash/1.0 (iOS; lecteur RSS)", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return [] }
        let cutoff = Date().addingTimeInterval(-60 * 86400)
        return FeedParser.parse(data).compactMap { r in
            var title = clean(r.title)
            var source = src.name
            // Google Actualités : « Titre - Nom du site »
            if src.url.contains("news.google.com"), let dash = title.range(of: " - ", options: .backwards) {
                source = String(title[dash.upperBound...])
                title = String(title[..<dash.lowerBound])
            }
            let summary = src.url.contains("news.google.com") ? "" : clean(r.summary)
            let all = title + " " + summary
            if src.filterEUC && !isEUC(all) { return nil }
            let date = parseDate(r.date) ?? Date()
            guard date > cutoff else { return nil }
            return NewsItem(id: r.link, title: title, summary: summary, source: source, date: date,
                            tag: classify(all), brand: brand(in: all))
        }
    }

    private func merge(_ fetched: [NewsItem]) {
        let firstLoad = items.isEmpty
        var byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var titles = Set(items.map { Self.key($0.title) })
        var fresh: [NewsItem] = []
        for var it in fetched {
            guard byID[it.id] == nil, !titles.contains(Self.key(it.title)) else { continue }
            if firstLoad { it.read = true; it.notified = true }      // pas d'avalanche au premier lancement
            byID[it.id] = it
            titles.insert(Self.key(it.title))
            fresh.append(it)
        }
        let cutoff = Date().addingTimeInterval(-90 * 86400)
        items = byID.values.filter { $0.date > cutoff }.sorted { $0.date > $1.date }.prefix(400).map { $0 }
        // Textes déjà en français : rien à traduire
        for i in items.indices where items[i].titleFR == nil && Self.looksFrench(items[i].title) {
            items[i].titleFR = items[i].title
            items[i].summaryFR = items[i].summary
        }
        save()
        // Les notifications partent une fois les titres traduits (ou au bout de 25 s, en français générique)
        if items.contains(where: { !$0.notified }) {
            translationRequest += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in self?.flushNotifications() }
        }
    }

    /// Incrémenté pour demander au traducteur de l'appli de traduire les nouvelles news.
    @Published private(set) var translationRequest = 0

    func applyTranslations(_ result: [String: (String, String?)], failed: [String]) {
        for i in items.indices {
            if let r = result[items[i].id] { items[i].titleFR = r.0; items[i].summaryFR = r.1 }
            if failed.contains(items[i].id) { items[i].translationFailed = true }
        }
        save()
        flushNotifications()
    }

    func flushNotifications() {
        let pending = items.filter { !$0.notified }
        guard !pending.isEmpty else { return }
        for i in items.indices where !items[i].notified { items[i].notified = true }
        save()
        // Rappels de sécurité sur mes marques : toujours prévenus, en premier (même alertes coupées)
        let recalls = pending.filter { $0.tag == .recall && Self.concernsMyWheels($0) }
        for it in recalls.prefix(3) {
            SafetyMonitor.shared.notify(title: "⚠️ Rappel sécurité\(it.brand.map { " · \($0)" } ?? "")",
                                        body: (it.titleFR ?? it.title) + " — concerne peut-être ta roue : ouvre l'onglet News.")
        }
        guard notify else { return }
        let important = pending.filter { !recalls.contains($0) && (notifyAll || $0.tag == .rumor || $0.tag == .launch || $0.tag == .recall) }
        for it in important.prefix(3) {
            let head = "\(it.tag == .rumor ? "🤫" : (it.tag == .recall ? "⚠️" : "🆕")) \(it.tag.label)\(it.brand.map { " · \($0)" } ?? "")"
            let body = it.titleFR ?? (it.brand.map { "Nouvelle info sur \($0) : ouvre l'onglet News pour la lire." }
                                     ?? "Nouvelle info gyroroue : ouvre l'onglet News pour la lire.")
            SafetyMonitor.shared.notify(title: head, body: body)
        }
        if important.count > 3 {
            SafetyMonitor.shared.notify(title: "News gyroroues", body: "\(important.count - 3) autres nouveautés à lire dans l'appli")
        }
    }

    /// Marques de mes roues (d'après mes trajets et la roue connectée).
    static func myBrands() -> Set<String> {
        var families = Set<String>()
        for t in TripStore.shared.trips.prefix(200) { families.insert(t.brand.lowercased()) }
        families.insert(BLEManager.shared.activeBrand.rawValue)
        var names: Set<String> = []
        for f in families {
            switch f {
            case "leaperkim": names.formUnion(["Leaperkim", "Veteran", "Nosfet"])
            case "begode": names.formUnion(["Begode", "Gotway", "Extreme Bull"])
            case "kingsong": names.insert("KingSong")
            case "inmotion": names.insert("InMotion")
            default: break
            }
        }
        return names
    }

    static func concernsMyWheels(_ it: NewsItem) -> Bool {
        guard let b = it.brand else { return false }
        return myBrands().contains { $0.lowercased() == b.lowercased() }
    }

    static func looksFrench(_ s: String) -> Bool {
        let t = " " + s.lowercased() + " "
        return [" le ", " la ", " les ", " des ", " une ", " est ", " pour ", " avec ", " du ", "é", "è", "à "].filter { t.contains($0) }.count >= 2
    }

    private static func key(_ title: String) -> String {
        title.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(60).description
    }

    func markRead(_ it: NewsItem) {
        if let i = items.firstIndex(where: { $0.id == it.id }) { items[i].read = true; save() }
    }

    func markAllRead() {
        for i in items.indices { items[i].read = true }
        save()
    }

    // MARK: Tâche d'arrière-plan iOS

    static func registerBackground() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            schedule()
            task.expirationHandler = { task.setTaskCompleted(success: false) }
            DispatchQueue.main.async {
                Outfit.morningCheck()
                NewsStore.shared.refresh { task.setTaskCompleted(success: true) }
            }
        }
    }

    static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: taskID)
        r.earliestBeginDate = Date().addingTimeInterval(30 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }
}

// MARK: - Écran News

struct NewsView: View {
    @ObservedObject private var store = NewsStore.shared
    @State private var filter: NewsItem.Tag?
    @State private var brand: String?
    @State private var opened: NewsItem?
    @State private var showSettings = false

    private var list: [NewsItem] {
        store.items.filter { (filter == nil || $0.tag == filter) && (brand == nil || $0.brand == brand) }
    }

    private var brands: [String] {
        Array(Set(store.items.compactMap(\.brand))).sorted()
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            chip("Tout", selected: filter == nil && brand == nil) { filter = nil; brand = nil }
                            ForEach([NewsItem.Tag.recall, .rumor, .launch, .firmware, .deal], id: \.self) { t in
                                chip(t.label, selected: filter == t, color: t.color) { filter = filter == t ? nil : t }
                            }
                            ForEach(brands, id: \.self) { b in
                                chip(b, selected: brand == b) { brand = brand == b ? nil : b }
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
                if list.isEmpty {
                    Text(store.loading ? "Chargement des news…" : "Aucune news pour l'instant. Tire vers le bas pour actualiser.")
                        .foregroundStyle(.secondary)
                }
                ForEach(list) { it in
                    Button {
                        store.markRead(it)
                        opened = it
                    } label: {
                        NewsRow(item: it)
                    }
                    .buttonStyle(.plain)
                }
                if !list.isEmpty {
                    Section {
                        Text("Les titres et résumés sont traduits en français sur ton iPhone. L'article complet s'ouvre sur le site d'origine : touche « aA » dans la barre d'adresse puis « Traduire en français ».")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .themedList()
            .navigationTitle("News")
            .refreshable { await withCheckedContinuation { c in store.refresh { c.resume() } } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if store.loading { ProgressView() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Tout marquer comme lu", systemImage: "checkmark.circle") { store.markAllRead() }
                        Button("Sources et alertes", systemImage: "gearshape") { showSettings = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .sheet(item: $opened) { it in
                if let url = URL(string: it.id) { SafariView(url: url).ignoresSafeArea() }
            }
            .navigationDestination(isPresented: $showSettings) { NewsSettingsView() }
            .onAppear {
                if store.lastUpdate == nil || Date().timeIntervalSince(store.lastUpdate!) > 600 { store.refresh() }
            }
        }
    }

    private func chip(_ text: String, selected: Bool, color: Color = Theme.accent, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(LocalizedStringKey(text)).font(.caption.bold())
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(selected ? color.opacity(0.35) : Color.white.opacity(0.08)))
                .foregroundStyle(selected ? .white : .secondary)
        }
        .buttonStyle(.plain)
    }
}

private struct NewsRow: View {
    var item: NewsItem

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if !item.read { Circle().fill(Theme.accent).frame(width: 8, height: 8) }
                if item.tag != .other {
                    Text(LocalizedStringKey(item.tag.label)).font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(item.tag.color.opacity(0.25))).foregroundStyle(item.tag.color)
                }
                if let b = item.brand { Text(b).font(.caption2.bold()).foregroundStyle(Theme.gold) }
                Spacer()
                Text(item.date, style: .relative).font(.caption2).foregroundStyle(.secondary)
            }
            if item.needsTranslation {
                Text("Traduction en cours…").font(.subheadline.italic()).foregroundStyle(.secondary)
            } else {
                Text(item.displayTitle).font(.subheadline.weight(item.read ? .regular : .semibold)).foregroundStyle(.primary)
                if !item.displaySummary.isEmpty {
                    Text(item.displaySummary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Text(item.source).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct SafariView: UIViewControllerRepresentable {
    var url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}

struct NewsSettingsView: View {
    @ObservedObject private var store = NewsStore.shared
    @State private var newName = ""
    @State private var newURL = ""

    var body: some View {
        List {
            Section {
                Toggle("Notifications des nouveautés", isOn: $store.notify)
                if store.notify {
                    Toggle("Toutes les news (sinon rumeurs et nouveaux modèles)", isOn: $store.notifyAll)
                }
            } footer: {
                Text("Les news sont vérifiées à l'ouverture, toutes les 30 minutes quand une roue est connectée, et quelques fois par heure en arrière-plan quand iOS le permet.")
            }
            Section {
                TextField("Adresse du robot (https://lynxdash-news….workers.dev)", text: $store.server)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                if let topic = store.serverTopic {
                    LabeledContent("Sujet ntfy", value: topic)
                    Button("Copier le sujet ntfy", systemImage: "doc.on.doc") { UIPasteboard.general.string = topic }
                    Link(destination: URL(string: "https://apps.apple.com/app/ntfy/id1625396347")!) {
                        Label("Installer l'appli ntfy", systemImage: "app.badge")
                    }
                }
            } header: {
                Text("Robot News (alertes instantanées)")
            } footer: {
                Text("Le robot sur Cloudflare lit toutes les sources toutes les 5 minutes et traduit en français. Pour recevoir les alertes à la seconde, abonne-toi à son sujet dans l'appli gratuite ntfy. Sans robot, l'appli lit les sources ci-dessous elle-même.")
            }
            Section("Sources") {
                ForEach($store.sources) { $s in
                    Toggle(isOn: $s.enabled) {
                        VStack(alignment: .leading) {
                            Text(s.name)
                            Text(s.url).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .onDelete { store.sources.remove(atOffsets: $0) }
            }
            Section {
                TextField("Nom", text: $newName)
                TextField("Adresse du flux RSS", text: $newURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Ajouter la source") {
                    store.sources.append(NewsSource(name: newName.isEmpty ? newURL : newName, url: newURL))
                    newName = ""; newURL = ""
                }
                .disabled(!newURL.hasPrefix("http"))
                Button("Remettre les sources par défaut") { store.sources = NewsStore.defaultSources }
            } header: {
                Text("Ajouter un flux")
            } footer: {
                Text("Une chaîne YouTube : https://www.youtube.com/feeds/videos.xml?channel_id=… — un sujet du forum ou un blog de marque : son adresse RSS.")
            }
        }
        .themedList()
        .navigationTitle("Sources et alertes")
    }
}

// MARK: - Traducteur (toujours présent dans l'appli)

/// iOS ne traduit que depuis une vue affichée : ce traducteur invisible vit dans l'écran principal
/// et traduit en français le titre et le résumé de chaque nouvelle news.
struct NewsTranslator: View {
    @ObservedObject private var store = NewsStore.shared
    @State private var config: TranslationSession.Configuration?

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { trigger() }
            .onChange(of: store.translationRequest) { _, _ in trigger() }
            .translationTask(config) { session in
                let todo = Array(store.items.filter(\.needsTranslation).prefix(60))
                guard !todo.isEmpty else { return }
                var reqs: [TranslationSession.Request] = []
                for it in todo {
                    reqs.append(.init(sourceText: it.title, clientIdentifier: "t|" + it.id))
                    if !it.summary.isEmpty { reqs.append(.init(sourceText: it.summary, clientIdentifier: "s|" + it.id)) }
                }
                var titles: [String: String] = [:], sums: [String: String] = [:]
                do {
                    for r in try await session.translations(from: reqs) {
                        guard let cid = r.clientIdentifier else { continue }
                        let id = String(cid.dropFirst(2))
                        if cid.hasPrefix("t|") { titles[id] = r.targetText } else { sums[id] = r.targetText }
                    }
                } catch {
                    store.applyTranslations([:], failed: todo.map(\.id))
                    return
                }
                var result: [String: (String, String?)] = [:]
                for (id, t) in titles { result[id] = (t, sums[id]) }
                store.applyTranslations(result, failed: [])
            }
    }

    private func trigger() {
        guard store.items.contains(where: \.needsTranslation) else { return }
        if config == nil {
            config = TranslationSession.Configuration(source: Locale.Language(identifier: "en"),
                                                      target: Locale.Language(identifier: "fr"))
        } else {
            config?.invalidate()
        }
    }
}
