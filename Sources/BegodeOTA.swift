import SwiftUI
import UniformTypeIdentifiers

/// Mise à jour du firmware des roues Begode / Gotway, d'après l'appli officielle (décompilée).
/// Protocole YModem-1K : bootloader déclenché par « ! » puis « @ », bloc 0 (nom + taille),
/// blocs de 1024 ou 128 octets, CRC16-CCITT (0x1021), accusés ACK/NAK, EOT final.
/// Le firmware est un fichier .bin fourni par l'utilisateur (téléchargé pour SA roue).
enum YModem {
    static let SOH: UInt8 = 1, STX: UInt8 = 2, EOT: UInt8 = 4, ACK: UInt8 = 6
    static let NAK: UInt8 = 21, CAN: UInt8 = 24, PAD: UInt8 = 0x1A
    static let C: UInt8 = 67        // 'C' : la roue demande le mode CRC

    static func crc16(_ data: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for b in data {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 { crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return crc
    }

    /// En-tête + n° de bloc + complément + charge utile + CRC16.
    static func wrap(header: UInt8, block: Int, payload: [UInt8]) -> [UInt8] {
        let b = UInt8(block & 0xFF)
        var f: [UInt8] = [header, b, 255 - b] + payload
        let c = crc16(payload[...])
        f += [UInt8(c >> 8), UInt8(c & 0xFF)]
        return f
    }

    /// Bloc 0 : nom de fichier ASCII + 0x00 + taille en ASCII, sur 128 octets.
    static func block0(name: String, size: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 128)
        let n = Array(name.utf8), s = Array(String(size).utf8)
        for (i, c) in n.prefix(128).enumerated() { p[i] = c }
        var idx = min(n.count, 128) + 1              // +1 pour le séparateur 0x00
        for c in s where idx < 128 { p[idx] = c; idx += 1 }
        return wrap(header: SOH, block: 0, payload: p)
    }

    /// Découpe le firmware en blocs YModem (1024 octets, sinon 128), remplis de 0x1A.
    static func dataFrames(_ bytes: [UInt8]) -> [[UInt8]] {
        var frames: [[UInt8]] = []; var i = 0; var block = 1
        while i < bytes.count {
            let remaining = bytes.count - i
            let size = remaining > 128 ? 1024 : 128
            let header = size == 1024 ? STX : SOH
            var p = [UInt8](repeating: PAD, count: size)
            let n = min(size, remaining)
            for k in 0..<n { p[k] = bytes[i + k] }
            frames.append(wrap(header: header, block: block, payload: p))
            block = (block + 1) & 0xFF; i += n
        }
        return frames
    }

    static func endBlock() -> [UInt8] { wrap(header: SOH, block: 0, payload: [UInt8](repeating: 0, count: 128)) }
}

@MainActor
final class BegodeOTA: ObservableObject {
    static let shared = BegodeOTA()

    enum Phase: Equatable { case idle, enteringBoot, sending, finishing, success, failed(String) }
    @Published var phase: Phase = .idle
    @Published var progress: Double = 0
    @Published var fileName: String?
    @Published var log: [String] = []

    private var firmware: [UInt8]?
    private var cancelled = false

    func load(url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let d = try? Data(contentsOf: url), d.count > 1024 else {
            phase = .failed(String(localized: "Fichier illisible ou trop petit.")); return
        }
        firmware = [UInt8](d)
        fileName = url.lastPathComponent
        phase = .idle
        note("Firmware \(d.count) octets : \(url.lastPathComponent)")
    }

    private func note(_ s: String) { log.append(s); if log.count > 300 { log.removeFirst() } }
    func cancel() { cancelled = true }

    func blockReason(_ ble: BLEManager) -> String? {
        if firmware == nil { return String(localized: "Choisis d'abord un fichier firmware .bin.") }
        if !ble.otaLinkReady { return String(localized: "Roue non connectée.") }
        if abs(ble.data.speed) > 0.5 { return String(localized: "La roue doit être à l'arrêt.") }
        if ble.data.batteryPercent > 0 && ble.data.batteryPercent < 50 {
            return String(localized: "Batterie sous 50 % : charge la roue avant la mise à jour.")
        }
        return nil
    }

    /// Attend un des octets de contrôle attendus, jusqu'au délai (s).
    private func waitFor(_ wanted: Set<UInt8>, buffer: EchoBuffer, timeout: Double) async -> UInt8? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let b = buffer.firstMatch(wanted) { return b }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    func flash(_ ble: BLEManager) async {
        guard let fw = firmware, blockReason(ble) == nil else { return }
        cancelled = false; progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false; ble.otaSink = nil }

        let rx = EchoBuffer()
        ble.otaSink = { rx.append($0) }
        let chunk = max(20, ble.otaMaxChunk)

        func sendRaw(_ bytes: [UInt8]) {
            var i = 0
            while i < bytes.count { ble.otaWrite(Array(bytes[i..<min(i+chunk, bytes.count)])); i += chunk }
        }

        // 1. Déclenche le bootloader : « ! » puis « @ », puis confirme (0x01)
        phase = .enteringBoot; note("Entrée bootloader ! @")
        ble.otaWrite([0x21]); try? await Task.sleep(nanoseconds: 200_000_000)
        ble.otaWrite([0x40]); try? await Task.sleep(nanoseconds: 1_000_000_000)
        ble.otaWrite([0x01])

        // 2. Attend la demande CRC « C »
        rx.reset()
        guard await waitFor([YModem.C], buffer: rx, timeout: 20) != nil else {
            return fail("La roue n'est pas passée en mode mise à jour. Vérifie le modèle et réessaie.")
        }

        // 3. Bloc 0 : nom + taille, puis ACK et un nouveau « C »
        phase = .sending
        let name = (fileName ?? "firmware.bin").replacingOccurrences(of: " ", with: "_")
        rx.reset(); sendRaw(YModem.block0(name: name, size: fw.count))
        guard await waitFor([YModem.ACK], buffer: rx, timeout: 10) != nil else {
            return fail("La roue a refusé l'en-tête du firmware.")
        }
        _ = await waitFor([YModem.C], buffer: rx, timeout: 10)

        // 4. Blocs de données, un ACK par bloc (NAK = on renvoie)
        let frames = YModem.dataFrames(fw)
        for (n, frame) in frames.enumerated() {
            if cancelled { return fail("Mise à jour annulée.") }
            guard ble.otaLinkReady else { return fail("Bluetooth coupé pendant l'envoi.") }
            var ok = false
            for attempt in 0..<3 {
                rx.reset(); sendRaw(frame)
                let r = await waitFor([YModem.ACK, YModem.NAK, YModem.CAN], buffer: rx, timeout: 4)
                if r == YModem.ACK { ok = true; break }
                if r == YModem.CAN { return fail("La roue a interrompu la mise à jour (bloc \(n+1)).") }
                note("Bloc \(n+1) : nouvel essai \(attempt+1)")
            }
            guard ok else { return fail("Pas de confirmation au bloc \(n+1).") }
            progress = Double(n + 1) / Double(frames.count)
        }

        // 5. Fin : EOT (NAK puis ACK), puis bloc final nul
        phase = .finishing; note("EOT")
        rx.reset(); ble.otaWrite([YModem.EOT])
        _ = await waitFor([YModem.NAK], buffer: rx, timeout: 4)
        rx.reset(); ble.otaWrite([YModem.EOT])
        _ = await waitFor([YModem.ACK], buffer: rx, timeout: 4)
        _ = await waitFor([YModem.C], buffer: rx, timeout: 4)
        rx.reset(); sendRaw(YModem.endBlock())
        _ = await waitFor([YModem.ACK], buffer: rx, timeout: 4)

        phase = .success; note("Terminé")
    }

    private func fail(_ m: String) { note(m); phase = .failed(String(localized: String.LocalizationValue(m))) }
}

struct BegodeOTAView: View {
    @EnvironmentObject var ble: BLEManager
    @ObservedObject private var ota = BegodeOTA.shared
    @State private var picking = false
    @State private var confirm = false

    private var busy: Bool { [.enteringBoot, .sending, .finishing].contains(ota.phase) }

    var body: some View {
        List {
            Section {
                Button { picking = true } label: {
                    Label(ota.fileName ?? "Choisir le fichier firmware (.bin)", systemImage: "doc.badge.plus")
                }
                if let n = ota.fileName { Text(n).font(.caption).foregroundStyle(.secondary) }
            } header: { Text("Firmware") } footer: {
                Text("Télécharge le firmware .bin prévu pour CE modèle de roue (site/forum Begode), puis choisis-le ici.")
            }

            Section {
                status
                if ota.phase == .sending || ota.phase == .finishing {
                    ProgressView(value: ota.progress)
                    Text(String(format: "%.0f %%", ota.progress * 100)).monospacedDigit()
                }
                if let reason = ota.blockReason(ble), !busy {
                    Text(reason).font(.caption).foregroundStyle(.orange)
                }
                if !busy {
                    Button { confirm = true } label: { Label("Mettre à jour la roue", systemImage: "arrow.down.circle.fill") }
                        .disabled(ota.blockReason(ble) != nil)
                } else {
                    Button("Annuler", role: .destructive) { ota.cancel() }
                }
            } header: { Text("Mise à jour") } footer: {
                Text("Roue à l'arrêt, batterie au-dessus de 50 %, iPhone tout près. Ne coupe rien pendant le transfert.")
            }

            Section {
                DisclosureGroup("Journal technique") {
                    ForEach(Array(ota.log.enumerated()), id: \.offset) { Text($0.element).font(.caption2.monospaced()) }
                }
            }
        }
        .themedList()
        .navigationTitle("Mise à jour Begode")
        .navigationBarBackButtonHidden(busy)
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let u = urls.first { ota.load(url: u) }
        }
        .confirmationDialog("Mettre à jour le firmware de la roue ?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Mettre à jour", role: .destructive) { Task { await ota.flash(ble) } }
        } message: {
            Text("Un firmware qui n'est pas celui de cette roue, ou un transfert coupé, peut rendre la roue inutilisable. Garde l'appli officielle à portée au cas où.")
        }
    }

    @ViewBuilder private var status: some View {
        switch ota.phase {
        case .idle: Text("Choisis un firmware, puis lance la mise à jour.").foregroundStyle(.secondary)
        case .enteringBoot: HStack { ProgressView(); Text("Passage de la roue en mode mise à jour…") }
        case .sending: Text("Envoi du firmware…")
        case .finishing: HStack { ProgressView(); Text("Finalisation…") }
        case .success: Label("Mise à jour réussie — redémarre la roue", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let m): Label(m, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }
}
