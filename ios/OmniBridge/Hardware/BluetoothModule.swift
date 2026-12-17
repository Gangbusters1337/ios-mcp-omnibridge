import Foundation
import CoreBluetooth

final class BluetoothModule: NSObject, HardwareModule, CBCentralManagerDelegate, CBPeripheralDelegate {
    let namespace = "ble"
    let methods = [
        "scan",
        "connect",
        "disconnect",
        "read",
        "write"
    ]

    private var central: CBCentralManager?
    private var discovered: [UUID: CBPeripheral] = [:]
    private var scanRecords: [UUID: [String: Any]] = [:]
    private var connectedPeripherals: [UUID: CBPeripheral] = [:]
    private var powerOnContinuations: [CheckedContinuation<Void, Error>] = []
    private var connectContinuations: [UUID: CheckedContinuation<CBPeripheral, Error>] = [:]
    private var discoveryContinuations: [UUID: CheckedContinuation<[[String: Any]], Error>] = [:]
    private var pendingCharDiscoveryCount: [UUID: Int] = [:]
    private var readContinuations: [String: CheckedContinuation<Data, Error>] = [:]
    private var writeContinuations: [String: CheckedContinuation<Void, Error>] = [:]

    private let queue = DispatchQueue(label: "com.omnibridge.ble")

    func handle(method: String, params: [String: Any]) async throws -> Any {
        try await ensurePoweredOn()
        switch method {
        case "scan":
            let duration = max(1.0, min(15.0, params["duration"] as? Double ?? 4.0))
            let serviceStrings = params["service_uuids"] as? [String] ?? []
            let serviceUUIDs = serviceStrings.isEmpty ? nil : serviceStrings.map { CBUUID(string: $0) }
            return try await scan(duration: duration, serviceUUIDs: serviceUUIDs)

        case "connect":
            guard let idStr = params["peripheral_id"] as? String,
                  let uuid = UUID(uuidString: idStr) else {
                throw BridgeError.invalidParams("Invalid peripheral_id UUID")
            }
            let peripheral = try await connectPeripheral(uuid: uuid)
            let services = try await discoverAll(peripheral: peripheral)
            return [
                "connected": true,
                "peripheralId": uuid.uuidString,
                "name": peripheral.name ?? "",
                "services": services
            ]

        case "disconnect":
            guard let idStr = params["peripheral_id"] as? String,
                  let uuid = UUID(uuidString: idStr) else {
                throw BridgeError.invalidParams("Invalid peripheral_id UUID")
            }
            if let p = connectedPeripherals.removeValue(forKey: uuid) ?? discovered[uuid] {
                central?.cancelPeripheralConnection(p)
            }
            return ["disconnected": true, "peripheralId": uuid.uuidString]

        case "read":
            guard let idStr = params["peripheral_id"] as? String,
                  let uuid = UUID(uuidString: idStr),
                  let charStr = params["characteristic_uuid"] as? String else {
                throw BridgeError.invalidParams("Requires peripheral_id and characteristic_uuid")
            }
            guard let p = connectedPeripherals[uuid],
                  let char = findCharacteristic(in: p, uuidString: charStr) else {
                throw BridgeError.unavailable("Connected peripheral or characteristic not found")
            }
            let data = try await readCharacteristic(p, char: char)
            return [
                "base64": data.base64EncodedString(),
                "utf8": String(data: data, encoding: .utf8) ?? "",
                "bytes": data.count
            ]

        case "write":
            guard let idStr = params["peripheral_id"] as? String,
                  let uuid = UUID(uuidString: idStr),
                  let charStr = params["characteristic_uuid"] as? String else {
                throw BridgeError.invalidParams("Requires peripheral_id and characteristic_uuid")
            }
            guard let p = connectedPeripherals[uuid],
                  let char = findCharacteristic(in: p, uuidString: charStr) else {
                throw BridgeError.unavailable("Connected peripheral or characteristic not found")
            }
            let payload: Data
            if let b64 = params["base64"] as? String, let d = Data(base64Encoded: b64) {
                payload = d
            } else if let text = params["utf8"] as? String, let d = text.data(using: .utf8) {
                payload = d
            } else {
                throw BridgeError.invalidParams("Provide base64 or utf8 payload")
            }
            let withoutResponse = params["without_response"] as? Bool ?? false
            try await writeCharacteristic(p, char: char, data: payload, withoutResponse: withoutResponse)
            return ["written": true, "bytes": payload.count]

        default:
            throw BridgeError.unknownMethod("ble.\(method)")
        }
    }

    private func ensurePoweredOn() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                if self.central == nil {
                    self.central = CBCentralManager(delegate: self, queue: self.queue)
                }
                guard let cm = self.central else {
                    cont.resume(throwing: BridgeError.unavailable("BLE manager unavailable"))
                    return
                }
                switch cm.state {
                case .poweredOn:
                    cont.resume(returning: ())
                case .unauthorized:
                    cont.resume(throwing: BridgeError.permissionDenied("Bluetooth permission denied"))
                case .unsupported:
                    cont.resume(throwing: BridgeError.unavailable("Bluetooth LE unsupported"))
                case .poweredOff:
                    cont.resume(throwing: BridgeError.unavailable("Bluetooth is powered off"))
                default:
                    self.powerOnContinuations.append(cont)
                    self.queue.asyncAfter(deadline: .now() + 5.0) {
                        if !self.powerOnContinuations.isEmpty {
                            let waiting = self.powerOnContinuations
                            self.powerOnContinuations.removeAll()
                            waiting.forEach { $0.resume(throwing: BridgeError.unavailable("Bluetooth failed to power on")) }
                        }
                    }
                }
            }
        }
    }

    private func scan(duration: Double, serviceUUIDs: [CBUUID]?) async throws -> [String: Any] {
        queue.sync {
            scanRecords.removeAll()
            central?.scanForPeripherals(withServices: serviceUUIDs, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        let list: [[String: Any]] = queue.sync {
            central?.stopScan()
            return Array(scanRecords.values).sorted {
                ($0["rssi"] as? Int ?? -127) > ($1["rssi"] as? Int ?? -127)
            }
        }
        return ["peripherals": list, "count": list.count]
    }

    private func connectPeripheral(uuid: UUID) async throws -> CBPeripheral {
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                if let existing = self.connectedPeripherals[uuid], existing.state == .connected {
                    cont.resume(returning: existing)
                    return
                }
                var target = self.discovered[uuid]
                if target == nil, let cm = self.central {
                    target = cm.retrievePeripherals(withIdentifiers: [uuid]).first
                }
                guard let peripheral = target, let cm = self.central else {
                    cont.resume(throwing: BridgeError.unavailable("Peripheral \(uuid.uuidString) not found. Run ble.scan first."))
                    return
                }
                peripheral.delegate = self
                self.discovered[uuid] = peripheral
                self.connectContinuations[uuid] = cont
                cm.connect(peripheral, options: nil)
                self.queue.asyncAfter(deadline: .now() + 10.0) {
                    if let pending = self.connectContinuations.removeValue(forKey: uuid) {
                        cm.cancelPeripheralConnection(peripheral)
                        pending.resume(throwing: BridgeError.executionFailed("BLE connect timed out"))
                    }
                }
            }
        }
    }

    private func discoverAll(peripheral: CBPeripheral) async throws -> [[String: Any]] {
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.discoveryContinuations[peripheral.identifier] = cont
                self.pendingCharDiscoveryCount[peripheral.identifier] = 0
                peripheral.discoverServices(nil)
            }
        }
    }

    private func findCharacteristic(in peripheral: CBPeripheral, uuidString: String) -> CBCharacteristic? {
        let target = CBUUID(string: uuidString)
        for service in peripheral.services ?? [] {
            for char in service.characteristics ?? [] {
                if char.uuid == target {
                    return char
                }
            }
        }
        return nil
    }

    private func readCharacteristic(_ peripheral: CBPeripheral, char: CBCharacteristic) async throws -> Data {
        let key = "\(peripheral.identifier.uuidString):\(char.uuid.uuidString)"
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.readContinuations[key] = cont
                peripheral.readValue(for: char)
            }
        }
    }

    private func writeCharacteristic(_ peripheral: CBPeripheral, char: CBCharacteristic, data: Data, withoutResponse: Bool) async throws {
        if withoutResponse {
            queue.async {
                peripheral.writeValue(data, for: char, type: .withoutResponse)
            }
            return
        }
        let key = "\(peripheral.identifier.uuidString):\(char.uuid.uuidString)"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                self.writeContinuations[key] = cont
                peripheral.writeValue(data, for: char, type: .withResponse)
            }
        }
    }

    // MARK: - CBCentralManagerDelegate
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !powerOnContinuations.isEmpty else { return }
        if central.state == .poweredOn {
            let waiting = powerOnContinuations
            powerOnContinuations.removeAll()
            waiting.forEach { $0.resume(returning: ()) }
        } else if central.state == .unauthorized || central.state == .poweredOff || central.state == .unsupported {
            let waiting = powerOnContinuations
            powerOnContinuations.removeAll()
            waiting.forEach { $0.resume(throwing: BridgeError.unavailable("BLE state: \(central.state.rawValue)")) }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        discovered[peripheral.identifier] = peripheral
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString } ?? []
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? false
        scanRecords[peripheral.identifier] = [
            "id": peripheral.identifier.uuidString,
            "name": localName,
            "rssi": RSSI.intValue,
            "services": services,
            "connectable": connectable
        ]
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedPeripherals[peripheral.identifier] = peripheral
        if let cont = connectContinuations.removeValue(forKey: peripheral.identifier) {
            cont.resume(returning: peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if let cont = connectContinuations.removeValue(forKey: peripheral.identifier) {
            cont.resume(throwing: error ?? BridgeError.executionFailed("Failed to connect"))
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connectedPeripherals.removeValue(forKey: peripheral.identifier)
    }

    // MARK: - CBPeripheralDelegate
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let cont = discoveryContinuations[peripheral.identifier] else { return }
        if let error = error {
            discoveryContinuations.removeValue(forKey: peripheral.identifier)
            cont.resume(throwing: error)
            return
        }
        let services = peripheral.services ?? []
        if services.isEmpty {
            discoveryContinuations.removeValue(forKey: peripheral.identifier)
            cont.resume(returning: [])
            return
        }
        pendingCharDiscoveryCount[peripheral.identifier] = services.count
        for s in services {
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let remaining = (pendingCharDiscoveryCount[peripheral.identifier] ?? 1) - 1
        pendingCharDiscoveryCount[peripheral.identifier] = remaining
        guard remaining <= 0, let cont = discoveryContinuations.removeValue(forKey: peripheral.identifier) else { return }

        let result: [[String: Any]] = (peripheral.services ?? []).map { s in
            let chars: [[String: Any]] = (s.characteristics ?? []).map { c in
                [
                    "uuid": c.uuid.uuidString,
                    "properties": c.properties.rawValue
                ]
            }
            return [
                "uuid": s.uuid.uuidString,
                "characteristics": chars
            ]
        }
        cont.resume(returning: result)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let key = "\(peripheral.identifier.uuidString):\(characteristic.uuid.uuidString)"
        guard let cont = readContinuations.removeValue(forKey: key) else { return }
        if let error = error {
            cont.resume(throwing: error)
        } else {
            cont.resume(returning: characteristic.value ?? Data())
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let key = "\(peripheral.identifier.uuidString):\(characteristic.uuid.uuidString)"
        guard let cont = writeContinuations.removeValue(forKey: key) else { return }
        if let error = error {
            cont.resume(throwing: error)
        } else {
            cont.resume(returning: ())
        }
    }
}
