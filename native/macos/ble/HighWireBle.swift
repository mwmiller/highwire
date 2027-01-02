// HighWire BLE helper for macOS.
//
// Owns CoreBluetooth for both roles and speaks one JSON object per line
// over stdin/stdout. The GATT layout is described in guides/ble-gatt.md.
//
// Commands (stdin):
//   {"cmd":"advertise","key":"<base64 32-byte key>"}
//   {"cmd":"scan"}
//   {"cmd":"connect","key":"<base64>","attempt":"<id>","timeoutMs":30000}
//   {"cmd":"disconnect","link":"<link id>"}
//   {"cmd":"send","link":"<link id>","data":"<base64>"}
//
// Events (stdout):
//   {"event":"discovered","key":"<base64>"}
//   {"event":"up","link":"<id>","key":"<base64>","role":"central","attempt":"<id>"}
//   {"event":"up","link":"<id>","key":"<base64>","role":"peripheral"}
//   {"event":"failed","key":"<base64>","attempt":"<id>","reason":"<reason>"}
//   {"event":"data","link":"<id>","data":"<base64>"}
//   {"event":"down","link":"<id>","reason":"<reason>"}

import Foundation
import CoreBluetooth

let serviceUUID = CBUUID(string: "5B1E0000-9C3A-4D7E-8F01-485759524500")
let identityUUID = CBUUID(string: "5B1E0001-9C3A-4D7E-8F01-485759524500")
let dataUUID = CBUUID(string: "5B1E0002-9C3A-4D7E-8F01-485759524500")

// Writes and notifications are capped below the common ATT payload so
// the stack never sees an oversized update. A connection with a smaller
// payload limit can carry less per packet; the receiver reassembles the
// stream, so chunk boundaries carry no meaning.
let chunkSize = 180

func emit(_ payload: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
          let line = String(data: data, encoding: .utf8) else { return }
    print(line)
    fflush(stdout)
}

func b64(_ data: Data) -> String {
    data.base64EncodedString()
}

func emitFailed(key: Data, attempt: String, reason: String) {
    emit(["event": "failed", "key": b64(key), "attempt": attempt, "reason": reason])
}

func emitDown(link: String, reason: String = "closed") {
    emit(["event": "down", "link": link, "reason": reason])
}

final class Helper: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, CBPeripheralManagerDelegate {
    struct Dial {
        let peripheral: CBPeripheral
        let key: Data
        let attempt: String
        let work: DispatchWorkItem
        var helloSent = false
    }

    struct CentralLink {
        let link: String
        let peripheral: CBPeripheral
        let characteristic: CBCharacteristic
    }

    struct PeripheralLink {
        let link: String
        let central: CBCentral
    }

    let loopback: Bool
    var central: CBCentralManager!
    var peripheralManager: CBPeripheralManager!

    var localKey: Data?
    var identityChar: CBMutableCharacteristic?
    var dataChar: CBMutableCharacteristic?
    var serviceAdded = false
    var servicePublished = false
    var advertising = false
    var scanWanted = false

    var nextLinkSeq = 0

    // Test mode: no CoreBluetooth, just the JSON protocol and an echo
    // transport. Used by the integration test.
    var loopbackKey: Data?
    var loopbackLink: String?

    var peripheralsByKey: [Data: CBPeripheral] = [:]
    var keyByPeripheral: [UUID: Data] = [:]

    // Central state. A discovery connection only reads the Identity
    // characteristic. A dial connection subscribes, writes hello, waits
    // for the write to land, then becomes a central link.
    var discoveries: Set<UUID> = []
    var dials: [UUID: Dial] = [:]
    var waitingDials: [UUID: Dial] = [:]
    var closingCentrals: Set<UUID> = []
    var centralLinks: [UUID: CentralLink] = [:]

    // Peripheral state. awaitingHello marks centrals that subscribed and
    // have not yet sent their 32-byte public key hello on Stream.
    var awaitingHello: Set<UUID> = []
    var peripheralLinks: [UUID: PeripheralLink] = [:]
    var peripheralQueues: [UUID: [Data]] = [:]

    init(loopback: Bool) {
        self.loopback = loopback
        super.init()

        if !loopback {
            central = CBCentralManager(delegate: self, queue: .main)
            peripheralManager = CBPeripheralManager(delegate: self, queue: .main)
        }
    }

    func nextLinkId(_ prefix: String) -> String {
        nextLinkSeq += 1
        return "\(prefix)-\(nextLinkSeq)"
    }

    // -- commands ---------------------------------------------------------

    func handle(command: [String: Any]) {
        if loopback {
            handleLoopback(command)
            return
        }

        guard let cmd = command["cmd"] as? String else { return }

        switch cmd {
        case "advertise":
            guard let encoded = command["key"] as? String,
                  let key = Data(base64Encoded: encoded), key.count == 32 else { return }
            localKey = key
            identityChar?.value = key
            advertising = true
            startAdvertising()

        case "scan":
            scanWanted = true
            startScan()

        case "connect":
            guard let encoded = command["key"] as? String,
                  let key = Data(base64Encoded: encoded),
                  let attempt = command["attempt"] as? String else { return }
            let timeoutMs = command["timeoutMs"] as? Int ?? 30_000
            connect(key: key, attempt: attempt, timeoutMs: timeoutMs)

        case "disconnect":
            if let link = command["link"] as? String {
                disconnect(link: link)
            }

        case "send":
            if let link = command["link"] as? String,
               let encoded = command["data"] as? String,
               let data = Data(base64Encoded: encoded) {
                send(link: link, data: data)
            }

        default:
            break
        }
    }

    func handleLoopback(_ command: [String: Any]) {
        guard let cmd = command["cmd"] as? String else { return }

        switch cmd {
        case "advertise":
            guard let encoded = command["key"] as? String,
                  let key = Data(base64Encoded: encoded), key.count == 32 else { return }
            loopbackKey = key

        case "scan":
            guard let key = loopbackKey else { return }
            emit(["event": "discovered", "key": b64(key)])

        case "connect":
            guard let encoded = command["key"] as? String,
                  let key = Data(base64Encoded: encoded),
                  let attempt = command["attempt"] as? String else { return }
            let link = nextLinkId("loop")
            loopbackLink = link
            emit([
                "event": "up",
                "link": link,
                "key": b64(key),
                "role": "central",
                "attempt": attempt
            ])

        case "send":
            guard let link = command["link"] as? String,
                  link == loopbackLink,
                  let encoded = command["data"] as? String,
                  let data = Data(base64Encoded: encoded) else { return }
            emit(["event": "data", "link": link, "data": b64(data)])

        case "disconnect":
            guard let link = command["link"] as? String, link == loopbackLink else { return }
            loopbackLink = nil
            emit(["event": "down", "link": link, "reason": "closed"])

        default:
            break
        }
    }

    func startScan() {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(
            withServices: [serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    func startAdvertising() {
        guard peripheralManager.state == .poweredOn,
              servicePublished,
              localKey != nil else { return }
        peripheralManager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
            CBAdvertisementDataLocalNameKey: "HighWire"
        ])
    }

    func connect(key: Data, attempt: String, timeoutMs: Int) {
        guard let peripheral = peripheralsByKey[key] else {
            emitFailed(key: key, attempt: attempt, reason: "not_found")
            return
        }

        let id = peripheral.identifier

        guard dials[id] == nil,
              waitingDials[id] == nil,
              centralLinks[id] == nil,
              !discoveries.contains(id) else {
            emitFailed(key: key, attempt: attempt, reason: "connect_failed")
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }

            if let dial = self.dials[id], dial.key == key, dial.attempt == attempt {
                self.failDial(id, reason: "timeout")
            } else if let dial = self.waitingDials[id], dial.key == key, dial.attempt == attempt {
                self.waitingDials.removeValue(forKey: id)
                dial.work.cancel()
                emitFailed(key: key, attempt: attempt, reason: "timeout")
            }
        }

        let dial = Dial(peripheral: peripheral, key: key, attempt: attempt, work: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(timeoutMs), execute: work)

        if closingCentrals.contains(id) {
            // The previous connection to this peripheral is still winding
            // down. Connect once CoreBluetooth reports it disconnected.
            waitingDials[id] = dial
            return
        }

        dials[id] = dial
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func disconnect(link: String) {
        if let entry = centralLinks.first(where: { $0.value.link == link }) {
            dropCentralLink(entry.key, reason: "closed")
            closeConnection(entry.value.peripheral)
            return
        }

        if let entry = peripheralLinks.first(where: { $0.value.link == link }) {
            dropPeripheralLink(entry.key, reason: "closed")
        }
    }

    // Cancel a connection that is no longer needed, and remember that the
    // cancel is intentional so its disconnect callback stays quiet.
    func closeConnection(_ peripheral: CBPeripheral) {
        guard peripheral.state != .disconnected else { return }
        closingCentrals.insert(peripheral.identifier)
        central.cancelPeripheralConnection(peripheral)
    }

    func dropCentralLink(_ id: UUID, reason: String) {
        guard let link = centralLinks.removeValue(forKey: id) else { return }
        emitDown(link: link.link, reason: reason)
    }

    func dropPeripheralLink(_ id: UUID, reason: String) {
        awaitingHello.remove(id)
        peripheralQueues.removeValue(forKey: id)

        guard let link = peripheralLinks.removeValue(forKey: id) else { return }
        emitDown(link: link.link, reason: reason)
    }

    func send(link: String, data: Data) {
        if let entry = centralLinks.first(where: { $0.value.link == link }) {
            let centralLink = entry.value

            guard centralLink.peripheral.state == .connected else {
                dropCentralLink(entry.key, reason: "disconnected")
                return
            }

            for chunk in chunks(data) {
                centralLink.peripheral.writeValue(
                    chunk,
                    for: centralLink.characteristic,
                    type: .withResponse
                )
            }
            return
        }

        if let entry = peripheralLinks.first(where: { $0.value.link == link }) {
            guard peripheralManager.state == .poweredOn else {
                dropPeripheralLink(entry.key, reason: "disconnected")
                return
            }

            peripheralQueues[entry.key, default: []].append(contentsOf: chunks(data))
            flushPeripheralQueue(entry.key)
        }
    }

    func chunks(_ data: Data) -> [Data] {
        if data.count <= chunkSize { return [data] }
        var result: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            result.append(data.subdata(in: offset..<end))
            offset = end
        }
        return result
    }

    // -- central side -----------------------------------------------------

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if scanWanted { startScan() }
        } else {
            discoveries.removeAll()
            closingCentrals.removeAll()

            for id in Array(centralLinks.keys) {
                dropCentralLink(id, reason: "disconnected")
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let id = peripheral.identifier

        if let key = keyByPeripheral[id] {
            // Keep the newest CBPeripheral object for a known peer.
            if dials[id] != nil || waitingDials[id] != nil || centralLinks[id] != nil {
                return
            }

            peripheralsByKey[key] = peripheral
            return
        }

        guard dials[id] == nil,
              waitingDials[id] == nil,
              centralLinks[id] == nil,
              !discoveries.contains(id),
              !closingCentrals.contains(id) else { return }

        peripheral.delegate = self
        discoveries.insert(id)
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier

        guard discoveries.contains(id) || dials[id] != nil else {
            closeConnection(peripheral)
            return
        }

        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        let id = peripheral.identifier
        closingCentrals.remove(id)

        if discoveries.remove(id) == nil, let dial = dials.removeValue(forKey: id) {
            dial.work.cancel()
            emitFailed(key: dial.key, attempt: dial.attempt, reason: "connect_failed")
        }

        startWaitingDialIfAny(id)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        let id = peripheral.identifier
        discoveries.remove(id)
        closingCentrals.remove(id)

        if let dial = dials.removeValue(forKey: id) {
            dial.work.cancel()
            emitFailed(key: dial.key, attempt: dial.attempt, reason: "disconnected")
        }

        dropCentralLink(id, reason: "closed")
        startWaitingDialIfAny(id)
    }

    func startWaitingDialIfAny(_ id: UUID) {
        guard let waiting = waitingDials.removeValue(forKey: id) else { return }

        dials[id] = waiting

        DispatchQueue.main.async { [weak self] in
            guard let self = self, let dial = self.dials[id], dial.attempt == waiting.attempt else {
                return
            }

            dial.peripheral.delegate = self
            self.central.connect(dial.peripheral, options: nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil,
              let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
            failConnection(peripheral, reason: "connect_failed")
            return
        }

        peripheral.discoverCharacteristics([identityUUID, dataUUID], for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        let id = peripheral.identifier

        guard error == nil else {
            failConnection(peripheral, reason: "connect_failed")
            return
        }

        let characteristics = service.characteristics ?? []

        if discoveries.contains(id) {
            guard let identity = characteristics.first(where: { $0.uuid == identityUUID }) else {
                failConnection(peripheral, reason: "connect_failed")
                return
            }

            peripheral.readValue(for: identity)
            return
        }

        guard dials[id] != nil else {
            closeConnection(peripheral)
            return
        }

        guard let characteristic = characteristics.first(where: { $0.uuid == dataUUID }),
              localKey != nil else {
            failDial(id, reason: "connect_failed")
            return
        }

        // Wait for didUpdateNotificationStateFor before writing hello:
        // the peripheral must have the subscription before any write or
        // notification can flow on the link.
        peripheral.setNotifyValue(true, for: characteristic)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == dataUUID else { return }

        let id = peripheral.identifier

        if error != nil || !characteristic.isNotifying {
            failDial(id, reason: "connect_failed")
            return
        }

        guard var dial = dials[id], !dial.helloSent, let myKey = localKey else { return }
        dial.helloSent = true
        dials[id] = dial

        // The first write on the stream is our public key, so the
        // peripheral knows who connected before any payload arrives.
        peripheral.writeValue(myKey, for: characteristic, type: .withResponse)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == dataUUID else { return }

        let id = peripheral.identifier

        guard let dial = dials[id], dial.helloSent else { return }

        if error != nil {
            failDial(id, reason: "connect_failed")
            return
        }

        dial.work.cancel()
        dials.removeValue(forKey: id)

        let link = nextLinkId("c")
        centralLinks[id] = CentralLink(
            link: link,
            peripheral: peripheral,
            characteristic: characteristic
        )
        emit([
            "event": "up",
            "link": link,
            "key": b64(dial.key),
            "role": "central",
            "attempt": dial.attempt
        ])
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let id = peripheral.identifier

        if characteristic.uuid == identityUUID {
            guard discoveries.remove(id) != nil else { return }

            if error == nil, let value = characteristic.value, value.count == 32 {
                keyByPeripheral[id] = value
                peripheralsByKey[value] = peripheral
                emit(["event": "discovered", "key": b64(value)])
            }

            // A read-only peer has nothing more to give: close the
            // discovery connection whether the read worked or not.
            closeConnection(peripheral)
            return
        }

        if characteristic.uuid == dataUUID, error == nil, let value = characteristic.value,
           let link = centralLinks[id] {
            emit(["event": "data", "link": link.link, "data": b64(value)])
        }
    }

    func failDial(_ id: UUID, reason: String) {
        guard let dial = dials.removeValue(forKey: id) else { return }

        dial.work.cancel()
        closeConnection(dial.peripheral)
        emitFailed(key: dial.key, attempt: dial.attempt, reason: reason)
    }

    func failConnection(_ peripheral: CBPeripheral, reason: String) {
        let id = peripheral.identifier

        if discoveries.remove(id) != nil {
            closeConnection(peripheral)
            return
        }

        failDial(id, reason: reason)
    }

    // -- peripheral side --------------------------------------------------

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn {
            if serviceAdded {
                if advertising { startAdvertising() }
            } else {
                setupService()
            }
        } else {
            serviceAdded = false
            servicePublished = false
            awaitingHello.removeAll()

            for id in Array(peripheralLinks.keys) {
                dropPeripheralLink(id, reason: "disconnected")
            }
        }
    }

    func setupService() {
        guard !serviceAdded else { return }

        let identity = CBMutableCharacteristic(
            type: identityUUID,
            properties: [.read],
            value: localKey,
            permissions: [.readable]
        )

        let data = CBMutableCharacteristic(
            type: dataUUID,
            properties: [.write, .notify],
            value: nil,
            permissions: [.writeable]
        )

        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [identity, data]

        identityChar = identity
        dataChar = data
        serviceAdded = true
        servicePublished = false
        peripheralManager.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if error != nil {
            serviceAdded = false
            servicePublished = false
            return
        }

        servicePublished = true
        if advertising { startAdvertising() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == identityUUID, let key = localKey else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }

        guard request.offset <= key.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }

        request.value = key.subdata(in: request.offset..<key.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            guard request.characteristic.uuid == dataUUID, let value = request.value else {
                peripheral.respond(to: request, withResult: .requestNotSupported)
                continue
            }

            let central = request.central
            let id = central.identifier

            if let link = peripheralLinks[id] {
                emit(["event": "data", "link": link.link, "data": b64(value)])
            } else if awaitingHello.contains(id), value.count == 32 {
                // The first write after subscribing is the central's public
                // key hello, not payload.
                awaitingHello.remove(id)
                let link = nextLinkId("p")
                peripheralLinks[id] = PeripheralLink(link: link, central: central)
                emit(["event": "up", "link": link, "key": b64(value), "role": "peripheral"])
            }

            peripheral.respond(to: request, withResult: .success)
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        guard characteristic.uuid == dataUUID else { return }

        let id = central.identifier

        // A new subscription starts a new link. Drop any link left over
        // from an earlier connection before waiting for the hello.
        dropPeripheralLink(id, reason: "closed")
        awaitingHello.insert(id)
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        guard characteristic.uuid == dataUUID else { return }

        dropPeripheralLink(central.identifier, reason: "closed")
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        for id in Array(peripheralQueues.keys) {
            flushPeripheralQueue(id)
        }
    }

    func flushPeripheralQueue(_ id: UUID) {
        guard let link = peripheralLinks[id], let characteristic = dataChar else {
            peripheralQueues.removeValue(forKey: id)
            return
        }

        var queue = peripheralQueues[id] ?? []

        while let chunk = queue.first {
            if peripheralManager.updateValue(
                chunk,
                for: characteristic,
                onSubscribedCentrals: [link.central]
            ) {
                queue.removeFirst()
            } else {
                break
            }
        }

        if queue.isEmpty {
            peripheralQueues.removeValue(forKey: id)
        } else {
            peripheralQueues[id] = queue
        }
    }
}

let helper = Helper(loopback: CommandLine.arguments.contains("--loopback"))

DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let command = json as? [String: Any] else { continue }
        DispatchQueue.main.async {
            helper.handle(command: command)
        }
    }
    exit(0)
}

RunLoop.main.run()
