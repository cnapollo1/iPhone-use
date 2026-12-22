import Foundation
import Security

private enum PureCoreDeviceError: Error, LocalizedError {
    case socket(String)
    case protocolError(String)
    case tls(String)
    case deviceUnsupported(String)

    var errorDescription: String? {
        switch self {
        case .socket(let message), .protocolError(let message), .tls(let message), .deviceUnsupported(let message):
            return message
        }
    }
}

/// A blocking byte stream over a POSIX file descriptor with per-operation timeouts.
private final class POSIXByteStream {
    let fd: Int32
    private let writeLock = NSLock()
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit {
        close()
    }

    func close() {
        writeLock.lock()
        defer { writeLock.unlock() }
        if !closed {
            closed = true
            Darwin.close(fd)
        }
    }

    func writeAll(_ data: Data) throws {
        guard !data.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        if closed { throw PureCoreDeviceError.socket("stream closed") }
        try data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base + offset, data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw PureCoreDeviceError.socket("write failed: \(String(cString: strerror(errno)))")
                }
                if written == 0 { throw PureCoreDeviceError.socket("write returned 0") }
                offset += written
            }
        }
    }

    /// Reads exactly `count` bytes. Returns nil when EOF occurs before any byte if `allowEOF` is true.
    func readExactly(_ count: Int, allowEOF: Bool = false) throws -> Data? {
        if count == 0 { return Data() }
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n: Int = data.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return Darwin.read(fd, base + offset, count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw PureCoreDeviceError.socket("read failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 {
                if allowEOF && offset == 0 { return nil }
                throw PureCoreDeviceError.socket("stream closed while reading")
            }
            offset += n
        }
        return data
    }
}

private struct UsbmuxReply {
    let dictionary: [String: Any]
}

private final class UsbmuxClientSwift {
    static let defaultSocketPath = "/var/run/usbmuxd"
    private static let ioTimeout: TimeInterval = 15

    private static func openUnixSocket(_ path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PureCoreDeviceError.socket("socket failed: \(String(cString: strerror(errno)))") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(fd)
            throw PureCoreDeviceError.socket("usbmux socket path too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in pathBytes.enumerated() {
                raw[index] = UInt8(bitPattern: byte)
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw PureCoreDeviceError.socket("usbmux connect failed: \(String(cString: strerror(code)))")
        }
        return fd
    }

    private static func buildPacket(_ dictionary: [String: Any], tag: UInt32 = 1) throws -> Data {
        let plist = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
        var packet = Data()
        let length = UInt32(16 + plist.count)
        appendLE32(&packet, length)
        appendLE32(&packet, 1)
        appendLE32(&packet, 8)
        appendLE32(&packet, tag)
        packet.append(plist)
        return packet
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }

    private static func readPlistBody(_ stream: POSIXByteStream) throws -> Data {
        guard let header = try stream.readExactly(16) else {
            throw PureCoreDeviceError.protocolError("usbmux closed before header")
        }
        let length = Int(header[0]) | (Int(header[1]) << 8) | (Int(header[2]) << 16) | (Int(header[3]) << 24)
        guard length >= 16 else { throw PureCoreDeviceError.protocolError("usbmux bad length: \(length)") }
        let bodyLength = length - 16
        return bodyLength > 0 ? (try stream.readExactly(bodyLength) ?? Data()) : Data()
    }

    private static func sendPlistRequest(_ stream: POSIXByteStream, _ request: [String: Any]) throws -> [String: Any] {
        try stream.writeAll(try buildPacket(request))
        let body = try readPlistBody(stream)
        let parsed = try PropertyListSerialization.propertyList(from: body, options: [], format: nil)
        guard let dictionary = parsed as? [String: Any] else {
            throw PureCoreDeviceError.protocolError("usbmux reply is not a dictionary")
        }
        return dictionary
    }

    static func findDeviceID(udid: String, socketPath: String = defaultSocketPath) throws -> Int {
        let fd = try openUnixSocket(socketPath)
        let stream = POSIXByteStream(fd: fd)
        defer { stream.close() }
        let response = try sendPlistRequest(stream, [
            "ClientVersionString": "iPhoneUse",
            "ProgName": "iPhoneUse",
            "kLibUSBMuxVersion": 3,
            "MessageType": "ListDevices"
        ])
        guard let entries = response["DeviceList"] as? [[String: Any]] else {
            throw PureCoreDeviceError.protocolError("usbmux ListDevices missing DeviceList")
        }
        let target = udid.replacingOccurrences(of: "-", with: "")
        for entry in entries {
            guard let props = entry["Properties"] as? [String: Any],
                  let serial = props["SerialNumber"] as? String,
                  serial.replacingOccurrences(of: "-", with: "").caseInsensitiveCompare(target) == .orderedSame else {
                continue
            }
            if let id = entry["DeviceID"] as? NSNumber { return id.intValue }
            if let id = entry["DeviceID"] as? Int { return id }
        }
        throw PureCoreDeviceError.protocolError("usbmux device not found: \(udid)")
    }

    static func readPairRecord(udid: String, socketPath: String = defaultSocketPath) throws -> [String: Any] {
        let fd = try openUnixSocket(socketPath)
        let stream = POSIXByteStream(fd: fd)
        defer { stream.close() }
        let response = try sendPlistRequest(stream, [
            "ClientVersionString": "iPhoneUse",
            "ProgName": "iPhoneUse",
            "kLibUSBMuxVersion": 3,
            "MessageType": "ReadPairRecord",
            "PairRecordID": udid
        ])
        if let raw = response["PairRecordData"] as? Data {
            let parsed = try PropertyListSerialization.propertyList(from: raw, options: [], format: nil)
            guard let record = parsed as? [String: Any] else {
                throw PureCoreDeviceError.protocolError("pair record is not a dictionary")
            }
            return record
        }
        if let number = response["Number"] as? NSNumber {
            throw PureCoreDeviceError.protocolError("usbmux ReadPairRecord failed with code \(number)")
        }
        throw PureCoreDeviceError.protocolError("usbmux has no pair record for \(udid)")
    }

    static func connect(udid: String, port: Int, socketPath: String = defaultSocketPath) throws -> POSIXByteStream {
        guard port > 0, port <= 65535 else { throw PureCoreDeviceError.protocolError("invalid port \(port)") }
        let deviceID = try findDeviceID(udid: udid, socketPath: socketPath)
        let fd = try openUnixSocket(socketPath)
        let stream = POSIXByteStream(fd: fd)
        do {
            let networkPort = Int(UInt16(port).byteSwapped)
            let response = try sendPlistRequest(stream, [
                "ClientVersionString": "iPhoneUse",
                "ProgName": "iPhoneUse",
                "kLibUSBMuxVersion": 3,
                "MessageType": "Connect",
                "DeviceID": deviceID,
                "PortNumber": networkPort
            ])
            guard (response["MessageType"] as? String) == "Result" else {
                throw PureCoreDeviceError.protocolError("usbmux Connect unexpected reply")
            }
            if let number = response["Number"] as? NSNumber, number.intValue != 0 {
                throw PureCoreDeviceError.protocolError("usbmux Connect failed with code \(number)")
            }
            return stream
        } catch {
            stream.close()
            throw error
        }
    }
}

private final class SSLByteStream {
    private let inner: POSIXByteStream
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let tempDir: URL
    private let listener: Int32
    private let writeLock = NSLock()
    private var closed = false

    init(inner: POSIXByteStream, certificatePEM: String, privateKeyPEM: String) throws {
        self.inner = inner
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iPhoneUse-tls-\(UUID().uuidString)")
        self.tempDir = dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let certURL = dir.appendingPathComponent("cert.pem")
        let keyURL = dir.appendingPathComponent("key.pem")
        try certificatePEM.write(to: certURL, atomically: true, encoding: .utf8)
        try privateKeyPEM.write(to: keyURL, atomically: true, encoding: .utf8)

        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            try? FileManager.default.removeItem(at: dir)
            throw PureCoreDeviceError.tls("cannot create TLS relay socket")
        }
        self.listener = listenFD
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = 0
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(listenFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(listenFD, 1) == 0 else {
            Darwin.close(listenFD)
            try? FileManager.default.removeItem(at: dir)
            throw PureCoreDeviceError.tls("cannot bind TLS relay socket")
        }
        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.getsockname(listenFD, sockaddrPointer, &boundLength)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(listenFD)
            try? FileManager.default.removeItem(at: dir)
            throw PureCoreDeviceError.tls("cannot read TLS relay port")
        }
        let port = UInt16(bigEndian: bound.sin_port)

        let relay = Thread { [weak self] in self?.relayLoop() }
        relay.start()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = [
            "s_client",
            "-connect", "127.0.0.1:\(port)",
            "-cert", certURL.path,
            "-key", keyURL.path,
            "-servername", "lockdown",
            "-quiet"
        ]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            Darwin.close(listenFD)
            try? FileManager.default.removeItem(at: dir)
            throw PureCoreDeviceError.tls("cannot start openssl s_client: \(error)")
        }
    }

    deinit { close() }

    private func relayLoop() {
        let accepted = Darwin.accept(listener, nil, nil)
        guard accepted >= 0 else { return }
        defer {
            Darwin.close(accepted)
            Darwin.close(listener)
        }
        let remoteFD = inner.fd
        var fds = [
            pollfd(fd: accepted, events: Int16(POLLIN), revents: 0),
            pollfd(fd: remoteFD, events: Int16(POLLIN), revents: 0)
        ]
        var buffer = [UInt8](repeating: 0, count: 16384)
        while !closed {
            let result = Darwin.poll(&fds, 2, 1000)
            if result < 0 {
                if errno == EINTR { continue }
                break
            }
            if result == 0 { continue }
            if (fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let n = Darwin.read(accepted, &buffer, buffer.count)
                if n <= 0 { break }
                if !writeFD(remoteFD, buffer, n) { break }
            }
            if (fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let n = Darwin.read(remoteFD, &buffer, buffer.count)
                if n <= 0 { break }
                if !writeFD(accepted, buffer, n) { break }
            }
        }
    }

    private func writeFD(_ fd: Int32, _ buffer: [UInt8], _ count: Int) -> Bool {
        var offset = 0
        while offset < count {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 15000)
            if ready <= 0 { return false }
            let n = buffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return Darwin.write(fd, base + offset, count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    func writeAll(_ data: Data) throws {
        guard !data.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        if closed { throw PureCoreDeviceError.socket("stream closed") }
        let fd = stdinPipe.fileHandleForWriting.fileDescriptor
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 15000)
                if ready <= 0 { return false }
                let n = Darwin.write(fd, base + offset, data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        if !ok { throw PureCoreDeviceError.tls("TLS write failed") }
    }

    func readExactly(_ count: Int, allowEOF: Bool = false) throws -> Data? {
        if count == 0 { return Data() }
        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 15000)
            if ready == 0 { throw PureCoreDeviceError.tls("TLS read timeout") }
            if ready < 0 {
                if errno == EINTR { continue }
                throw PureCoreDeviceError.tls("TLS poll failed")
            }
            let n: Int = data.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return Darwin.read(fd, base + offset, count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw PureCoreDeviceError.tls("TLS read failed")
            }
            if n == 0 {
                if allowEOF && offset == 0 { return nil }
                throw PureCoreDeviceError.tls("TLS stream closed while reading")
            }
            offset += n
        }
        return data
    }

    func close() {
        writeLock.lock()
        defer { writeLock.unlock() }
        if closed { return }
        closed = true
        if process.isRunning { process.terminate() }
        try? stdinPipe.fileHandleForWriting.close()
        try? stdoutPipe.fileHandleForReading.close()
        Darwin.close(listener)
        inner.close()
        try? FileManager.default.removeItem(at: tempDir)
    }
}

private enum ByteStream {
    case plain(POSIXByteStream)
    case tls(SSLByteStream)

    func writeAll(_ data: Data) throws {
        switch self {
        case .plain(let stream): try stream.writeAll(data)
        case .tls(let stream): try stream.writeAll(data)
        }
    }

    func readExactly(_ count: Int, allowEOF: Bool = false) throws -> Data? {
        switch self {
        case .plain(let stream): return try stream.readExactly(count, allowEOF: allowEOF)
        case .tls(let stream): return try stream.readExactly(count, allowEOF: allowEOF)
        }
    }

    func close() {
        switch self {
        case .plain(let stream): stream.close()
        case .tls(let stream): stream.close()
        }
    }
}

private final class PureLockdownClient {
    private let udid: String
    private let hostID: String
    private let systemBUID: String
    private let hostCertificatePEM: String
    private let hostPrivateKeyPEM: String
    private var stream: ByteStream?

    init(udid: String) throws {
        self.udid = udid
        let record = try UsbmuxClientSwift.readPairRecord(udid: udid)
        guard let hostID = record["HostID"] as? String, !hostID.isEmpty else {
            throw PureCoreDeviceError.protocolError("pair record missing HostID")
        }
        guard let systemBUID = record["SystemBUID"] as? String, !systemBUID.isEmpty else {
            throw PureCoreDeviceError.protocolError("pair record missing SystemBUID")
        }
        func pem(_ key: String) throws -> String {
            guard let value = record[key] else { throw PureCoreDeviceError.protocolError("pair record missing \(key)") }
            if let string = value as? String { return string }
            if let data = value as? Data, let string = String(data: data, encoding: .utf8) { return string }
            throw PureCoreDeviceError.protocolError("pair record \(key) has unexpected type")
        }
        self.hostID = hostID
        self.systemBUID = systemBUID
        self.hostCertificatePEM = try pem("HostCertificate")
        self.hostPrivateKeyPEM = try pem("HostPrivateKey")
    }

    deinit { close() }

    func connect() throws {
        if stream != nil { throw PureCoreDeviceError.protocolError("lockdown already connected") }
        let raw = try UsbmuxClientSwift.connect(udid: udid, port: 62078)
        var current: ByteStream = .plain(raw)
        stream = current
        do {
            let session = try request("StartSession", options: [
                "HostID": hostID,
                "SystemBUID": systemBUID
            ])
            if let ssl = session["EnableSessionSSL"] as? Bool, ssl {
                let tls = try SSLByteStream(inner: raw, certificatePEM: hostCertificatePEM, privateKeyPEM: hostPrivateKeyPEM)
                current = .tls(tls)
                stream = current
            }
            _ = try request("GetValue", options: [:])
        } catch {
            current.close()
            stream = nil
            throw error
        }
    }

    func startService(_ name: String) throws -> (port: Int, enableSSL: Bool) {
        let response = try request("StartService", options: ["Service": name])
        guard let portValue = response["Port"] else {
            throw PureCoreDeviceError.protocolError("lockdown StartService(\(name)) returned no Port")
        }
        let port: Int
        if let number = portValue as? NSNumber { port = number.intValue }
        else if let number = portValue as? Int { port = number }
        else { throw PureCoreDeviceError.protocolError("lockdown StartService(\(name)) invalid Port") }
        let ssl = (response["EnableServiceSSL"] as? Bool) ?? false
        return (port, ssl)
    }

    func connectService(_ name: String) throws -> ByteStream {
        let service = try startService(name)
        let raw = try UsbmuxClientSwift.connect(udid: udid, port: service.port)
        if service.enableSSL {
            do {
                let tls = try SSLByteStream(inner: raw, certificatePEM: hostCertificatePEM, privateKeyPEM: hostPrivateKeyPEM)
                return .tls(tls)
            } catch {
                raw.close()
                throw error
            }
        }
        return .plain(raw)
    }

    private func request(_ requestName: String, options: [String: Any] = [:]) throws -> [String: Any] {
        guard let stream else { throw PureCoreDeviceError.protocolError("lockdown not connected") }
        var payload: [String: Any] = [
            "Label": "iPhoneUse",
            "Request": requestName,
            "ClientVersionString": "iPhoneUse"
        ]
        for (key, value) in options { payload[key] = value }
        let plist = try PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)
        var frame = Data()
        let length = UInt32(plist.count)
        frame.append(UInt8((length >> 24) & 0xff))
        frame.append(UInt8((length >> 16) & 0xff))
        frame.append(UInt8((length >> 8) & 0xff))
        frame.append(UInt8(length & 0xff))
        frame.append(plist)
        try stream.writeAll(frame)
        guard let header = try stream.readExactly(4) else {
            throw PureCoreDeviceError.protocolError("lockdown closed before response")
        }
        let responseLength = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        guard responseLength > 0 else { throw PureCoreDeviceError.protocolError("lockdown bad response length") }
        guard let body = try stream.readExactly(responseLength) else {
            throw PureCoreDeviceError.protocolError("lockdown closed during response")
        }
        let parsed = try PropertyListSerialization.propertyList(from: body, options: [], format: nil)
        guard let response = parsed as? [String: Any] else {
            throw PureCoreDeviceError.protocolError("lockdown response is not a dictionary")
        }
        if let error = response["Error"] as? String {
            throw PureCoreDeviceError.protocolError("lockdown \(requestName) failed: \(error)")
        }
        return response
    }

    func close() {
        stream?.close()
        stream = nil
    }
}

/// Pure userspace CoreDevice tunnel (lockdown -> CoreDeviceProxy -> CDTunnel), matching
/// pymobiledevice3/MirrorUE and MHXY instead of Apple's host CoreDevice.framework broker.
final class PureCoreDeviceTunnel {
    static let proxyServiceName = "com.apple.internal.devicecompute.CoreDeviceProxy"
    private static let requestedMTU = 16000

    let clientAddress: String
    let serverAddress: String
    let serverRSDPort: UInt16
    let mtu: Int

    private var lockdown: PureLockdownClient?
    private var stream: ByteStream?
    private let writeLock = NSLock()

    init(udid: String) throws {
        let lockdown = try PureLockdownClient(udid: udid)
        self.lockdown = lockdown
        do {
            try lockdown.connect()
            let service = try lockdown.connectService(Self.proxyServiceName)
            self.stream = service
            let handshake = Self.handshakeRequest(mtu: Self.requestedMTU)
            try service.writeAll(handshake)
            guard let header = try service.readExactly(10), header.count == 10 else {
                throw PureCoreDeviceError.protocolError("CoreDeviceProxy closed during handshake")
            }
            let length = (Int(header[8]) << 8) | Int(header[9])
            let body = length > 0 ? (try service.readExactly(length) ?? Data()) : Data()
            var packet = Data(header)
            packet.append(body)
            let info = try Self.parseHandshakeResponse(packet)
            self.clientAddress = info.clientAddress
            self.serverAddress = info.serverAddress
            self.serverRSDPort = UInt16(info.serverRSDPort)
            self.mtu = info.mtu
        } catch {
            self.clientAddress = ""
            self.serverAddress = ""
            self.serverRSDPort = 0
            self.mtu = Self.requestedMTU
            self.stream?.close()
            self.stream = nil
            lockdown.close()
            throw error
        }
    }

    deinit { close() }

    func close() {
        stream?.close()
        stream = nil
        lockdown?.close()
        lockdown = nil
    }

    func sendPacket(_ packet: Data) throws {
        guard let stream else { throw PureCoreDeviceError.protocolError("tunnel not connected") }
        writeLock.lock()
        defer { writeLock.unlock() }
        try stream.writeAll(packet)
    }

    func readPacket() throws -> Data? {
        guard let stream else { throw PureCoreDeviceError.protocolError("tunnel not connected") }
        guard let header = try stream.readExactly(40, allowEOF: true), header.count == 40 else { return nil }
        let payloadLength = (Int(header[4]) << 8) | Int(header[5])
        let body = payloadLength > 0 ? (try stream.readExactly(payloadLength) ?? Data()) : Data()
        var packet = Data(header)
        packet.append(body)
        return packet
    }

    private static func handshakeRequest(mtu: Int) -> Data {
        let json = "{\"type\":\"clientHandshakeRequest\",\"mtu\":\(mtu)}"
        let body = Data(json.utf8)
        var packet = Data("CDTunnel".utf8)
        packet.append(UInt8((body.count >> 8) & 0xff))
        packet.append(UInt8(body.count & 0xff))
        packet.append(body)
        return packet
    }

    private static func parseHandshakeResponse(_ packet: Data) throws -> (clientAddress: String, mtu: Int, serverAddress: String, serverRSDPort: Int) {
        guard packet.count >= 10, String(data: packet.prefix(8), encoding: .ascii) == "CDTunnel" else {
            throw PureCoreDeviceError.protocolError("CDTunnel bad magic")
        }
        let length = (Int(packet[8]) << 8) | Int(packet[9])
        guard packet.count >= 10 + length else { throw PureCoreDeviceError.protocolError("CDTunnel packet truncated") }
        let jsonData = packet.subdata(in: 10..<(10 + length))
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let clientParameters = root["clientParameters"] as? [String: Any],
              let clientAddress = clientParameters["address"] as? String,
              let mtu = clientParameters["mtu"] as? Int,
              let serverAddress = root["serverAddress"] as? String,
              let serverRSDPort = root["serverRSDPort"] as? Int else {
            throw PureCoreDeviceError.protocolError("CDTunnel response missing fields")
        }
        return (clientAddress, mtu, serverAddress, serverRSDPort)
    }
}
