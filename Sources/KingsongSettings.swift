import SwiftUI

/// Réglages Kingsong repris de l'appli officielle (décompilée). Pour l'instant : calibrage des pédales,
/// une commande sûre et sans paramètre. Les autres réglages (effets lumineux, ratio, paramètres moteur)
/// sont identifiés mais leurs valeurs restent à confirmer — ajoutés au cas par cas.
struct KingsongSettingsView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var message: String?

    var body: some View {
        List {
            if !ble.isKingsong {
                Section { Text("Connecte une roue Kingsong.").foregroundStyle(.secondary) }
            } else {
                Section {
                    Button {
                        ble.kingsongCalibrate()
                        message = "Calibrage envoyé"
                    } label: { Label("Calibrer l'horizontale des pédales", systemImage: "level") }
                    .disabled(abs(ble.data.speed) > 0.5)
                } header: { Text("Pédales") } footer: {
                    Text("Roue à l'arrêt, pédales bien à l'horizontale (sur la béquille ou contre un mur), puis lance le calibrage.")
                }
                if let message { Section { Text(message).font(.caption).foregroundStyle(.secondary) } }
            }
        }
        .themedList()
        .navigationTitle("Réglages Kingsong")
    }
}
