import SwiftUI

/// Mode EXPERT Begode : réglage fin des boucles PID (équilibre et courant moteur).
/// Décodé de DarknessBot. Les codes à deux lettres sont confirmés ; l'échelle des valeurs non.
/// DANGER : un mauvais gain peut rendre la roue inroulable. Roue d'essai, jamais en roulant.
struct BegodeExpertView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var accepted = false
    @State private var values: [String: Int] = [:]
    @State private var message: String?

    var body: some View {
        List {
            if !ble.isBegode {
                Section { Text("Connecte une roue Begode.").foregroundStyle(.secondary) }
            } else if !accepted {
                Section {
                    Label("Réglages dangereux", systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red).font(.headline)
                    Text("Ces réglages modifient la boucle d'équilibre et de courant du moteur. Une valeur erronée peut faire osciller ou coucher la roue. À n'utiliser que sur une roue d'essai, posée, moteur libre — jamais avec quelqu'un dessus et jamais en roulant. L'échelle des valeurs n'est pas encore confirmée : avance par très petits pas et vérifie à chaque fois.")
                        .font(.callout)
                    Button(role: .destructive) { accepted = true } label: {
                        Text("J'ai compris, afficher les réglages")
                    }
                }
            } else {
                ForEach(BegodeProtocol.expertCodes, id: \.code) { item in
                    Section {
                        let v = values[item.code] ?? item.range.lowerBound
                        Stepper("\(item.label) : \(v)", value: Binding(
                            get: { values[item.code] ?? item.range.lowerBound },
                            set: { values[item.code] = $0 }), in: item.range)
                        Button("Envoyer \(item.code) = \(v)") {
                            if let p = ble.begodeProto { ble.begodeSend(p.begodeExpert(item.code, v)); message = "\(item.code) = \(v) envoyé" }
                        }
                    }
                }
                if let message { Section { Text(message).font(.caption).foregroundStyle(.secondary) } }
            }
        }
        .themedList()
        .navigationTitle("Begode expert")
    }
}
