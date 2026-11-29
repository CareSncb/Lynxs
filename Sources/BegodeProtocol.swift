import Foundation

/// Protocole BLE Begode / Gotway / Extreme Bull (firmware d'origine).
/// Trames de 24 octets : 55 AA <données…> <type @18> 18 5A 5A 5A 5A, valeurs big-endian.
/// Le réglage de tiltback reprend la séquence d'EUC World 2.68 : "W", "Y", dizaines, unités.
final class BegodeProtocol: WheelProtocol {
    let brand: WheelBrand = .begode
    var cellCount: Int = 24
    let speedLimitRange: ClosedRange<Int> = 10...99
    private(set) var crcFailures = 0
    private(set) var rejectedFrames = 0

    private var buffer: [UInt8] = []
    private var state = WheelData()

    init() {
        state.brand = .begode
    }

    func reset() {
        buffer.removeAll()
    }

    func initialCommands() -> [WheelCommand] { [] }

    func settingsBlockReason() -> String? {
        state.speedLimitKnown ? nil : "Réglages de la roue pas encore reçus, patiente quelques secondes"
    }

    func speedLimitCommands(kmh: Int) -> [WheelCommand] {
        let tens = UInt8(48 + (kmh / 10) % 10)
        let ones = UInt8(48 + kmh % 10)
        return [
            WheelCommand([0x57], delayAfter: 0.1),   // 'W'
            WheelCommand([0x59], delayAfter: 0.1),   // 'Y'
            WheelCommand([tens], delayAfter: 0.1),
            WheelCommand([ones], delayAfter: 0.1)
        ]
    }

    let supportsSpecialLight = true
    let specialLightLabel = "Stroboscope"

    /// Bip de la roue : « b » (WheelLog).
    func hornCommands() -> [WheelCommand] { [WheelCommand([0x62])] }

    /// Comme WheelLog : chaque réglage est suivi d'un « b » 100 ms après (validation par la roue).
    private func withConfirm(_ c: UInt8) -> [WheelCommand] {
        [WheelCommand([c], delayAfter: 0.1), WheelCommand([0x62])]
    }

    func lightCommands(_ mode: LightMode) -> [WheelCommand] {
        switch mode {
        case .off: return withConfirm(0x45)       // 'E'
        case .on: return withConfirm(0x51)        // 'Q'
        case .special: return withConfirm(0x54)   // 'T' stroboscope
        }
    }

    func pedalsCommands(_ mode: PedalsMode) -> [WheelCommand] {
        switch mode {
        case .hard: return withConfirm(0x68)      // 'h'
        case .medium: return withConfirm(0x66)    // 'f'
        case .soft: return withConfirm(0x73)      // 's'
        }
    }

    func feed(_ data: Data) -> [WheelData] {
        buffer.append(contentsOf: data)
        var results: [WheelData] = []

        while buffer.count >= 24 {
            guard let start = findFrame() else {
                if buffer.count > 23 { buffer.removeFirst(buffer.count - 23) }
                break
            }
            if start > 0 { buffer.removeFirst(start) }
            let frame = Array(buffer[0..<24])
            buffer.removeFirst(24)
            if parse(frame) { results.append(state) } else { rejectedFrames += 1 }
        }
        if buffer.count > 1024 { buffer.removeAll() }
        return results
    }

    private func findFrame() -> Int? {
        guard buffer.count >= 24 else { return nil }
        for i in 0...(buffer.count - 24)
        where buffer[i] == 0x55 && buffer[i + 1] == 0xAA
            && buffer[i + 20] == 0x5A && buffer[i + 21] == 0x5A
            && buffer[i + 22] == 0x5A && buffer[i + 23] == 0x5A {
            return i
        }
        return nil
    }

    private func parse(_ f: [UInt8]) -> Bool {
        let scale = Double(cellCount) / 16.0   // la tension brute est donnée pour 16S (67,2 V)
        switch f[18] {
        case 0x00:
            let voltage = Double(Bytes.u16be(f, 2)) / 100.0 * scale
            let speed = Double(Bytes.s16be(f, 4)) * 0.036
            guard voltage > 10, voltage < 250, abs(speed) < 150 else { return false }
            state.voltage = voltage
            state.speed = speed
            state.tripDistance = Double(Bytes.u32be(f, 6)) / 1000.0
            state.phaseCurrent = Double(Bytes.s16be(f, 10)) / 100.0
            state.temperature = Double(Bytes.s16be(f, 12)) / 340.0 + 36.53   // capteur MPU6050
            state.pwm = abs(Double(Bytes.s16be(f, 14))) / 10.0
            state.hasPWM = true
            state.batteryPercent = estimateBattery(voltage: voltage, cells: cellCount)
            return true
        case 0x04:
            state.totalDistance = Double(Bytes.u32be(f, 2)) / 1000.0
            let settings = Bytes.u16be(f, 6)
            state.pedalsMode = (settings >> 13) & 0x03
            let tiltback = Bytes.u16be(f, 10)
            state.speedLimit = tiltback >= 100 ? 0 : Double(tiltback)   // 0 = tiltback désactivé
            state.speedLimitKnown = true
            return true
        default:
            return true   // autres trames (firmware, BMS…) ignorées
        }
    }

    // MARK: - Réglages de l'appli officielle Begode (décompilée : WheelCommandBuilder)
    // Chaque octet est envoyé séparément avec un petit délai, comme EUC World / WheelLog.

    private func seq(_ chars: [UInt8]) -> [WheelCommand] {
        chars.map { WheelCommand([$0], delayAfter: 0.12) }
    }
    private static func clamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int { min(max(v, lo), hi) }
    private static func digit(_ v: Int) -> UInt8 { UInt8(48 + (v % 10)) }
    /// Deux chiffres ASCII (dizaines, unités) comme SetPedalSpeed / SetPowerAlarm.
    private static func twoDigits(_ v: Int) -> [UInt8] { [UInt8(48 + (v / 10) % 10), UInt8(48 + v % 10)] }

    /// Volume du buzzer (1–9). Officiel : 'W' 'B' <chiffre>.
    func begodeBeeperVolume(_ v: Int) -> [WheelCommand] { seq([0x57, 0x42, Self.digit(Self.clamp(v, 1, 9))]) }
    /// Alarme de puissance en % (50–90, pas de 5). Officiel : 'W' 'P' <dizaines><unités>.
    func begodePowerAlarm(_ v: Int) -> [WheelCommand] {
        let c = (Self.clamp(v, 50, 90) / 5) * 5
        return seq([0x57, 0x50] + Self.twoDigits(c))
    }
    /// Mode d'ambiance / éclairage (0–9). 'W' 'M' <chiffre>.
    func begodeAmbientMode(_ v: Int) -> [WheelCommand] { seq([0x57, 0x4D, Self.digit(Self.clamp(v, 0, 9))]) }
    /// Compensation d'angle des pédales (0–9). 'W' 'R' <chiffre>.
    func begodeAngleCompensation(_ v: Int) -> [WheelCommand] { seq([0x57, 0x52, Self.digit(Self.clamp(v, 0, 9))]) }
    /// Réglage « bridge » (0–9). 'W' 'U' <chiffre>.
    func begodeBridge(_ v: Int) -> [WheelCommand] { seq([0x57, 0x55, Self.digit(Self.clamp(v, 0, 9))]) }
    /// Désaturation / aimant faible (0–9). 'W' 'C' <chiffre>.
    func begodeWeakMagnetic(_ v: Int) -> [WheelCommand] { seq([0x57, 0x43, Self.digit(Self.clamp(v, 0, 9))]) }
    /// Fermeture du tilt (0–9). 'W' 'X' <chiffre>.
    func begodeTiltClose(_ v: Int) -> [WheelCommand] { seq([0x57, 0x58, Self.digit(Self.clamp(v, 0, 9))]) }
    /// Limite de courant (0–9). 'W' 'l' <chiffre>.
    func begodeCurrentLimit(_ v: Int) -> [WheelCommand] { seq([0x57, 0x6C, Self.digit(Self.clamp(v, 0, 9))]) }
    /// Palier d'arrêt en tilt : 0 → '>', 1 → '=', 2 → '<'.
    func begodeTiltShutdownGear(_ i: Int) -> [WheelCommand] { seq([[0x3E, 0x3D, 0x3C][Self.clamp(i, 0, 2)]]) }
    /// Ratio de réduction (taille de roue) : 60 → '<', 48 → '=', 45 → '>'.
    func begodeReductionRatio(_ r: Int) -> [WheelCommand] {
        let c: UInt8 = r >= 60 ? 0x3C : (r >= 48 ? 0x3D : 0x3E)
        return seq([c])
    }
    /// Niveaux d'alarme : 0 = première coupée ('u'), 1 = deuxième coupée ('i'), 2 = toutes actives ('0').
    func begodeAlarmLevel(_ level: Int) -> [WheelCommand] { seq([[0x75, 0x69, 0x30][Self.clamp(level, 0, 2)]]) }
    func begodeBrakeCutoff(_ on: Bool) -> [WheelCommand] { seq([on ? 0x65 : 0x78]) }     // 'e' / 'x'
    func begodeRunModeSwitch() -> [WheelCommand] { seq([0x2B, 0x2D]) }                    // '+' '-'
    func begodeCalibrate() -> [WheelCommand] { seq([0x63, 0x79]) }                        // 'c' 'y'
    func begodeUnits(miles: Bool) -> [WheelCommand] { seq([miles ? 0x6D : 0x67]) }        // 'm' / 'g'

    // MARK: - Mode EXPERT (décodé de DarknessBot) — réglage fin PID. DANGEREUX.
    // Code à deux lettres + valeur en chiffres ASCII, comme les commandes 'W_' officielles.
    // L'échelle exacte des valeurs reste à confirmer sur une roue d'essai.

    /// Envoie un code expert à deux lettres suivi de la valeur en chiffres (ex. "hp" + "42").
    func begodeExpert(_ code: String, _ value: Int) -> [WheelCommand] {
        var bytes = Array(code.utf8)
        bytes += Array(String(max(0, value)).utf8)
        return seq(bytes)
    }

    /// Codes du mode expert Begode (confirmés : WB=volume, WM=ambiance, cy=calibrage concordent avec l'officiel).
    static let expertCodes: [(code: String, label: String, range: ClosedRange<Int>)] = [
        ("hp", "Équilibre — gain P (hp)", 0...99),
        ("hi", "Équilibre — gain I (hi)", 0...99),
        ("hd", "Équilibre — gain D (hd)", 0...99),
        ("cp", "Courant moteur — gain P (cp)", 0...99),
        ("ci", "Courant moteur — gain I (ci)", 0...99),
        ("dp", "Courant moteur — gain DP (dp)", 0...99),
        ("di", "Courant moteur — gain DI (di)", 0...99),
        ("hc", "Compensation dynamique (hc)", 0...99),
        ("hf", "Filtre de compensation (hf)", 0...99),
        ("ac", "Compensation d'accélération (ac)", 0...99),
        ("tc", "Compensation de virage (tc)", 0...99),
        ("rs", "Angle de rotation custom (rs)", 0...99),
        ("BA", "Ampérage de freinage (BA)", 0...99),
        ("WP", "Limite de PWM (WP)", 30...100),
    ]
}
