import SwiftUI
import UIKit

// MARK: - Carnet de santé de la roue (pour la revente)

enum ResalePassport {
    static func make(ble: BLEManager) -> URL? {
        let d = ble.data
        let id = ble.currentWheelID
        let profile = id.flatMap { ProfileStore.shared.profile($0) }
        let wheel = ble.connectedName ?? "Roue"
        let df = DateFormatter(); df.dateStyle = .long; df.locale = Locale(identifier: "fr_BE")
        let record = id.flatMap { rid in WorkshopStore.shared.records.first { $0.id == rid } }
        let incidents = BlackBox.shared.records.filter { $0.wheelName == wheel }
        let tamper = TamperLog.all.filter { $0.wheel == wheel }
        return PDFKitLite.render(name: "carnet-de-sante-\(wheel.replacingOccurrences(of: " ", with: "-")).pdf") { w in
            w.header(title: "Carnet de santé de la roue")
            w.text("État de la roue relevé le \(df.string(from: Date())) par l'application de l'atelier \(Business.name).", size: 11)
            w.y += 4
            w.text("Identité", size: 13, bold: true)
            w.row("Roue", wheel)
            w.row("Marque / modèle", "\(ble.activeBrand.label) \(d.model ?? "")")
            w.row("Firmware", d.firmwareString)
            w.row("Kilométrage", String(format: "%.0f km", d.totalDistance))
            w.row("Pack batterie", "\(ble.cellCount)S — \(String(format: "%.1f V", Double(ble.cellCount) * 4.2)) max")
            w.line()

            w.text("Batterie", size: 13, bold: true)
            w.row("Charge actuelle", String(format: "%.0f %% (%.1f V)", d.batteryPercent, d.voltage))
            if let h = profile?.batteryHistory, let last = h.last {
                let v = BatteryHealth.verdict(milliohm: last.milliohm, cells: ble.cellCount)
                w.row("Résistance interne", String(format: "%.0f mΩ — ", last.milliohm) + "\(v.0) (\(h.count) mesures)")
            } else {
                w.row("Résistance interne", "pas encore mesurée")
            }
            if let packs = d.bmsCells {
                for (i, raw) in packs.enumerated() {
                    if let s = CellStats(raw, count: ble.cellCount) {
                        w.row("Cellules pack \(i + 1)", String(format: "écart %.0f mV (%.3f – %.3f V) — %@", s.diff * 1000, s.min, s.max, s.verdict.0))
                    }
                }
            }
            w.line()

            w.text("Historique", size: 13, bold: true)
            w.row("Incidents enregistrés", incidents.isEmpty ? "aucun" : "\(incidents.count) (boîte noire)")
            w.row("Débridages détectés", tamper.isEmpty ? "aucun" : "\(tamper.count)")
            if let f = profile?.speedFactor {
                w.row("Calibrage GPS de la vitesse", String(format: "%+.1f %%", (f - 1) * 100))
            }
            if let m = profile?.maintenance, !m.isEmpty {
                for item in m.prefix(8) {
                    w.row("Entretien : \(item.name)", String(format: "fait à %.0f km", item.lastDoneKm))
                }
            }
            if let r = record, !r.visits.isEmpty {
                w.line()
                w.text("Interventions de l'atelier \(Business.name)", size: 13, bold: true)
                for v in r.visits.reversed() {
                    w.text("\(df.string(from: v.date)) — \(Int(v.totalKm)) km", size: 11, bold: true)
                    if !v.work.isEmpty { w.text(v.work, size: 10, color: .darkGray) }
                }
            }
            w.line()
            w.text("Document établi à partir des données transmises par la roue et de l'historique enregistré dans l'application. Il décrit l'état de la roue à la date indiquée.", size: 9, color: .gray)
        }
    }
}

struct ResalePassportButton: View {
    @EnvironmentObject var ble: BLEManager
    @State private var url: URL?

    var body: some View {
        if let url {
            ShareLink(item: url) { Label("Partager le carnet de santé (PDF)", systemImage: "heart.text.clipboard") }
        } else {
            Button { url = ResalePassport.make(ble: ble) } label: {
                Label("Carnet de santé pour la revente (PDF)", systemImage: "heart.text.clipboard")
            }
            .disabled(ble.state != .connected)
        }
    }
}
