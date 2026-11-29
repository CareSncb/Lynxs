import SwiftUI
import UIKit

/// Mise à jour du firmware des roues Nosfet, d'après l'appli officielle Nosfet 2.0 :
/// 1. version de la roue = sysVer (octets 28-30) ; code matériel = 4 premiers chiffres ;
/// 2. firmware : http://www.baat22.com:800/NFAPP/firm/latest/_Main<code>xx.bin (ou manual/<code>.bin) ;
///    version du fichier = texte « SysEdition:V500.1.02 » dans les 64 derniers Ko ;
/// 3. roue inclinée entre 40° et 90° (sur la béquille), « AT+RINTOPRO » → mode démarrage, 4 s ;
/// 4. envoi par paquets de 128 octets ; chaque morceau écrit est renvoyé tel quel par la roue (écho, 1,5 s max) ;
/// 5. redémarrage (7 s), puis vérification de la nouvelle version.
@MainActor
final class NosfetOTA: ObservableObject {
    static let shared = NosfetOTA()

    enum Phase: Equatable {
        case idle, checking, ready, downloading, enteringBoot, sending, rebooting, success, failed(String), upToDate
    }

    @Published var phase: Phase = .idle
    @Published var progress: Double = 0
    @Published var latestVersion: String?
    @Published var releaseNotes: String?
    @Published var log: [String] = []

    private var bin: [UInt8]?
    private var cancelled = false

    static let server = "http://www.baat22.com:800/NFAPP/firm"
    static let packetSize = 128

    // MARK: Versions

    static func displayVersion(raw: Int) -> String? {
        let s = String(raw)
        guard s.count >= 3 else { return nil }
        let c = Array(s)
        let a = String(c[0..<3])
        let b = c.count >= 4 ? String(c[3]) : "0"
        let d = c.count >= 6 ? String(c[4..<6]) : "00"
        return "\(a).\(b).\(d)"
    }

    static func hwCode(raw: Int) -> String? {
        let s = String(raw)
        return s.count >= 4 ? String(s.prefix(4)) : nil
    }

    static func versionInBin(_ b: [UInt8]) -> String? {
        let start = max(0, b.count - 0x10000)
        let tail = String(decoding: b[start...].map { $0 >= 0x20 && $0 < 0x7F ? $0 : 0x20 }, as: UTF8.self)
        guard let r = tail.range(of: "SysEdition:") else { return nil }
        let after = String(tail[r.upperBound...].prefix(40))
        guard let m = after.range(of: #"[Vv]?\d{3}\.\d\.\d{2}"#, options: .regularExpression) else { return nil }
        var v = String(after[m])
        if v.first == "v" || v.first == "V" { v.removeFirst() }
        return v
    }

    private func note(_ s: String) { log.append(s); if log.count > 200 { log.removeFirst() } }

    // MARK: Vérification

    func check(_ ble: BLEManager, manualCode: String? = nil) async {
        cancelled = false
        progress = 0
        latestVersion = nil
        releaseNotes = nil
        bin = nil
        let url: URL?
        if let code = manualCode?.trimmingCharacters(in: .whitespaces), !code.isEmpty {
            url = URL(string: "\(Self.server)/manual/\(code).bin")
        } else {
            guard let hw = Self.hwCode(raw: ble.data.firmwareRaw) else {
                phase = .failed(String(localized: "Version de la roue inconnue : connecte la roue et attends quelques secondes."))
                return
            }
            url = URL(string: "\(Self.server)/latest/_Main\(hw)xx.bin")
        }
        guard let url else { phase = .failed(String(localized: "Code invalide")); return }
        phase = .checking
        note("Téléchargement \(url.absoluteString)")
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                phase = .failed(String(localized: "Aucun firmware trouvé sur le serveur (code \(code))."))
                return
            }
            guard data.count >= 1024 else {
                phase = .failed(String(localized: "Fichier firmware trop petit : téléchargement incomplet."))
                return
            }
            let b = [UInt8](data)
            bin = b
            latestVersion = Self.versionInBin(b)
            note("Firmware \(b.count) octets, version \(latestVersion ?? "?")")
            try? data.write(to: Self.cacheURL)
            if let v = latestVersion {
                let notesURL = URL(string: "\(Self.server)/latest/\(v.replacingOccurrences(of: ".", with: "_")).txt")
                if let notesURL, let (n, r) = try? await URLSession.shared.data(from: notesURL),
                   (r as? HTTPURLResponse)?.statusCode == 200 {
                    releaseNotes = String(data: n, encoding: .utf8) ?? String(decoding: n, as: UTF8.self)
                }
            }
            let current = Self.displayVersion(raw: ble.data.firmwareRaw)
            if manualCode == nil, let v = latestVersion, v == current { phase = .upToDate } else { phase = .ready }
        } catch {
            phase = .failed(String(localized: "Serveur du fabricant injoignable : \(error.localizedDescription)"))
        }
    }

    static var cacheURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("nosfet-firmware.bin")
    }

    /// Reprend le firmware déjà téléchargé (roue restée en mode démarrage après un échec).
    func loadCached() -> Bool {
        guard let d = try? Data(contentsOf: Self.cacheURL), d.count >= 1024 else { return false }
        bin = [UInt8](d)
        latestVersion = Self.versionInBin(bin!)
        return true
    }

    // MARK: Conditions

    static func angleOK(_ pitch: Double) -> Bool { abs(pitch) >= 40 && abs(pitch) <= 90 }

    func blockReason(_ ble: BLEManager, recovery: Bool) -> String? {
        if bin == nil { return String(localized: "Vérifie d'abord la mise à jour.") }
        if !ble.otaLinkReady { return String(localized: "Roue non connectée.") }
        if recovery { return nil }
        if abs(ble.data.speed) > 0.5 { return String(localized: "La roue doit être à l'arrêt.") }
        if !Self.angleOK(ble.data.pitchAngle) {
            return String(localized: "Incline la roue entre 40° et 90° (sur la béquille). Angle actuel : \(Int(ble.data.pitchAngle))°")
        }
        if ble.data.batteryPercent > 0 && ble.data.batteryPercent < 50 {
            return String(localized: "Batterie de la roue sous 50 % : charge-la avant la mise à jour.")
        }
        if ble.data.isCharging { return String(localized: "Débranche le chargeur pendant la mise à jour.") }
        return nil
    }

    func cancel() { cancelled = true }

    // MARK: Envoi

    /// recovery = roue déjà en mode démarrage (mise à jour interrompue) : on n'envoie pas l'ordre d'entrée.
    func flash(_ ble: BLEManager, recovery: Bool = false) async {
        guard let bin, blockReason(ble, recovery: recovery) == nil else { return }
        cancelled = false
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false; ble.otaSink = nil }

        // Toutes les données reçues vont dans le tampon d'écho ; plus aucune commande de l'appli ne part.
        let echo = EchoBuffer()
        ble.otaSink = { data in echo.append(data) }

        if !recovery {
            phase = .enteringBoot
            note("AT+RINTOPRO")
            ble.otaWrite(Array("AT+RINTOPRO".utf8))
            try? await Task.sleep(nanoseconds: 4_000_000_000)
        }

        phase = .sending
        let chunk = max(20, min(Self.packetSize, ble.otaMaxChunk))
        let total = bin.count
        note("Envoi \(total) octets, paquets de \(Self.packetSize), morceaux de \(chunk)")
        var offset = 0
        while offset < total {
            if cancelled { fail("Mise à jour annulée. La roue est peut-être en mode démarrage : relance avec « Reprendre »."); return }
            guard ble.otaLinkReady else { fail("Bluetooth coupé pendant l'envoi. Rapproche-toi et relance avec « Reprendre »."); return }
            let packetEnd = min(offset + Self.packetSize, total)
            var p = offset
            while p < packetEnd {
                let end = min(p + chunk, packetEnd)
                let piece = Array(bin[p..<end])
                echo.reset()
                ble.otaWrite(piece)
                // Attente de l'écho exact du morceau (1,5 s comme l'appli officielle)
                let deadline = Date().addingTimeInterval(1.5)
                while !echo.contains(piece) && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                guard echo.contains(piece) else {
                    note("Écho incorrect à l'octet \(p) (\(echo.count)/\(piece.count))")
                    fail("La roue n'a pas confirmé un paquet (octet \(p)). Relance avec « Reprendre ».")
                    return
                }
                p = end
            }
            offset = packetEnd
            progress = Double(offset) / Double(total)
        }

        note("Envoi terminé")
        phase = .rebooting
        ble.otaSink = nil
        try? await Task.sleep(nanoseconds: 7_000_000_000)
        // Vérification : la roue renvoie des trames avec la nouvelle version
        let target = latestVersion
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let v = Self.displayVersion(raw: ble.data.firmwareRaw), ble.framesReceived > 0, let target, v == target {
                phase = .success; note("Nouvelle version \(v) confirmée"); return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if target == nil { phase = .success } else {
            fail("Envoi terminé, mais la nouvelle version n'est pas encore confirmée. Éteins et rallume la roue puis vérifie la version.")
        }
    }

    private func fail(_ message: String) {
        note(message)
        phase = .failed(String(localized: String.LocalizationValue(message)))
    }
}

/// Tampon des données renvoyées par la roue (écrit depuis le Bluetooth, lu par l'envoi).
final class EchoBuffer: @unchecked Sendable {
    private var bytes: [UInt8] = []
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); bytes.append(contentsOf: d); if bytes.count > 4096 { bytes.removeFirst(bytes.count - 4096) }; lock.unlock() }
    func reset() { lock.lock(); bytes.removeAll(); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return bytes.count }
    func contains(_ piece: [UInt8]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !piece.isEmpty, bytes.count >= piece.count else { return false }
        for i in 0...(bytes.count - piece.count) where bytes[i] == piece[0] {
            if Array(bytes[i..<(i + piece.count)]) == piece { return true }
        }
        return false
    }
    /// Renvoie le premier octet du tampon appartenant à l'ensemble (pour les accusés YModem).
    func firstMatch(_ wanted: Set<UInt8>) -> UInt8? {
        lock.lock(); defer { lock.unlock() }
        return bytes.first(where: { wanted.contains($0) })
    }
}

struct NosfetOTAView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var ota = NosfetOTA.shared
    @State private var manualCode = ""
    @State private var confirm = false
    @State private var confirmRecovery = false
    @State private var showLog = false

    private var current: String { NosfetOTA.displayVersion(raw: ble.data.firmwareRaw) ?? "—" }
    private var busy: Bool { [.checking, .enteringBoot, .sending, .rebooting].contains(ota.phase) }

    var body: some View {
        List {
            Section {
                LabeledContent("Version de la roue", value: current)
                if let v = ota.latestVersion { LabeledContent("Version disponible", value: v) }
                if let hw = NosfetOTA.hwCode(raw: ble.data.firmwareRaw) { LabeledContent("Code matériel", value: hw) }
                Button { Task { await ota.check(ble) } } label: {
                    Label("Vérifier la mise à jour", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(busy || !ble.isLdAp)
            } header: { Text("Firmware") }

            if let notes = ota.releaseNotes, !notes.isEmpty {
                Section("Nouveautés") { Text(notes).font(.callout) }
            }

            Section {
                status
                if ota.phase == .sending || ota.phase == .rebooting {
                    ProgressView(value: ota.progress)
                    Text(String(format: "%.0f %%", ota.progress * 100)).monospacedDigit()
                }
                if ota.phase == .ready || ota.phase == .upToDate || isFailed {
                    if let reason = ota.blockReason(ble, recovery: false) {
                        Text(reason).font(.caption).foregroundStyle(.orange)
                    }
                    Button { confirm = true } label: {
                        Label(ota.phase == .upToDate ? "Réinstaller cette version" : "Mettre à jour la roue", systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(ota.blockReason(ble, recovery: false) != nil)
                }
                if busy && ota.phase != .checking {
                    Button("Annuler", role: .destructive) { ota.cancel() }
                }
            } header: { Text("Mise à jour") } footer: {
                Text("Roue sur la béquille (inclinée entre 40° et 90°), batterie au-dessus de 50 %, chargeur débranché. Garde l'iPhone près de la roue et l'appli ouverte jusqu'à la fin.")
            }

            Section {
                TextField("Code du firmware", text: $manualCode)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Télécharger ce firmware") { Task { await ota.check(ble, manualCode: manualCode) } }
                    .disabled(manualCode.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            } header: { Text("Firmware précis (code)") } footer: {
                Text("Mode manuel de l'appli officielle : installe une version donnée par Nosfet (retour en arrière, version de test).")
            }

            Section {
                Button { if ota.loadCached() { confirmRecovery = true } } label: {
                    Label("Reprendre une mise à jour interrompue", systemImage: "bandage")
                }
                .disabled(busy || !ble.otaLinkReady)
            } footer: {
                Text("Si la roue reste bloquée après un échec (plus de données, écran figé), reconnecte-la puis reprends : l'appli renvoie le dernier firmware téléchargé sans redémarrer la roue.")
            }

            Section {
                DisclosureGroup("Journal technique", isExpanded: $showLog) {
                    ForEach(Array(ota.log.enumerated()), id: \.offset) { Text($0.element).font(.caption2.monospaced()) }
                }
            }
        }
        .themedList()
        .navigationTitle("Mise à jour du firmware")
        .interactiveDismissDisabled(busy)
        .navigationBarBackButtonHidden(busy && ota.phase != .checking)
        .confirmationDialog("Mettre à jour la roue ?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Mettre à jour") { Task { await ota.flash(ble) } }
        } message: {
            Text("Ne coupe pas la roue et garde l'iPhone à côté pendant toute la mise à jour.")
        }
        .confirmationDialog("Reprendre la mise à jour ?", isPresented: $confirmRecovery, titleVisibility: .visible) {
            Button("Reprendre (\(ota.latestVersion ?? "firmware enregistré"))") { Task { await ota.flash(ble, recovery: true) } }
        } message: {
            Text("À utiliser seulement si la roue est restée en mode mise à jour.")
        }
    }

    private var isFailed: Bool { if case .failed = ota.phase { return true } else { return false } }

    @ViewBuilder private var status: some View {
        switch ota.phase {
        case .idle: Text("Touche « Vérifier la mise à jour ».").foregroundStyle(.secondary)
        case .checking: HStack { ProgressView(); Text("Recherche sur le serveur du fabricant…") }
        case .ready: Label("Mise à jour disponible", systemImage: "sparkles").foregroundStyle(.green)
        case .upToDate: Label("La roue est à jour", systemImage: "checkmark.seal").foregroundStyle(.green)
        case .downloading: Text("Téléchargement…")
        case .enteringBoot: HStack { ProgressView(); Text("Passage de la roue en mode mise à jour…") }
        case .sending: Text("Envoi du firmware à la roue…")
        case .rebooting: HStack { ProgressView(); Text("Redémarrage et vérification…") }
        case .success: Label("Mise à jour réussie", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let m): Label(m, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }
}
