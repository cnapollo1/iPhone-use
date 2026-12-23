import Darwin
import Foundation

final class UserspaceRsdClient {
    let tunnel: UserspacePacketTunnel
    let stack: UserspaceTcpStack
    let serverHost: String
    private var peerInfo: [String: Any] = [:]

    init(udid: String) throws {
        let tunnel = try UserspacePacketTunnel(udid: udid)
        self.tunnel = tunnel
        let stack = UserspaceTcpStack(tunnel: tunnel)
        self.stack = stack
        self.serverHost = try UserspaceIPv6Tcp.ipv6Text(tunnel.serverAddress)
        let stream = try stack.connect(port: tunnel.rsdPort)
        let peer = try AXRSD.discover(socket: stream)
        guard let properties = peer["Properties"] as? [String: Any],
              let unique = properties["UniqueDeviceID"] as? String,
              NativeDDIInspection.sameIdentity(unique, udid) else {
            throw AXDTX.Failure("RSD physical UDID mismatch")
        }
        self.peerInfo = peer
    }

    func servicePort(_ name: String) throws -> UInt16 {
        guard let services = peerInfo["Services"] as? [String: Any],
              let endpoint = services[name] as? [String: Any],
              let raw = endpoint["Port"] else {
            throw AXDTX.Failure("RSD service not offered: \(name)")
        }
        let port: Int
        if let value = raw as? String, let parsed = Int(value) {
            port = parsed
        } else if let value = raw as? Int {
            port = value
        } else if let value = raw as? NSNumber {
            port = value.intValue
        } else {
            throw AXDTX.Failure("RSD service \(name) has no port")
        }
        guard (1...65535).contains(port), let value = UInt16(exactly: port) else {
            throw AXDTX.Failure("RSD service \(name) has invalid port")
        }
        return value
    }

    func openService(_ name: String) throws -> UserspaceTcpConnection {
        let port = try servicePort(name)
        return try stack.connect(port: port)
    }
}

final class UserspaceIndigoClient {
    static let service = "com.apple.coredevice.hid.indigo"
    private let xpc: USBRemoteXPC

    init(rsd: UserspaceRsdClient) throws {
        let stream = try rsd.openService(Self.service)
        self.xpc = try USBRemoteXPC(socket: stream)
    }

    func sendDigitizer(x: Double, y: Double, eventType: UInt64, edge: UInt64 = 0) throws {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
            throw AXDTX.Failure("Indigo coordinates must be fractions in 0...1")
        }
        let payload: [String: USBXPCValue] = [
            "pointOne": .dictionary(["x": .double(x), "y": .double(y)]),
            "eventType": .uint(eventType),
            "edge": .uint(edge),
            "target": .uint(0),
        ]
        try xpc.send([
            "messageType": .text("IndigoDigitizerEvent"),
            "featureIdentifier": .text("com.apple.coredevice.feature.remote.hid.digitizer"),
            "payload": .dictionary(payload),
        ])
    }

    func sendButton(_ button: USBHardwareButton, state: UInt64) throws {
        try xpc.send(button.request(state: state))
    }

    func ping() throws { try xpc.ping() }
}

final class UserspaceKeyboardClient {
    static let service = "com.apple.coredevice.hid.universalhidservice"
    private static let feature = "com.apple.coredevice.feature.remote.universalhidservice"
    private static let defaultServiceID: UInt64 = 0x100002001
    private static let descriptor = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7,
        0x15, 0x00, 0x25, 0x01, 0x95, 0x08, 0x75, 0x01, 0x81, 0x02, 0x95, 0x01,
        0x75, 0x08, 0x81, 0x01, 0x05, 0x07, 0x19, 0x00, 0x29, 0xFF, 0x15, 0x00,
        0x26, 0xFF, 0x00, 0x95, 0x06, 0x75, 0x08, 0x81, 0x00, 0x05, 0x08, 0x19,
        0x01, 0x29, 0x05, 0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x91,
        0x02, 0x95, 0x01, 0x75, 0x03, 0x91, 0x01, 0xC0,
    ])
    private let xpc: USBRemoteXPC
    private(set) var serviceID: UInt64 = defaultServiceID

    init(rsd: UserspaceRsdClient) throws {
        let stream = try rsd.openService(Self.service)
        self.xpc = try USBRemoteXPC(socket: stream)
        try createKeyboard()
    }

    private func createKeyboard() throws {
        let topPair: USBXPCValue = .dictionary([
            "DeviceUsage": .int(6),
            "DeviceUsagePage": .int(1),
        ])
        let storage: [String: USBXPCValue] = [
            "Manufacturer": .dictionary(["string": .text("pymobiledevice3")]),
            "Product": .dictionary(["string": .text("pymobiledevice3 virtual keyboard")]),
            "ProductID": .dictionary(["int": .int(0x0250)]),
            "VendorID": .dictionary(["int": .int(0x05AC)]),
            "PrimaryUsage": .dictionary(["int": .int(6)]),
            "PrimaryUsagePage": .dictionary(["int": .int(1)]),
            "DeviceUsagePairs": .dictionary(["array": .array([
                .dictionary(["dictionary": .dictionary([
                    "DeviceUsage": .dictionary(["int": .int(6)]),
                    "DeviceUsagePage": .dictionary(["int": .int(1)]),
                ])]),
            ])]),
            "Transport": .dictionary(["string": .text("USB")]),
            "ReportDescriptor": .dictionary(["data": .data(Self.descriptor)]),
            "UniversalControlVirtualService": .dictionary(["bool": .bool(true)]),
            "_ServiceID": .dictionary(["uint": .uint(Self.defaultServiceID)]),
        ]
        let service: [String: USBXPCValue] = [
            "DeviceUsagePairs": .array([topPair]),
            "PrimaryUsage": .uint(6),
            "PrimaryUsagePage": .uint(1),
            "Product": .text("pymobiledevice3 virtual keyboard"),
            "ProductID": .uint(0x0250),
            "VendorID": .uint(0x05AC),
            "_CoreDevice_codablePropertyStorage": .dictionary(storage),
            "_ServiceID": .uint(Self.defaultServiceID),
        ]
        let command: [String: USBXPCValue] = [
            "featureIdentifier": .text(Self.feature),
            "messageType": .text("Request"),
            "payload": .dictionary(["createService": .dictionary(["_0": .dictionary(service)])]),
        ]
        let reply = try xpc.request(command)
        if let value = reply["serviceID"] as? NSNumber {
            serviceID = value.uint64Value
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    func send(_ report: Data) throws {
        guard report.count == 39, report[0] == 0x01 else {
            throw AXDTX.Failure("Keyboard report must be 39 bytes with report id 1")
        }
        try xpc.send([
            "featureIdentifier": .text(Self.feature),
            "messageType": .text("Request"),
            "payload": .dictionary(["send": .dictionary(["_0": .data(report), "_1": .uint(serviceID)])]),
        ])
    }

    func releaseAll() throws {
        var report = Data(repeating: 0, count: 39)
        report[0] = 0x01
        try send(report)
    }
}

final class UserspacePasteboardClient {
    static let service = "com.apple.coredevice.pasteboardservice"
    private static let general = "general"
    private static let textUtis = ["public.utf8-plain-text", "public.plain-text", "public.text"]
    private let xpc: USBRemoteXPC

    init(rsd: UserspaceRsdClient) throws {
        let stream = try rsd.openService(Self.service)
        self.xpc = try USBRemoteXPC(socket: stream)
    }

    func setText(_ text: String) throws {
        let bytes = Data(text.utf8)
        var data: [String: USBXPCValue] = [:]
        for uti in Self.textUtis {
            data[uti] = .dictionary(["data": .data(bytes)])
        }
        let item: USBXPCValue = .dictionary([
            "types": .array(Self.textUtis.map { .text($0) }),
            "data": .dictionary(data),
        ])
        let reply = try xpc.request([
            "command": .text("SET"),
            "pasteboardName": .text(Self.general),
            "items": .array([item]),
            "sourceMetadata": .null,
        ])
        guard (reply["command"] as? String) == "SET_REPLY" else {
            throw AXDTX.Failure("pasteboard SET unexpected reply")
        }
        // Let PasteboardServer publish the new change count before an immediate PULL.
        Thread.sleep(forTimeInterval: 0.12)
    }

    func getText() throws -> String? {
        let reply = try xpc.request([
            "command": .text("PULL"),
            "pasteboardName": .text(Self.general),
            "dataPolicy": .dictionary(["promiseSecondary": .dictionary([:])]),
        ])
        let snapshot = (reply["pasteboard"] as? [String: Any]) ?? reply
        guard let items = snapshot["items"] as? [Any] else { return nil }
        for case let item as [String: Any] in items {
            guard let data = item["data"] as? [String: Any] else { continue }
            for uti in Self.textUtis {
                if let entry = data[uti] as? [String: Any], let bytes = entry["data"] as? Data,
                   let text = String(data: bytes, encoding: .utf8) {
                    return text
                }
            }
        }
        return nil
    }
}

/// User-space replacement for USBTouchSession: touch/buttons use Indigo and the
/// keyboard uses UniversalHID, both reached through our own RSD/TCP stack.
final class UserspaceTouchSession {
    let physicalID: String
    let surface: UInt64 = 0
    let width: Int
    let height: Int
    let keyboardSurface: UInt64?
    private let rsd: UserspaceRsdClient
    private let indigo: UserspaceIndigoClient
    private let keyboardClient: UserspaceKeyboardClient?
    private let pasteboard: UserspacePasteboardClient?
    private let control: USBRemoteXPC?
    private let fallbackDisplay: (Int, Int)
    private var contact: USBTouchContact!
    private var keyboard: USBKeyboardState?
    private var buttons: USBHardwareButtonState?
    private var touchActive = false
    private var touchEdge: UInt64 = 0
    private var displayMaySleep = false
    private var lastDisplayCheck: TimeInterval = -.infinity
    private var downSince: TimeInterval?
    private let now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var interrupted: () -> Bool = { false }
    var supportsButtons: Bool { buttons != nil }

    init(physicalID: String, fallbackDisplay: (Int, Int)? = nil) throws {
        self.physicalID = physicalID
        let rsd = try UserspaceRsdClient(udid: physicalID)
        self.rsd = rsd
        var control: USBRemoteXPC?
        var dimensions: (Int, Int)?
        if let controlStream = try? rsd.openService("com.apple.coredevice.deviceinfo"),
           let controlXPC = try? USBRemoteXPC(socket: controlStream) {
            control = controlXPC
            dimensions = try? Self.display(control: controlXPC)
        }
        guard let dimensions = dimensions ?? fallbackDisplay else {
            throw USBPreparationFailure(.displayUnavailable, "USB display info unavailable")
        }
        self.control = control
        self.fallbackDisplay = dimensions
        self.width = dimensions.0
        self.height = dimensions.1
        self.indigo = try UserspaceIndigoClient(rsd: rsd)
        let keyboardClient = try? UserspaceKeyboardClient(rsd: rsd)
        self.keyboardClient = keyboardClient
        self.pasteboard = try? UserspacePasteboardClient(rsd: rsd)
        self.keyboardSurface = keyboardClient == nil ? nil : 1
        self.contact = USBTouchContact { [weak self] point, touching in
            try self?.sendTouch(point, touching: touching)
        }
        if let keyboardClient {
            self.keyboard = USBKeyboardState(send: { [weak self] report in
                try self?.sendKeyboardReport(report)
            })
            _ = keyboardClient
        }
        self.buttons = USBHardwareButtonState(
            send: { [weak self] button, state in try self?.indigo.sendButton(button, state: state) },
            ping: { [weak self] in try self?.indigo.ping() },
            now: now,
            sleep: { Thread.sleep(forTimeInterval: $0) }
        )
        Thread.sleep(forTimeInterval: 0.2)
    }

    private static func display(control: USBRemoteXPC) throws -> (Int, Int) {
        var request = USBTouchWire.coreDeviceRequest(feature: "com.apple.coredevice.feature.getdisplayinfo")
        request["CoreDevice.deviceIdentifier"] = .text(UUID().uuidString)
        let answer = try control.request(request)
        return try USBTouchSession.displayDimensions(answer)
    }

    private func readDisplay() throws -> (Int, Int) {
        // Query once at session start; periodic XPC requests during idle ticks
        // can block the worker command loop. Orientation changes are rare for
        // this backend and are handled by the parent's capture identity gate.
        return (width, height)
    }

    private func sendTouch(_ point: USBTouchPoint, touching: Bool) throws {
        if touching {
            if !touchActive {
                touchActive = true
                touchEdge = point.y >= 0.98 ? 3 : 0
                try indigo.sendDigitizer(x: point.x, y: point.y, eventType: 0, edge: touchEdge)
                Thread.sleep(forTimeInterval: 0.045)
                try indigo.sendDigitizer(x: point.x, y: point.y, eventType: 1, edge: touchEdge)
            } else {
                try indigo.sendDigitizer(x: point.x, y: point.y, eventType: 1, edge: touchEdge)
            }
        } else if touchActive {
            touchActive = false
            try indigo.sendDigitizer(x: point.x, y: point.y, eventType: 2, edge: touchEdge)
            touchEdge = 0
        }
    }

    private func sendKeyboardReport(_ report: Data) throws {
        guard let keyboardClient else { throw AXDTX.Failure("USB keyboard surface unavailable") }
        var expanded = Data(repeating: 0, count: 39)
        expanded.replaceSubrange(0..<min(31, report.count), with: report.prefix(min(31, report.count)))
        let timestamp = DispatchTime.now().uptimeNanoseconds & 0xffff_ffff_ffff
        for index in 0..<6 {
            expanded[31 + index] = UInt8((timestamp >> (8 * index)) & 0xff)
        }
        try keyboardClient.send(expanded)
    }

    func checkDisplay() throws {
        do {
            let size = try readDisplay()
            guard size == (width, height) else { throw AXDTX.Failure("USB display changed; reprepare required") }
            lastDisplayCheck = now()
            displayMaySleep = false
        } catch {
            cancel()
            throw error
        }
    }

    private func validateHeldContact() throws {
        if now() - lastDisplayCheck >= 0.5 { try checkDisplay() }
        if let start = downSince, now() - start > 60 {
            cancel()
            throw AXDTX.Failure("USB held contact deadline exceeded")
        }
    }

    func tick() throws {
        if !displayMaySleep || contact.point != nil { try validateHeldContact() }
        // Keep the contact stationary during holds; see USBTouchSession.tick().
    }

    func cancel() {
        contact.cancel()
        keyboard?.cancel()
        buttons?.cancel()
        downSince = nil
        touchActive = false
    }

    func paste(_ text: String) throws {
        guard let pasteboard else { throw AXDTX.Failure("USB pasteboard service unavailable") }
        guard let keyboard else { throw AXDTX.Failure("USB keyboard surface unavailable for paste") }
        guard keyboard.releaseConfirmed else {
            throw AXDTX.Failure("USB keyboard release unconfirmed; reprepare required")
        }
        guard contact.point == nil, contact.releaseConfirmed else {
            throw AXDTX.Failure("USB pointer busy or release unconfirmed")
        }
        try checkDisplay()
        try pasteboard.setText(text)
        let stroke = try USBKeyboardRequest.key("v", modifiers: ["command"])
        try keyboard.press(stroke, interrupted: interrupted)
        try indigo.ping()
    }

    func clipboardText() throws -> String? {
        guard let pasteboard else { throw AXDTX.Failure("USB pasteboard service unavailable") }
        return try pasteboard.getText()
    }

    func setClipboardText(_ text: String) throws {
        guard let pasteboard else { throw AXDTX.Failure("USB pasteboard service unavailable") }
        try pasteboard.setText(text)
    }

    func finish() throws {
        if let point = contact.point { try contact.up(point) }
        guard contact.releaseConfirmed else { throw AXDTX.Failure("USB contact release unconfirmed") }
        keyboard?.cancel()
        guard keyboard?.releaseConfirmed != false else { throw AXDTX.Failure("USB keyboard release unconfirmed") }
        buttons?.cancel()
        try buttons?.sync()
        downSince = nil
        try indigo.ping()
    }

    func execute(_ operation: String, points: [USBTouchPoint], duration: Double,
                 strokes: [USBKeyboardStroke]? = nil) throws {
        try USBTouchRequest.validate(operation, points: points, duration: duration, strokes: strokes)
        guard keyboard?.releaseConfirmed != false else { throw AXDTX.Failure("USB keyboard release unconfirmed") }
        guard buttons?.releaseConfirmed != false else { throw AXDTX.Failure("USB button release unconfirmed") }
        try buttons?.sync()
        if let button = USBHardwareButton(rawValue: operation) {
            guard let buttons else { throw AXDTX.Failure("USB Indigo button service unavailable") }
            guard contact.point == nil, contact.releaseConfirmed else {
                throw AXDTX.Failure("USB pointer busy or release unconfirmed")
            }
            if button == .power { displayMaySleep = true }
            try buttons.press(button, interrupted: interrupted)
            return
        }
        switch operation {
        case "keyboard":
            guard let keyboard, let strokes else { throw AXDTX.Failure("USB keyboard surface unavailable") }
            guard contact.point == nil, contact.releaseConfirmed else {
                throw AXDTX.Failure("USB pointer busy or release unconfirmed")
            }
            try checkDisplay()
            for stroke in strokes {
                try validateHeldContact()
                try keyboard.press(stroke, interrupted: interrupted)
            }
            try indigo.ping()
        case "down":
            try checkDisplay(); try contact.down(points[0]); downSince = now()
        case "move":
            try validateHeldContact(); try contact.move(points[0])
        case "up":
            try validateHeldContact(); try contact.up(points[0]); downSince = nil; try indigo.ping()
        case "cancel":
            cancel(); try finish()
        case "tap", "swipe":
            try checkDisplay()
            defer { cancel() }
            try contact.down(points[0]); downSince = now()
            let steps = max(4, Int(ceil(duration / 0.02)))
            for index in 1...steps {
                guard !interrupted() else { throw AXDTX.Failure("USB gesture cancelled; replayAllowed=false") }
                let progress = Double(index) / Double(steps) * Double(points.count - 1)
                let segment = min(points.count - 1, Int(progress))
                let next = min(points.count - 1, segment + 1)
                let fraction = progress - Double(segment)
                let point = USBTouchPoint(x: points[segment].x + (points[next].x - points[segment].x) * fraction,
                                          y: points[segment].y + (points[next].y - points[segment].y) * fraction)
                Thread.sleep(forTimeInterval: max(0.02, duration / Double(steps)))
                try validateHeldContact()
                try contact.move(point)
            }
            try contact.up(points.last!); downSince = nil; try indigo.ping()
        default:
            throw AXDTX.Failure("Unsupported USB touch operation")
        }
    }
}
