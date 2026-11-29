import AppIntents

/// Actions disponibles dans Raccourcis, Siri et le bouton Action de l'iPhone.
struct BriderIntent: AppIntent {
    static var title: LocalizedStringResource = "Brider la roue à 25 km/h"
    static var description = IntentDescription("Règle la limite de vitesse de la gyroroue connectée à 25 km/h.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ble = BLEManager.shared
        await ble.waitForTelemetry(timeout: 12)
        let text = await ble.engageLimiter().message(for: .engage)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: text)))
    }
}

struct DebriderIntent: AppIntent {
    static var title: LocalizedStringResource = "Débrider la roue"
    static var description = IntentDescription("Restaure la limite de vitesse d'origine de la gyroroue connectée.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ble = BLEManager.shared
        await ble.waitForTelemetry(timeout: 12)
        let text = await ble.releaseLimiter().message(for: .release)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: text)))
    }
}

/// Un seul bouton (Flic, bouton Action…) : bride si la roue ne l'est pas, sinon débride.
struct BasculerBridageIntent: AppIntent {
    static var title: LocalizedStringResource = "Basculer le bridage 25 km/h"
    static var description = IntentDescription("Bride la roue si elle ne l'est pas, sinon la débride. Idéal pour un bouton Flic.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = await LimiterToggle.run()
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: text)))
    }
}

enum LimiterToggle {
    /// Bascule le bridage et renvoie le message à afficher / annoncer.
    @MainActor
    static func run() async -> String {
        let ble = BLEManager.shared
        await ble.waitForTelemetry(timeout: 12)
        let engaged = ble.isLimited || ble.pendingAction == .engage
        if engaged && ble.isPermanentlyLimited {
            VoiceAnnouncer.shared.speak("Roue bridée définitivement à 25", urgent: true)
            return PinLock.lockedMessage
        }
        let action: LimiterAction = engaged ? .release : .engage
        let outcome = engaged ? await ble.releaseLimiter() : await ble.engageLimiter()
        let text = outcome.message(for: action)
        // Retour sonore : utile quand on appuie sur le Flic sans regarder le téléphone
        VoiceAnnouncer.shared.speak(text.replacingOccurrences(of: " ✓", with: ""), urgent: true)
        return text
    }
}

// MARK: - Commandes vocales (Siri, montre, casque)

struct KlaxonIntent: AppIntent {
    static var title: LocalizedStringResource = "Klaxonner"
    static var description = IntentDescription("Fait klaxonner la roue et / ou le téléphone.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        HornPlayer.shared.horn()
        return .result()
    }
}

struct PhareIntent: AppIntent {
    static var title: LocalizedStringResource = "Phare de la roue"
    static var description = IntentDescription("Allume ou éteint le phare de la roue connectée.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Allumer", default: true) var on: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ble = BLEManager.shared
        guard ble.state == .connected else { return .result(dialog: "Aucune roue connectée") }
        guard ble.supportsLight else { return .result(dialog: "Cette roue ne permet pas de commander le phare") }
        ble.setLight(on ? .on : .off)
        return .result(dialog: on ? IntentDialog("Phare allumé") : IntentDialog("Phare éteint"))
    }
}

struct BatterieIntent: AppIntent {
    static var title: LocalizedStringResource = "Batterie de la roue"
    static var description = IntentDescription("Annonce la batterie et la tension de la roue connectée.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ble = BLEManager.shared
        await ble.waitForTelemetry(timeout: 8)
        guard ble.state == .connected else { return .result(dialog: "Aucune roue connectée") }
        let d = ble.data
        let text = String(format: "Batterie à %.0f %%, %.0f volts, %.0f degrés", d.batteryPercent, d.voltage, d.temperature)
        return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: text)))
    }
}

struct SignalerDangerIntent: AppIntent {
    static var title: LocalizedStringResource = "Signaler un danger"
    static var description = IntentDescription("Marque l'endroit où tu es comme dangereux (nid-de-poule, travaux, sol glissant) pour les membres du club.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ok = HazardReporter.shared.report(kind: .manual)
        return .result(dialog: ok ? IntentDialog("Danger signalé ✓") : IntentDialog("Position GPS indisponible"))
    }
}

struct PanicIntent: AppIntent {
    static var title: LocalizedStringResource = "Alerte panique"
    static var description = IntentDescription("Sirène, phare stroboscopique et alerte à ton contact avec ta position.")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        Panic.shared.trigger()
        return .result(dialog: IntentDialog("Alerte envoyée"))
    }
}

struct LynxShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: BriderIntent(),
                    phrases: ["Brider la roue avec \(.applicationName)",
                              "Bride ma roue avec \(.applicationName)"],
                    shortTitle: "Brider 25 km/h",
                    systemImageName: "lock.fill")
        AppShortcut(intent: DebriderIntent(),
                    phrases: ["Débrider la roue avec \(.applicationName)",
                              "Débride ma roue avec \(.applicationName)"],
                    shortTitle: "Débrider",
                    systemImageName: "lock.open.fill")
        AppShortcut(intent: BasculerBridageIntent(),
                    phrases: ["Basculer le bridage avec \(.applicationName)"],
                    shortTitle: "Basculer le bridage",
                    systemImageName: "lock.rotation")
        AppShortcut(intent: KlaxonIntent(),
                    phrases: ["Klaxonne avec \(.applicationName)", "Klaxon \(.applicationName)"],
                    shortTitle: "Klaxonner",
                    systemImageName: "speaker.wave.3.fill")
        AppShortcut(intent: PhareIntent(),
                    phrases: ["Allume le phare avec \(.applicationName)", "Phare \(.applicationName)"],
                    shortTitle: "Phare",
                    systemImageName: "lightbulb.fill")
        AppShortcut(intent: BatterieIntent(),
                    phrases: ["Batterie de la roue avec \(.applicationName)", "Batterie \(.applicationName)"],
                    shortTitle: "Batterie",
                    systemImageName: "battery.75percent")
        AppShortcut(intent: PanicIntent(),
                    phrases: ["Alerte panique avec \(.applicationName)", "Au secours \(.applicationName)"],
                    shortTitle: "Alerte panique",
                    systemImageName: "light.beacon.max.fill")
        AppShortcut(intent: SignalerDangerIntent(),
                    phrases: ["Signale un danger avec \(.applicationName)", "Danger \(.applicationName)"],
                    shortTitle: "Signaler un danger",
                    systemImageName: "exclamationmark.triangle.fill")
    }
}
