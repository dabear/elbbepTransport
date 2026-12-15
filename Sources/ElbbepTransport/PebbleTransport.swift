import CoreBluetooth
import Foundation

/// PebbleOS "Pebble Protocol over GATT" (PPoGATT) constants.
///
/// The phone hosts the PPoGATT service and the watch is the GATT client.
/// PebbleOS discovers every PPoGATT service the phone publishes, reads its meta
/// characteristic, and opens a separate app session for a non-system app UUID.
private enum PPoGATT {
    static let service = CBUUID(string: "10000000-328E-0FBB-C642-1AA6699BDADA")
    static let data = CBUUID(string: "10000001-328E-0FBB-C642-1AA6699BDADA")
    static let meta = CBUUID(string: "10000002-328E-0FBB-C642-1AA6699BDADA")

    // Packet header: sequence number in the upper five bits, type in the lower three.
    static let typeData: UInt8 = 0
    static let typeAck: UInt8 = 1
    static let typeResetRequest: UInt8 = 2
    static let typeResetComplete: UInt8 = 3

    /// Current PebbleOS speaks version 1 only; 4.47.x speaks 0 and 1. Version 1
    /// exchanges windows in the reset complete. Four packets are ample for one
    /// small message at a time.
    static let version: UInt8 = 1
    static let windowSize = 4
    static let sequenceModulus: UInt8 = 32
    static let ackTimeout: TimeInterval = 5
    static let maxRetransmissions = 2
}

/// Pebble Protocol endpoint and AppMessage wire constants.
public enum PebbleAppMessage {
    public static let endpoint: UInt16 = 0x30
    public static let push: UInt8 = 0x01
    public static let ack: UInt8 = 0xFF
    public static let nack: UInt8 = 0x7F

    public static let tupleCString: UInt8 = 1
    public static let tupleUnsigned: UInt8 = 2

    /// How long to wait for the watch's ACK or NACK of a push.
    public static let ackTimeout: TimeInterval = 10

    /// Alloy's startup handshake key (`kPKJSReadyMessage`). An Alloy watchface
    /// sends it on start and keeps its outbox closed until the phone replies.
    public static let alloyReadyKey: UInt32 = 15_025
}

/// The phone-version exchange PebbleOS starts on every new session.
///
/// Without the 8 KiB AppMessage capability, PebbleOS limits a JS-free
/// watchface's inbox to 144 bytes per message. The watch caches the
/// capability per app UUID and applies it when the watchface next starts.
private enum PhoneVersion {
    static let endpoint: UInt16 = 0x11
    static let request: UInt8 = 0x00

    static let response: Data = {
        var response = Data([0x01]) // Response command
        response.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) // Deprecated protocol version
        response.append(contentsOf: [0, 0, 0, 0]) // Deprecated session capabilities
        response.append(contentsOf: [0, 0, 0, 1]) // Platform flags: iOS
        response.append(contentsOf: [2, 4, 4, 2]) // Response version 2, app version 4.4.2
        response.append(contentsOf: [0x20, 0, 0, 0, 0, 0, 0, 0]) // Little-endian: 8 KiB AppMessage support
        return response
    }()
}

/// The watch link as shown to the user.
public enum PebbleLinkState: Equatable {
    case off, bluetoothUnavailable, waitingForWatch, connecting, open
}

/// Who a transport log line describes.
public enum PebbleLogKind {
    case toWatch, fromWatch, info, error
}

/// One AppMessage dictionary tuple received from the watch.
public struct AppMessageTuple {
    public let type: UInt8
    public let value: ArraySlice<UInt8>

    public init(type: UInt8, value: ArraySlice<UInt8>) {
        self.type = type
        self.value = value
    }

    /// The value of a C-string tuple, without its terminator.
    public var string: String? {
        type == PebbleAppMessage.tupleCString ? String(decoding: value.prefix { $0 != 0 }, as: UTF8.self) : nil
    }
}

/// A value to send in an AppMessage dictionary.
public enum AppMessageValue {
    case cString(String)
    case uint8(UInt8)
}

/// Reports a `PebbleTransport`'s session, messages and log lines to the app layer
/// built on it.
@MainActor
public protocol PebbleTransportDelegate: AnyObject {
    /// A line for the app's communication log.
    func pebbleTransport(_ transport: PebbleTransport, log kind: PebbleLogKind, _ message: String)
    func pebbleTransportDidChangeLink(_ transport: PebbleTransport)
    /// The PPoGATT session opened; messages can be pushed.
    func pebbleTransportSessionDidOpen(_ transport: PebbleTransport)
    /// The session is resetting or closing: anything in flight is lost.
    func pebbleTransportSessionWillReset(_ transport: PebbleTransport)
    /// An AppMessage push from the app, after the transport acknowledged it.
    /// `message` is the raw AppMessage payload.
    func pebbleTransport(_ transport: PebbleTransport, didReceive tuples: [UInt32: AppMessageTuple], message: [UInt8])
    /// The watch's ACK or NACK of one of our pushes. `message` is the raw payload.
    func pebbleTransport(_ transport: PebbleTransport, didReceiveReply acknowledged: Bool, transactionID: UInt8, message: [UInt8])
    /// The service has waited a while with no watch, and `PebbleWatchProbe`
    /// found whether a Pebble is connected to this iPhone. Called on every wait
    /// check, so the app layer can `republishService(nextWaitCheckIn:)` when
    /// none of its transports has a watch. Optional.
    func pebbleTransport(_ transport: PebbleTransport, isWaitingWithPebbleConnected pebbleConnected: Bool)
}

public extension PebbleTransportDelegate {
    func pebbleTransport(_ transport: PebbleTransport, isWaitingWithPebbleConnected pebbleConnected: Bool) {}
}

/// A generic phone-side Pebble link for one JS-free watch app.
///
/// The phone publishes its own PPoGATT service through CoreBluetooth rather
/// than using the legacy PebbleKit iOS SDK, whose watch discovery does not
/// recognize Core Devices watches (Pebble Time 2, Pebble Round 2, Pebble 2
/// Duo). The watch must be paired with and connected to the Pebble app; it then
/// discovers this service and opens a session for the configured app UUID.
///
/// The transport runs PPoGATT and the Pebble Protocol, answers the phone-version
/// exchange, acknowledges the app's AppMessages and decodes them, and sends
/// AppMessages and app run-state commands. What to send, when, and how to retry
/// belongs to the delegate.
///
/// Each instance owns its own `CBPeripheralManager` and service, so an app can
/// serve several watch apps with one transport per app UUID.
@MainActor
public final class PebbleTransport: NSObject, @preconcurrency CBPeripheralManagerDelegate {
    public weak var delegate: PebbleTransportDelegate?

    public private(set) var isEnabled: Bool {
        didSet { updateLink() }
    }
    public private(set) var appUUID: UUID
    public private(set) var link = PebbleLinkState.off

    private var peripheralManager: CBPeripheralManager?
    private var dataCharacteristic: CBMutableCharacteristic?
    /// The meta value, served from `didReceiveRead` so every read is logged.
    private var metaValue = Data()
    /// Services iOS handed back on restoration; removed once powered on, so the
    /// transport publishes its own afresh instead of adding a second one.
    private var restoredServices: [CBMutableService] = []
    /// The one service this transport published; only this one is ever removed.
    private var publishedService: CBMutableService?
    private var isServicePublished: Bool { publishedService != nil }

    private enum SessionState {
        case closed
        /// A reset handshake is in progress. After a self-initiated reset, the
        /// watch's Reset Complete must be answered with ours.
        case resetting(selfInitiated: Bool)
        case open
    }

    private var watch: CBCentral? {
        didSet { updateLink() }
    }
    private var sessionState = SessionState.closed {
        didSet { updateLink() }
    }
    private var nextInboundSequence: UInt8 = 0
    private var lastSentAck: UInt8?
    private var nextOutboundSequence: UInt8 = 0
    private var inflightPackets: [(sequence: UInt8, packet: Data)] = []
    private var outboundChunks: [Data] = []
    private var pendingNotifications: [Data] = []
    private(set) var sendWindow = PPoGATT.windowSize
    private var retransmissions = 0
    private var packetAckTimeout: Task<Void, Never>?
    private var inboundFrames = Data()
    private var nextTransactionID: UInt8 = 0
    /// Devices whose writes were refused, so each is logged once per watch session.
    private var refusedCentrals = Set<UUID>()

    /// The largest Pebble Protocol payload accepted from the watch: the 8 KiB
    /// AppMessage size announced in the phone-version reply, plus room for the
    /// AppMessage header. A larger length means a garbled frame.
    static let maxInboundPayload = 8 * 1024 + 64

    nonisolated static func acceptsInboundPayload(length: Int) -> Bool {
        length <= maxInboundPayload
    }

    /// Explains a link that keeps waiting for the watch (see `PebbleWatchProbe`).
    private let watchProbe = PebbleWatchProbe()
    private var waitCheck: Task<Void, Never>?
    private var lastWaitDiagnosis: String?
    /// How long without a watch session before the first check, and between checks.
    static let waitCheckDelay: TimeInterval = 90
    static let waitCheckInterval: TimeInterval = 300
    /// The first check's delay after `republishService(nextWaitCheckIn:)`, in place
    /// of `waitCheckDelay`; cleared when a watch subscribes or the settings change.
    private var nextWaitCheckDelay: TimeInterval?

    public init(isEnabled: Bool, appUUID: UUID) {
        self.isEnabled = isEnabled
        self.appUUID = appUUID
        super.init()
    }

    public var isSessionOpen: Bool {
        if case .open = sessionState {
            return true
        }
        return false
    }

    /// A watch subscribed or wrote to the service: its session is open or opening.
    public var hasWatch: Bool {
        watch != nil || isSessionOpen
    }

    public nonisolated static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// Core Bluetooth's name for a manager state, for the log ("poweredOn").
    nonisolated static func name(of state: CBManagerState) -> String {
        switch state {
        case .unknown: return "unknown"
        case .resetting: return "resetting"
        case .unsupported: return "unsupported"
        case .unauthorized: return "unauthorized"
        case .poweredOff: return "poweredOff"
        case .poweredOn: return "poweredOn"
        @unknown default: return "unrecognized"
        }
    }

    private func record(_ kind: PebbleLogKind, _ message: String) {
        delegate?.pebbleTransport(self, log: kind, message)
    }

    private func updateLink() {
        let link: PebbleLinkState
        if !isEnabled {
            link = .off
        } else if peripheralManager?.state != .poweredOn {
            link = .bluetoothUnavailable
        } else if case .open = sessionState {
            link = .open
        } else if watch != nil {
            link = .connecting
        } else {
            link = .waitingForWatch
        }
        if self.link != link {
            self.link = link
            delegate?.pebbleTransportDidChangeLink(self)
        }
    }

    /// Starts Bluetooth and publishes the service once it is powered on.
    public func start() {
        guard isEnabled, peripheralManager == nil else {
            return
        }

        record(.info, String(format: "Watch link on for app %@", appUUID.uuidString.lowercased()))
        peripheralManager = makePeripheralManager()
    }

    /// With a restore identifier, one per app UUID. Without one, a host that iOS
    /// launched in the background after a phone restart (for its pump or CGM
    /// restoration) published the service but the watch never read it, until
    /// the app was closed and opened again. With one, the watch connects.
    private func makePeripheralManager() -> CBPeripheralManager {
        let backgroundModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return CBPeripheralManager(delegate: self, queue: .main, options: Self.peripheralManagerOptions(appUUID: appUUID, backgroundModes: backgroundModes))
    }

    /// iOS throws when a process without the `bluetooth-peripheral` background
    /// mode asks for restoration (a test runner, a host that doesn't declare it),
    /// so such a process gets a manager without a restore identifier.
    nonisolated static func peripheralManagerOptions(appUUID: UUID, backgroundModes: [String]) -> [String: Any] {
        guard backgroundModes.contains("bluetooth-peripheral") else {
            return [:]
        }
        return [CBPeripheralManagerOptionRestoreIdentifierKey: "elbbep.ppogatt." + appUUID.uuidString.lowercased()]
    }

    /// Applies a new enabled state or app UUID. Removing the service ends the
    /// watch's session; publishing it under a new UUID makes the watch open a
    /// new one. Disabling releases Bluetooth entirely.
    public func reconfigure(isEnabled: Bool, appUUID: UUID) {
        self.isEnabled = isEnabled
        self.appUUID = appUUID

        closeSession(reason: "settings changed")
        watch = nil
        nextWaitCheckDelay = nil
        if let publishedService {
            peripheralManager?.remove(publishedService)
        }
        cancelWaitCheck()
        publishedService = nil
        dataCharacteristic = nil

        guard isEnabled else {
            peripheralManager?.delegate = nil
            peripheralManager = nil
            watchProbe.release()
            updateLink()
            return
        }
        if let peripheralManager {
            if peripheralManager.state == .poweredOn {
                publishService(on: peripheralManager)
            }
        } else {
            start()
        }
    }

    // MARK: - Sending

    /// The transaction ID for the next push; pass it to `push(transactionID:tuples:)`.
    public func makeTransactionID() -> UInt8 {
        defer { nextTransactionID &+= 1 }
        return nextTransactionID
    }

    /// Pushes an AppMessage dictionary to the app. The watch's reply arrives
    /// through `pebbleTransport(_:didReceiveReply:transactionID:message:)`.
    public func push(transactionID: UInt8, tuples: [(key: UInt32, value: AppMessageValue)]) {
        sendFrame(endpoint: PebbleAppMessage.endpoint, payload: Self.pushMessage(transactionID: transactionID, appUUID: appUUID, tuples: tuples))
    }

    /// The AppMessage push payload: `[command][transaction][app UUID x16][tuple count][tuples...]`.
    nonisolated static func pushMessage(transactionID: UInt8, appUUID: UUID, tuples: [(key: UInt32, value: AppMessageValue)]) -> Data {
        var message = Data([PebbleAppMessage.push, transactionID])
        message.append(appUUID.bytes)
        message.append(UInt8(tuples.count))
        for tuple in tuples {
            switch tuple.value {
            case .cString(let string):
                message.appendTuple(key: tuple.key, type: PebbleAppMessage.tupleCString, value: Data(string.utf8) + [0])
            case .uint8(let value):
                message.appendTuple(key: tuple.key, type: PebbleAppMessage.tupleUnsigned, value: Data([value]))
            }
        }
        return message
    }

    // MARK: - GATT service

    /// `[min version][max version][app UUID x16][session type]`. Session type 0:
    /// the watch makes an app session for any UUID but the system one.
    nonisolated static func metaValue(appUUID: UUID) -> Data {
        var meta = Data([PPoGATT.version, PPoGATT.version])
        meta.append(appUUID.bytes)
        meta.append(0)
        return meta
    }

    /// Reset complete payload: our receive and transmit windows.
    nonisolated static let windowPayload = [UInt8(PPoGATT.windowSize), UInt8(PPoGATT.windowSize)]

    /// The packets we may send before an ACK: our window, capped by the watch's
    /// receive window, the first payload byte of its reset complete. Without
    /// one the watch itself falls back to four.
    nonisolated static func window(resetComplete packet: [UInt8]) -> Int {
        guard packet.count >= 3 else { return PPoGATT.windowSize }
        return min(PPoGATT.windowSize, max(Int(packet[1]), 1))
    }

    private func publishService(on manager: CBPeripheralManager) {
        guard isEnabled, !isServicePublished else {
            return
        }

        let meta = Self.metaValue(appUUID: appUUID)

        // Encryption required: the watch bonds with LE Secure Connections and only
        // opens PPoGATT once the link is encrypted, so this costs a bonded watch
        // nothing and turns away unencrypted peers.
        // No static value, so iOS passes each read to `didReceiveRead`.
        metaValue = meta
        let metaCharacteristic = CBMutableCharacteristic(
            type: PPoGATT.meta,
            properties: .read,
            value: nil,
            permissions: .readEncryptionRequired
        )
        let dataCharacteristic = CBMutableCharacteristic(
            type: PPoGATT.data,
            properties: [.writeWithoutResponse, .notify],
            value: nil,
            permissions: .writeEncryptionRequired
        )
        let service = CBMutableService(type: PPoGATT.service, primary: true)
        service.characteristics = [metaCharacteristic, dataCharacteristic]

        self.dataCharacteristic = dataCharacteristic
        publishedService = service
        record(.info, "Publishing the PPoGATT service (\(PebbleRuntimeContext.current()))")
        manager.add(service)
    }

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        record(.info, "Bluetooth peripheral state \(Self.name(of: peripheral.state)) (\(peripheral.state.rawValue))")
        defer { updateLink() }
        switch peripheral.state {
        case .poweredOn:
            if !restoredServices.isEmpty {
                restoredServices.forEach(peripheral.remove)
                record(.info, String(format: "Removed %ld restored service(s)", restoredServices.count))
                restoredServices = []
            }
            publishService(on: peripheral)
        case .poweredOff, .resetting, .unauthorized, .unsupported:
            // iOS drops published services in these states; publish again on power-on.
            publishedService = nil
            dataCharacteristic = nil
            closeSession(reason: "Bluetooth unavailable")
            watch = nil
            cancelWaitCheck()
        default:
            break
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            record(.error, String(format: "Unable to publish PPoGATT service: %@", String(describing: error)))
            publishedService = nil
            dataCharacteristic = nil
            return
        }
        record(.info, "Waiting for the watch to connect (PPoGATT service published)")
        scheduleWaitCheck()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == PPoGATT.data else {
            return
        }
        record(.fromWatch, String(format: "Watch %@ subscribed (max notification %ld bytes); awaiting reset request", central.identifier.uuidString, central.maximumUpdateValueLength))
        closeSession(reason: "watch subscribed again")
        watch = central
        refusedCentrals.removeAll()
        cancelWaitCheck()
        lastWaitDiagnosis = nil
        nextWaitCheckDelay = nil
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == PPoGATT.data, central.identifier == watch?.identifier else {
            return
        }
        record(.fromWatch, String(format: "Watch %@ unsubscribed or disconnected", central.identifier.uuidString))
        closeSession(reason: "watch unsubscribed")
        watch = nil
        scheduleWaitCheck()
    }

    /// Logs every read of the meta characteristic, which is how the
    /// watch learns which app a PPoGATT service belongs to before it subscribes.
    /// No read at all means the watch never got as far as this service.
    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == PPoGATT.meta else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        record(.fromWatch, String(format: "Watch %@ read the meta characteristic (offset %ld; %@)", request.central.identifier.uuidString, request.offset, PebbleRuntimeContext.current()))
        guard request.offset <= metaValue.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = metaValue.subdata(in: request.offset..<metaValue.count)
        peripheral.respond(to: request, withResult: .success)
    }

    /// iOS hands back what this restore identifier had published
    /// before it creates the manager anew (after iOS ended or relaunched the app).
    public func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? []
        restoredServices = services
        record(.info, String(format: "Restored by iOS with %ld published service(s) (%@); publishing afresh once powered on", services.count, PebbleRuntimeContext.current()))
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            guard request.characteristic.uuid == PPoGATT.data else {
                peripheral.respond(to: request, withResult: .requestNotSupported)
                continue
            }
            // Only the watch that subscribed may drive the session; any other
            // bonded device is turned away.
            if let watch, request.central.identifier != watch.identifier {
                if refusedCentrals.insert(request.central.identifier).inserted {
                    record(.error, String(format: "Refused a write from %@: it is not the subscribed watch %@", request.central.identifier.uuidString, watch.identifier.uuidString))
                }
                peripheral.respond(to: request, withResult: .insufficientAuthorization)
                continue
            }
            if watch == nil {
                watch = request.central
            }
            if let value = request.value, !value.isEmpty {
                handlePacket([UInt8](value))
            }
            peripheral.respond(to: request, withResult: .success)
        }
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushNotifications()
    }

    // MARK: - PPoGATT

    /// Internal for tests, which open a session with a reset request and complete.
    func handlePacket(_ packet: [UInt8]) {
        let type = packet[0] & 0b111
        let sequence = packet[0] >> 3

        switch type {
        case PPoGATT.typeResetRequest:
            record(.fromWatch, "Watch requested PPoGATT reset")
            resetSessionState()
            sessionState = .resetting(selfInitiated: false)
            sendPacket(type: PPoGATT.typeResetComplete, sequence: 0, payload: Self.windowPayload)
        case PPoGATT.typeResetComplete:
            guard case .resetting(let selfInitiated) = sessionState else {
                record(.info, "Ignoring unexpected PPoGATT reset complete")
                return
            }
            if selfInitiated {
                sendPacket(type: PPoGATT.typeResetComplete, sequence: 0, payload: Self.windowPayload)
            }
            sendWindow = Self.window(resetComplete: packet)
            sessionState = .open
            record(.info, "Connected (PPoGATT session open)")
            delegate?.pebbleTransportSessionDidOpen(self)
        case PPoGATT.typeAck:
            guard case .open = sessionState else { return }
            handleAck(sequence)
        case PPoGATT.typeData:
            guard case .open = sessionState else { return }
            if sequence == nextInboundSequence {
                nextInboundSequence = (sequence + 1) % PPoGATT.sequenceModulus
                lastSentAck = sequence
                sendPacket(type: PPoGATT.typeAck, sequence: sequence)
                inboundFrames.append(contentsOf: packet.dropFirst())
                processInboundFrames()
            } else if let lastSentAck {
                // Repeat the last ACK so the watch retransmits from the gap.
                sendPacket(type: PPoGATT.typeAck, sequence: lastSentAck)
            }
        default:
            record(.error, String(format: "Ignoring unknown PPoGATT packet type %d", type))
        }
    }

    private func handleAck(_ sequence: UInt8) {
        // An ACK covers every in-flight packet up to and including its sequence number.
        guard let index = inflightPackets.firstIndex(where: { $0.sequence == sequence }) else {
            return
        }
        inflightPackets.removeFirst(index + 1)
        retransmissions = 0
        if inflightPackets.isEmpty {
            packetAckTimeout?.cancel()
            packetAckTimeout = nil
        } else {
            schedulePacketAckTimeout()
        }
        pumpOutbound()
    }

    /// Splits a Pebble Protocol frame into PPoGATT data packets.
    private func sendFrame(endpoint: UInt16, payload: Data) {
        guard let watch else { return }

        let frame = Self.frame(endpoint: endpoint, payload: payload)
        let chunkSize = max(watch.maximumUpdateValueLength - 1, 19)
        var offset = frame.startIndex
        while offset < frame.endIndex {
            let end = min(offset + chunkSize, frame.endIndex)
            outboundChunks.append(frame.subdata(in: offset..<end))
            offset = end
        }
        pumpOutbound()
    }

    /// A Pebble Protocol frame: `[length][endpoint][payload]` with a big-endian header.
    nonisolated static func frame(endpoint: UInt16, payload: Data) -> Data {
        var frame = Data()
        frame.appendBigEndian(UInt16(payload.count))
        frame.appendBigEndian(endpoint)
        frame.append(payload)
        return frame
    }

    private func pumpOutbound() {
        while inflightPackets.count < sendWindow, !outboundChunks.isEmpty {
            let sequence = nextOutboundSequence
            nextOutboundSequence = (sequence + 1) % PPoGATT.sequenceModulus
            var packet = Data([sequence << 3 | PPoGATT.typeData])
            packet.append(outboundChunks.removeFirst())
            inflightPackets.append((sequence, packet))
            enqueueNotification(packet)
            schedulePacketAckTimeout()
        }
    }

    private func schedulePacketAckTimeout() {
        packetAckTimeout?.cancel()
        packetAckTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(PPoGATT.ackTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.handlePacketAckTimeout()
        }
    }

    private func handlePacketAckTimeout() {
        guard !inflightPackets.isEmpty else { return }
        retransmissions += 1
        guard retransmissions <= PPoGATT.maxRetransmissions else {
            record(.error, "Watch stopped acknowledging data; resetting PPoGATT session")
            requestSessionReset()
            return
        }
        record(.toWatch, String(format: "Retransmitting %ld unacknowledged packet(s)", inflightPackets.count))
        inflightPackets.forEach { enqueueNotification($0.packet) }
        schedulePacketAckTimeout()
    }

    private func sendPacket(type: UInt8, sequence: UInt8, payload: [UInt8] = []) {
        enqueueNotification(Data([sequence << 3 | type] + payload))
    }

    private func enqueueNotification(_ packet: Data) {
        pendingNotifications.append(packet)
        flushNotifications()
    }

    /// Sends queued notifications until CoreBluetooth's transmit queue is full;
    /// `peripheralManagerIsReady(toUpdateSubscribers:)` resumes the flush.
    private func flushNotifications() {
        guard let peripheralManager, let dataCharacteristic, let watch else {
            pendingNotifications.removeAll()
            return
        }
        while let packet = pendingNotifications.first {
            guard peripheralManager.updateValue(packet, for: dataCharacteristic, onSubscribedCentrals: [watch]) else {
                return
            }
            pendingNotifications.removeFirst()
        }
    }

    /// Starts a reset handshake from our side.
    private func requestSessionReset() {
        resetSessionState()
        sessionState = .resetting(selfInitiated: true)
        sendPacket(type: PPoGATT.typeResetRequest, sequence: 0, payload: [PPoGATT.version])
    }

    private func resetSessionState() {
        delegate?.pebbleTransportSessionWillReset(self)
        nextInboundSequence = 0
        lastSentAck = nil
        nextOutboundSequence = 0
        sendWindow = PPoGATT.windowSize
        inflightPackets.removeAll()
        outboundChunks.removeAll()
        pendingNotifications.removeAll()
        retransmissions = 0
        packetAckTimeout?.cancel()
        packetAckTimeout = nil
        inboundFrames.removeAll()
    }

    // MARK: - Waiting for the watch

    /// Checks back while the service is published but no watch has subscribed,
    /// logs why when the reason changes, and tells the delegate on every check.
    private func scheduleWaitCheck() {
        cancelWaitCheck()
        watchProbe.prepare()
        let started = Date()
        let firstDelay = nextWaitCheckDelay ?? Self.waitCheckDelay
        nextWaitCheckDelay = nil
        waitCheck = Task { [weak self] in
            var delay = firstDelay
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self, self.isEnabled, self.isServicePublished, self.watch == nil else {
                    return
                }
                delay = Self.waitCheckInterval
                guard let result = self.watchProbe.check() else {
                    continue
                }
                let minutes = Int(Date().timeIntervalSince(started) / 60)
                let diagnosis = PebbleWatchProbe.diagnosis(result, minutes: max(minutes, 1))
                // Compare without the minutes so a still-waiting link isn't logged again.
                let key = PebbleWatchProbe.diagnosis(result, minutes: 0)
                if key != self.lastWaitDiagnosis {
                    self.lastWaitDiagnosis = key
                    self.record(result.pebbleConnected ? .error : .info, diagnosis)
                }
                // May publish the service again, which cancels this check.
                self.delegate?.pebbleTransport(self, isWaitingWithPebbleConnected: result.pebbleConnected)
            }
        }
    }

    /// Does what restarting the app does: a new peripheral manager publishes the
    /// service again, so a watch that dropped it while staying connected to the
    /// phone finds it. Ends any session. The first wait check comes
    /// `nextWaitCheckIn` seconds after the service is published, not `waitCheckDelay`.
    public func republishService(nextWaitCheckIn delay: TimeInterval) {
        guard isEnabled else {
            return
        }
        record(.info, "Publishing the PPoGATT service again on a new Bluetooth peripheral manager")
        closeSession(reason: "service published again")
        watch = nil
        cancelWaitCheck()
        if let publishedService {
            peripheralManager?.remove(publishedService)
        }
        publishedService = nil
        dataCharacteristic = nil
        peripheralManager?.delegate = nil
        nextWaitCheckDelay = delay
        // Releases the old manager first: two managers must not share a restore identifier.
        peripheralManager = nil
        peripheralManager = makePeripheralManager()
    }

    private func cancelWaitCheck() {
        waitCheck?.cancel()
        waitCheck = nil
    }

    private func closeSession(reason: String) {
        if case .closed = sessionState {
            return
        }
        record(.info, String(format: "Disconnected (PPoGATT session closed: %@)", reason))
        resetSessionState()
        sessionState = .closed
    }

    // MARK: - Pebble Protocol

    /// Dispatches complete `[length][endpoint][payload]` frames (big-endian header).
    private func processInboundFrames() {
        while inboundFrames.count >= 4 {
            let header = [UInt8](inboundFrames.prefix(4))
            let length = Int(header[0]) << 8 | Int(header[1])
            let endpoint = UInt16(header[2]) << 8 | UInt16(header[3])
            guard Self.acceptsInboundPayload(length: length) else {
                record(.error, String(format: "Watch sent a %ld-byte frame, more than the %ld bytes accepted; resetting PPoGATT session", length, Self.maxInboundPayload))
                requestSessionReset()
                return
            }
            guard inboundFrames.count >= 4 + length else {
                return
            }
            let payload = [UInt8](inboundFrames.dropFirst(4).prefix(length))
            inboundFrames = Data(inboundFrames.dropFirst(4 + length))

            if endpoint == PebbleAppMessage.endpoint, payload.count >= 2 {
                handleAppMessage(payload)
            } else if endpoint == PhoneVersion.endpoint, payload.first == PhoneVersion.request {
                record(.fromWatch, "Phone-version request (bytes \(Self.hex(payload)))")
                record(.toWatch, "Phone-version reply with 8 KiB AppMessage support (bytes \(Self.hex(PhoneVersion.response)))")
                sendFrame(endpoint: PhoneVersion.endpoint, payload: PhoneVersion.response)
            } else {
                record(.fromWatch, String(format: "Ignoring watch message on endpoint 0x%04x (%ld bytes)", Int(endpoint), length))
            }
        }
    }

    private func handleAppMessage(_ message: [UInt8]) {
        let command = message[0]
        let transactionID = message[1]

        switch command {
        case PebbleAppMessage.push:
            sendFrame(endpoint: PebbleAppMessage.endpoint, payload: Data([PebbleAppMessage.ack, transactionID]))
            record(.toWatch, "ACK for watch transaction \(transactionID)")
            guard let tuples = Self.tuples(in: message, appUUID: appUUID) else {
                return
            }
            delegate?.pebbleTransport(self, didReceive: tuples, message: message)
        case PebbleAppMessage.ack, PebbleAppMessage.nack:
            delegate?.pebbleTransport(self, didReceiveReply: command == PebbleAppMessage.ack, transactionID: transactionID, message: message)
        default:
            break
        }
    }

    /// The tuples of an AppMessage push for this app, by key; `nil` for other apps.
    nonisolated static func tuples(in message: [UInt8], appUUID: UUID) -> [UInt32: AppMessageTuple]? {
        // [command][transaction][app UUID x16][tuple count][tuples...]
        guard message.count >= 19, Data(message[2..<18]) == appUUID.bytes else {
            return nil
        }
        var tuples: [UInt32: AppMessageTuple] = [:]
        var offset = 19
        for _ in 0..<Int(message[18]) {
            // Tuple: [key u32 LE][type u8][length u16 LE][value]
            guard offset + 7 <= message.count else { break }
            let key = UInt32(message[offset]) | UInt32(message[offset + 1]) << 8 | UInt32(message[offset + 2]) << 16 | UInt32(message[offset + 3]) << 24
            let type = message[offset + 4]
            let length = Int(message[offset + 5]) | Int(message[offset + 6]) << 8
            let valueStart = offset + 7
            guard valueStart + length <= message.count else { break }
            tuples[key] = AppMessageTuple(type: type, value: message[valueStart..<valueStart + length])
            offset = valueStart + length
        }
        return tuples
    }
}

extension UUID {
    var bytes: Data {
        withUnsafeBytes(of: uuid) { Data($0) }
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    /// Appends a Pebble dictionary tuple with a little-endian key and length.
    mutating func appendTuple(key: UInt32, type: UInt8, value: Data) {
        Swift.withUnsafeBytes(of: key.littleEndian) { append(contentsOf: $0) }
        append(type)
        Swift.withUnsafeBytes(of: UInt16(value.count).littleEndian) { append(contentsOf: $0) }
        append(value)
    }
}
