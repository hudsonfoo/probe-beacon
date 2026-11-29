import Foundation
import CoreBluetooth

// MARK: - Profile IDs

enum ThermometerProfileID: String, CaseIterable, Codable, Identifiable {
    case thermoworksBluedot = "thermoworks-bluedot"
    case meater = "meater"
    case thermapenBlue = "thermapen-blue"
    case inkbirdIBBQ = "inkbird-ibbq"
    /// Chef iQ iQ Sense / CQ60 probes. Temperatures arrive in BLE advertisements, not a GATT connection.
    case chefIqSense = "chefiq-iq-sense"
    case autoDetect = "auto-detect"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .thermoworksBluedot: "ThermoWorks BlueDOT"
        case .meater: "MEATER"
        case .thermapenBlue: "Thermapen Blue"
        case .inkbirdIBBQ: "Inkbird iBBQ"
        case .chefIqSense: "Chef iQ Sense"
        case .autoDetect: "Auto-detect"
        }
    }

    var pairingHint: String {
        switch self {
        case .thermoworksBluedot: "Wake the BlueDOT; we use its BLE temperature stream."
        case .meater: "Insert MEATER into the charger briefly, then place probe nearby."
        case .thermapenBlue: "Open the probe, connect in range, press Transfer to send a reading."
        case .inkbirdIBBQ: "Power on the iBBQ / Inkbird grill unit with probes plugged in."
        case .chefIqSense: "Take the probe off the Smart Hub. We read its Bluetooth broadcasts (food and ambient). The hub’s Wi‑Fi cloud link isn’t used, so keep the probe in Bluetooth range of this Mac."
        case .autoDetect: "We’ll connect and infer the temperature format from GATT data."
        }
    }
}

struct TemperatureDecodeResult: Equatable {
    var fahrenheit: Double
    var raw: Int32
    var detail: String?
}

struct HeuristicDecodeCandidate: Equatable {
    var fahrenheit: Double
    var confidence: Double
    var method: String
}

// MARK: - Well-known UUIDs

enum GATTUUID {
    static let healthThermometerService = CBUUID(string: "1809")
    static let temperatureMeasurement = CBUUID(string: "2A1C")
    static let temperatureCelsius = CBUUID(string: "2A6E")
    static let temperatureFahrenheit = CBUUID(string: "2A1F")
    static let environmentalSensing = CBUUID(string: "181A")

    static let bluedotTemp = CBUUID(string: "783F2991-23E0-4BDC-AC16-78601BD84B39")
    static let meaterService = CBUUID(string: "A75CC7FC-C956-488F-AC2A-2DBC08B63A04")
    static let meaterTemp = CBUUID(string: "7EDDA774-045E-4BBF-909B-45D1991A2876")
    static let inkbirdService = CBUUID(string: "0000FFF0-0000-1000-8000-00805F9B34FB")
    static let inkbirdRealtime = CBUUID(string: "0000FFF4-0000-1000-8000-00805F9B34FB")
    static let inkbirdSettings = CBUUID(string: "0000FFF5-0000-1000-8000-00805F9B34FB")
}

// MARK: - Discovery

struct ThermometerProfile: Equatable {
    let id: ThermometerProfileID
    let namePatterns: [String]
    let advertisedServiceUUIDs: [CBUUID]

    func matches(peripheralName: String, advertisementServiceUUIDs: [CBUUID]) -> Bool {
        let lower = peripheralName.lowercased()
        let nameHit = namePatterns.contains { pattern in
            lower.contains(pattern.lowercased())
        }
        if !nameHit, advertisedServiceUUIDs.isEmpty { return false }
        if !nameHit { return false }
        if advertisedServiceUUIDs.isEmpty { return true }
        return advertisedServiceUUIDs.contains { adv in
            self.advertisedServiceUUIDs.contains { $0.uuidString == adv.uuidString }
        } || advertisedServiceUUIDs.isEmpty
    }
}

enum ThermometerProfileRegistry {
    static let catalog: [ThermometerProfile] = [
        ThermometerProfile(
            id: .thermoworksBluedot,
            namePatterns: ["bluedot"],
            advertisedServiceUUIDs: []
        ),
        ThermometerProfile(
            id: .meater,
            namePatterns: ["meater"],
            advertisedServiceUUIDs: [GATTUUID.meaterService]
        ),
        ThermometerProfile(
            id: .thermapenBlue,
            namePatterns: ["thermapen", "thermapen one", "thermapenone"],
            advertisedServiceUUIDs: []
        ),
        ThermometerProfile(
            id: .inkbirdIBBQ,
            namePatterns: ["ibbq", "xbbq", "inkbird", "ibt-", "idt-"],
            advertisedServiceUUIDs: [GATTUUID.inkbirdService, CBUUID(string: "FFF0")]
        ),
        ThermometerProfile(
            id: .chefIqSense,
            namePatterns: ["cq60", "cq50", "cq30"],
            advertisedServiceUUIDs: []
        ),
    ]

    static func profile(for id: String) -> ThermometerProfileID {
        ThermometerProfileID(rawValue: id) ?? .autoDetect
    }

    static func inferProfile(
        peripheralName: String,
        advertisementServiceUUIDs: [CBUUID],
        preferred: ThermometerProfileID?
    ) -> ThermometerProfileID {
        if let preferred, preferred != .autoDetect { return preferred }
        for p in catalog {
            if p.matches(peripheralName: peripheralName, advertisementServiceUUIDs: advertisementServiceUUIDs) {
                return p.id
            }
        }
        return .autoDetect
    }
}

// MARK: - Decoders

enum TemperatureDecoders {
    private static let foodMinF = -40.0
    private static let foodMaxF = 572.0

    static func plausible(_ f: Double) -> Bool {
        f.isFinite && f >= foodMinF && f <= foodMaxF
    }

    static func celsiusToF(_ c: Double) -> Double { c * 9 / 5 + 32 }

    static func decode(profileId: ThermometerProfileID, characteristic: CBUUID, data: Data) -> TemperatureDecodeResult? {
        switch profileId {
        case .thermoworksBluedot:
            return decodeBlueDOT(data)
        case .meater:
            if characteristic == GATTUUID.meaterTemp || data.count >= 6 {
                return decodeMEATER(data)
            }
            return nil
        case .inkbirdIBBQ:
            if characteristic == GATTUUID.inkbirdRealtime || data.count >= 2 {
                return decodeInkbirdRealtime(data, channel: 0)
            }
            return nil
        case .chefIqSense:
            return nil
        case .thermapenBlue:
            if let r = decodeBlueDOT(data) { return r }
            if characteristic == GATTUUID.temperatureMeasurement {
                return decodeHealthThermometerMeasurement(data)
            }
            if characteristic == GATTUUID.temperatureCelsius {
                return decodeSInt16Scaled(data, divisor: 100, unitIsCelsius: true, method: "GATT 0x2A6E")
            }
            return nil
        case .autoDetect:
            return nil
        }
    }

    static func decodeBlueDOT(_ data: Data) -> TemperatureDecodeResult? {
        let bytes = [UInt8](data)
        guard bytes.count >= 5 else { return nil }
        let raw =
            Int32(bytes[1]) |
            (Int32(bytes[2]) << 8) |
            (Int32(bytes[3]) << 16) |
            (Int32(bytes[4]) << 24)
        let f = Double(raw)
        guard plausible(f) else { return nil }
        return TemperatureDecodeResult(fahrenheit: f, raw: raw, detail: "BlueDOT / ETI int32 °F")
    }

    static func decodeMEATER(_ data: Data) -> TemperatureDecodeResult? {
        guard data.count >= 2 else { return nil }
        let bytes = [UInt8](data)
        let tip = Int16(bytes[0]) | (Int16(bytes[1]) << 8)
        let tipC = (Double(tip) + 8) / 16.0
        let f = celsiusToF(tipC)
        guard plausible(f) else { return nil }
        return TemperatureDecodeResult(fahrenheit: f, raw: Int32(tip), detail: "MEATER tip")
    }

    static func decodeInkbirdRealtime(_ data: Data, channel: Int) -> TemperatureDecodeResult? {
        let offset = channel * 2
        guard data.count >= offset + 2 else { return nil }
        let bytes = [UInt8](data)
        let raw = Int16(bitPattern: UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8))
        if raw == 0x7FFE { return nil }
        let c = Double(raw) / 10.0
        let f = celsiusToF(c)
        guard plausible(f) else { return nil }
        return TemperatureDecodeResult(fahrenheit: f, raw: Int32(raw), detail: "Inkbird probe \(channel + 1)")
    }

    static func decodeHealthThermometerMeasurement(_ data: Data) -> TemperatureDecodeResult? {
        guard data.count >= 5 else { return nil }
        let flags = data[data.startIndex]
        let tempBytes = data.subdata(in: data.index(data.startIndex, offsetBy: 1)..<data.index(data.startIndex, offsetBy: 5))
        var value: Float = 0
        _ = withUnsafeMutableBytes(of: &value) { tempBytes.copyBytes(to: $0) }
        var f = Double(value)
        if (flags & 0x01) == 0 { f = celsiusToF(f) }
        guard plausible(f) else { return nil }
        return TemperatureDecodeResult(fahrenheit: f, raw: Int32(value.bitPattern), detail: "BLE Health Thermometer")
    }

    static func decodeSInt16Scaled(_ data: Data, divisor: Double, unitIsCelsius: Bool, method: String) -> TemperatureDecodeResult? {
        guard data.count >= 2 else { return nil }
        let bytes = [UInt8](data)
        let raw = Int16(bitPattern: UInt16(bytes[0]) | (UInt16(bytes[1]) << 8))
        var v = Double(raw) / divisor
        if unitIsCelsius { v = celsiusToF(v) }
        guard plausible(v) else { return nil }
        return TemperatureDecodeResult(fahrenheit: v, raw: Int32(raw), detail: method)
    }

    /// Try many shapes; return ranked candidates for unknown devices.
    static func heuristicCandidates(data: Data) -> [HeuristicDecodeCandidate] {
        var out: [HeuristicDecodeCandidate] = []
        func add(_ f: Double, _ conf: Double, _ method: String) {
            guard plausible(f) else { return }
            out.append(HeuristicDecodeCandidate(fahrenheit: f, confidence: conf, method: method))
        }

        if let r = decodeBlueDOT(data) { add(r.fahrenheit, 0.92, r.detail ?? "bluedot") }
        if let r = decodeMEATER(data) { add(r.fahrenheit, 0.9, r.detail ?? "meater") }
        if let r = decodeHealthThermometerMeasurement(data) { add(r.fahrenheit, 0.88, r.detail ?? "2A1C") }
        if let r = decodeSInt16Scaled(data, divisor: 100, unitIsCelsius: true, method: "sint16 /100 °C") {
            add(r.fahrenheit, 0.75, r.detail ?? "")
        }
        if let r = decodeSInt16Scaled(data, divisor: 10, unitIsCelsius: true, method: "sint16 /10 °C") {
            add(r.fahrenheit, 0.72, r.detail ?? "")
        }
        if let r = decodeSInt16Scaled(data, divisor: 1, unitIsCelsius: false, method: "sint16 whole °F") {
            add(r.fahrenheit, 0.65, r.detail ?? "")
        }
        if data.count >= 4 {
            let bytes = [UInt8](data)
            let u32 = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
            add(Double(u32) / 10.0, 0.55, "uint32 /10")
            var f: Float = 0
            let sub = data.prefix(4)
            _ = withUnsafeMutableBytes(of: &f) { sub.copyBytes(to: $0) }
            add(Double(f), 0.5, "float32")
            add(celsiusToF(Double(f)), 0.48, "float32 as °C")
        }
        if data.count >= 2, let r = decodeInkbirdRealtime(data, channel: 0) {
            add(r.fahrenheit, 0.7, r.detail ?? "inkbird ch1")
        }

        return out.sorted { $0.confidence > $1.confidence }
    }

    static func bestHeuristic(data: Data, minimumConfidence: Double = 0.55) -> TemperatureDecodeResult? {
        guard let top = heuristicCandidates(data: data).first, top.confidence >= minimumConfidence else { return nil }
        return TemperatureDecodeResult(
            fahrenheit: top.fahrenheit,
            raw: Int32(top.fahrenheit.rounded()),
            detail: "Auto: \(top.method)"
        )
    }
}

// MARK: - Chef iQ Sense advertisements

enum ChefIqAdvertisementKind: Equatable {
    case probe(ChefIqProbeReading)
    case hub
}

struct ChefIqProbeReading: Equatable {
    var foodFahrenheit: Double?
    var ambientFahrenheit: Double?
    var batteryPercent: Int?
    var detail: String
}

/// Passive BLE manufacturer advertisements from Chef iQ iQ Sense probes (CQ60 and the same protocol).
///
/// The Smart Hub is a Wi‑Fi appliance. It advertises under the same company id but does not carry
/// temperatures. Probe packets follow the layout documented by the Home Assistant `chefiq-ble` parser:
/// company id `0x05CD`, signed little-endian tenths of a degree Celsius, protocol majors 2–5.
enum ChefIqAdvertisements {
    static let companyID: UInt16 = 0x05CD
    private static let maxProbePayloadLength = 18
    private static let tempMinC = -40.0
    private static let tempMaxC = 600.0
    private static let sentinelMinRaw: Int16 = 32000

    private struct TemperatureLayout {
        var ambient: Int
        var food: Int
        var tips: [Int] = []
        var battery: Int?
        var soc: Int?

        var minimumLength: Int {
            ([ambient, food] + tips).map { $0 + 2 }.max() ?? 0
        }
    }

    static func classify(manufacturerData: Data, localName: String) -> ChefIqAdvertisementKind? {
        let bytes = [UInt8](manufacturerData)
        let hasCompanyID = bytes.count >= 2 && UInt16(bytes[0]) | (UInt16(bytes[1]) << 8) == companyID
        let payload = hasCompanyID ? Array(bytes.dropFirst(2)) : bytes
        if payload.count > maxProbePayloadLength {
            if hasCompanyID || localName.lowercased().contains("iq sense") {
                return .hub
            }
            return nil
        }
        guard let reading = parseProbe(payload, localName: localName) else { return nil }
        return .probe(reading)
    }

    private static func parseProbe(_ payload: [UInt8], localName: String) -> ChefIqProbeReading? {
        guard payload.count >= 2 else { return nil }
        let packetType = Int(payload[0] & 0x0F)
        let major = Int(payload[1] >> 4)
        guard (2 ... 5).contains(major) else { return nil }
        guard matchesLayout(payload, packetType: packetType, major: major, localName: localName) else { return nil }

        switch packetType {
        case 0x1:
            guard let layout = temperatureLayout(major: major) else { return nil }
            return readingFromTemperature(payload, layout: layout)
        case 0x3:
            var reading = ChefIqProbeReading(detail: "Chef iQ status")
            if major >= 5, payload.count > 8 {
                reading.batteryPercent = percent(payload[8])
            }
            return reading
        case 0x0:
            return ChefIqProbeReading(detail: "Chef iQ name")
        default:
            return nil
        }
    }

    private static func temperatureLayout(major: Int) -> TemperatureLayout? {
        switch major {
        case 5:
            return TemperatureLayout(ambient: 2, food: 4, tips: [6, 8, 10, 12])
        case 4:
            return TemperatureLayout(ambient: 4, food: 6, tips: [8, 10, 12], battery: 2, soc: 3)
        case 2, 3:
            return TemperatureLayout(ambient: 12, food: 10, battery: major == 3 ? 8 : nil, soc: 9)
        default:
            return nil
        }
    }

    private static func matchesLayout(_ payload: [UInt8], packetType: Int, major: Int, localName: String) -> Bool {
        switch packetType {
        case 0x0:
            if knownProbeModel(localName) { return true }
            guard payload.count >= 14 else { return false }
            let field = Data(payload[2 ..< 14])
            guard let text = String(data: field, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespaces)),
                  !text.isEmpty
            else { return false }
            return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_") }
        case 0x1:
            guard let layout = temperatureLayout(major: major), payload.count >= layout.minimumLength else { return false }
            return ([layout.ambient, layout.food] + layout.tips).allSatisfy { isTemperatureField(payload, offset: $0) }
        case 0x3:
            guard major >= 4 else { return false }
            let minimum = major >= 5 ? 10 : 8
            return payload.count >= minimum
        default:
            return false
        }
    }

    private static func readingFromTemperature(_ payload: [UInt8], layout: TemperatureLayout) -> ChefIqProbeReading {
        var reading = ChefIqProbeReading(detail: "Chef iQ food")
        if let offset = layout.battery {
            reading.batteryPercent = percent(payload[offset])
        }
        reading.ambientFahrenheit = fahrenheit(payload, offset: layout.ambient)
        reading.foodFahrenheit = fahrenheit(payload, offset: layout.food)
        return reading
    }

    private static func knownProbeModel(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper.contains("CQ60") || upper.contains("CQ50") || upper.contains("CQ30")
    }

    private static func isTemperatureField(_ payload: [UInt8], offset: Int) -> Bool {
        guard let raw = rawTemperature(payload, offset: offset) else { return false }
        if raw >= sentinelMinRaw { return true }
        let celsius = Double(raw) / 10
        return celsius >= tempMinC && celsius <= tempMaxC
    }

    private static func fahrenheit(_ payload: [UInt8], offset: Int) -> Double? {
        guard let raw = rawTemperature(payload, offset: offset), raw < sentinelMinRaw else { return nil }
        let celsius = Double(raw) / 10
        guard celsius >= tempMinC, celsius <= tempMaxC else { return nil }
        let fahrenheit = celsius * 9 / 5 + 32
        guard fahrenheit.isFinite else { return nil }
        return fahrenheit
    }

    private static func rawTemperature(_ payload: [UInt8], offset: Int) -> Int16? {
        guard payload.count >= offset + 2 else { return nil }
        return Int16(bitPattern: UInt16(payload[offset]) | (UInt16(payload[offset + 1]) << 8))
    }

    private static func percent(_ byte: UInt8) -> Int? {
        let value = Int(byte)
        guard (0 ... 100).contains(value) else { return nil }
        return value
    }
}

// MARK: - GATT setup

enum ThermometerGATTPlanner {
    struct Plan {
        var notifyUUIDs: [CBUUID]
        var readUUIDs: [CBUUID]
        var writeCommands: [(uuid: CBUUID, payload: Data)]
    }

    static func plan(for profileId: ThermometerProfileID) -> Plan {
        switch profileId {
        case .thermoworksBluedot:
            return Plan(notifyUUIDs: [GATTUUID.bluedotTemp], readUUIDs: [], writeCommands: [])
        case .meater:
            return Plan(notifyUUIDs: [GATTUUID.meaterTemp], readUUIDs: [GATTUUID.meaterTemp], writeCommands: [])
        case .thermapenBlue:
            return Plan(
                notifyUUIDs: [GATTUUID.bluedotTemp, GATTUUID.temperatureMeasurement, GATTUUID.temperatureCelsius, GATTUUID.temperatureFahrenheit],
                readUUIDs: [GATTUUID.temperatureCelsius, GATTUUID.temperatureFahrenheit],
                writeCommands: []
            )
        case .inkbirdIBBQ:
            return Plan(
                notifyUUIDs: [GATTUUID.inkbirdRealtime],
                readUUIDs: [],
                writeCommands: [(GATTUUID.inkbirdSettings, Data([0x0B, 0x01, 0x00, 0x00, 0x00, 0x00]))]
            )
        case .chefIqSense:
            return Plan(notifyUUIDs: [], readUUIDs: [], writeCommands: [])
        case .autoDetect:
            return Plan(
                notifyUUIDs: [GATTUUID.temperatureMeasurement, GATTUUID.temperatureCelsius, GATTUUID.temperatureFahrenheit, GATTUUID.bluedotTemp],
                readUUIDs: [GATTUUID.temperatureCelsius, GATTUUID.temperatureFahrenheit],
                writeCommands: []
            )
        }
    }

    static func interestingCharacteristicUUIDs(for profileId: ThermometerProfileID) -> [CBUUID] {
        let plan = plan(for: profileId)
        return Array(Set(plan.notifyUUIDs + plan.readUUIDs + plan.writeCommands.map(\.uuid)))
    }

    /// For auto-detect, subscribe to every characteristic that supports notify/indicate.
    static func shouldSubscribeAuto(characteristic: CBCharacteristic) -> Bool {
        characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate)
    }
}
