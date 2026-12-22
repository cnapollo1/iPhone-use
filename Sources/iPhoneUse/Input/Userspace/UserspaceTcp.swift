import Darwin
import Foundation

/// Packet-level view of a pure userspace CoreDeviceProxy CDTunnel.
/// Uses the usbmux/lockdown/TLS stack instead of Apple's host CoreDevice.framework broker,
/// so opening the tunnel does not disturb the active CoreMediaIO capture session.
final class UserspacePacketTunnel {
    private let tunnel: PureCoreDeviceTunnel
    let mtu: Int
    let clientAddress: Data
    let serverAddress: Data
    let rsdPort: UInt16

    init(udid: String) throws {
        let tunnel = try PureCoreDeviceTunnel(udid: udid)
        self.tunnel = tunnel
        self.mtu = tunnel.mtu
        self.clientAddress = try UserspaceIPv6Tcp.ipv6Data(tunnel.clientAddress)
        self.serverAddress = try UserspaceIPv6Tcp.ipv6Data(tunnel.serverAddress)
        self.rsdPort = tunnel.serverRSDPort
        guard rsdPort > 0 else { throw AXDTX.Failure("Invalid CoreDevice tunnel endpoint") }
    }

    func sendPacket(_ packet: Data) throws {
        try tunnel.sendPacket(packet)
    }

    func readPacket() throws -> Data? {
        try tunnel.readPacket()
    }
}

struct UserspaceTcpSegment {
    let srcPort: UInt16
    let dstPort: UInt16
    let seq: UInt32
    let ack: UInt32
    let flags: UInt8
    let window: UInt16
    let payload: Data
}

enum UserspaceIPv6Tcp {
    static func ipv6Data(_ text: String) throws -> Data {
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else {
            throw AXDTX.Failure("Invalid IPv6 address: \(text)")
        }
        return withUnsafeBytes(of: &address) { Data($0) }
    }

    static let fin: UInt8 = 0x01
    static let syn: UInt8 = 0x02
    static let rst: UInt8 = 0x04
    static let psh: UInt8 = 0x08
    static let ack: UInt8 = 0x10
    private static let ipv6HeaderLength = 40
    private static let tcpHeaderLength = 20
    private static let protoTCP: UInt8 = 6
    private static let protoICMP6: UInt8 = 58

    static func buildTCP(local: Data, remote: Data, srcPort: UInt16, dstPort: UInt16,
                         seq: UInt32, ack: UInt32, flags: UInt8, window: UInt16,
                         payload: Data) throws -> Data {
        guard local.count == 16, remote.count == 16 else { throw AXDTX.Failure("IPv6 addresses required") }
        let tcpLength = tcpHeaderLength + payload.count
        var packet = Data(repeating: 0, count: ipv6HeaderLength + tcpLength)
        packet[0] = 0x60
        packet[4] = UInt8((tcpLength >> 8) & 0xff)
        packet[5] = UInt8(tcpLength & 0xff)
        packet[6] = protoTCP
        packet[7] = 64
        packet.replaceSubrange(8..<24, with: local)
        packet.replaceSubrange(24..<40, with: remote)
        let t = ipv6HeaderLength
        write16(&packet, t, srcPort)
        write16(&packet, t + 2, dstPort)
        write32(&packet, t + 4, seq)
        write32(&packet, t + 8, ack)
        packet[t + 12] = 0x50
        packet[t + 13] = flags
        write16(&packet, t + 14, window)
        packet.replaceSubrange(t + tcpHeaderLength..<t + tcpLength, with: payload)
        let checksum = tcpChecksum(local: local, remote: remote, segment: packet.subdata(in: t..<(t + tcpLength)))
        write16(&packet, t + 16, checksum)
        return packet
    }

    static func parseTCP(_ packet: Data) -> UserspaceTcpSegment? {
        guard packet.count >= ipv6HeaderLength + tcpHeaderLength,
              (packet[0] >> 4) == 6, packet[6] == protoTCP else { return nil }
        let payloadLength = Int(packet[4]) << 8 | Int(packet[5])
        let total = ipv6HeaderLength + payloadLength
        guard payloadLength >= tcpHeaderLength, packet.count >= total else { return nil }
        let t = ipv6HeaderLength
        let dataOffset = Int(packet[t + 12] >> 4) * 4
        guard dataOffset >= tcpHeaderLength, dataOffset <= payloadLength else { return nil }
        let srcPort = read16(packet, t)
        let dstPort = read16(packet, t + 2)
        let seq = read32(packet, t + 4)
        let ack = read32(packet, t + 8)
        let flags = packet[t + 13]
        let window = read16(packet, t + 14)
        let payloadStart = t + dataOffset
        let payload = payloadStart < total ? packet.subdata(in: payloadStart..<total) : Data()
        return UserspaceTcpSegment(srcPort: srcPort, dstPort: dstPort, seq: seq, ack: ack,
                                   flags: flags, window: window, payload: payload)
    }

    static func buildIcmp6Echo(local: Data, remote: Data) -> Data {
        var body = Data([128, 0, 0, 0, 0x70, 0x6d, 0, 0])
        body.append(Data("pmd3".utf8))
        var pseudo = Data()
        pseudo.append(local)
        pseudo.append(remote)
        pseudo.append(contentsOf: [0, 0, UInt8((body.count >> 8) & 0xff), UInt8(body.count & 0xff)])
        pseudo.append(contentsOf: [0, 0, 0, protoICMP6])
        pseudo.append(body)
        let sum = onesComplement(pseudo)
        write16(&body, 2, sum)
        var packet = Data(repeating: 0, count: ipv6HeaderLength)
        packet[0] = 0x60
        write16(&packet, 4, UInt16(body.count))
        packet[6] = protoICMP6
        packet[7] = 64
        packet.replaceSubrange(8..<24, with: local)
        packet.replaceSubrange(24..<40, with: remote)
        packet.append(body)
        return packet
    }

    static func ipv6Text(_ data: Data) throws -> String {
        guard data.count == 16 else { throw AXDTX.Failure("Invalid IPv6 address") }
        var address = in6_addr()
        data.withUnsafeBytes { src in
            withUnsafeMutableBytes(of: &address) { dst in dst.copyMemory(from: src) }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else {
            throw AXDTX.Failure("Invalid IPv6 address")
        }
        return String(cString: buffer)
    }

    private static func tcpChecksum(local: Data, remote: Data, segment: Data) -> UInt16 {
        var pseudo = Data()
        pseudo.append(local)
        pseudo.append(remote)
        pseudo.append(contentsOf: [UInt8((segment.count >> 24) & 0xff), UInt8((segment.count >> 16) & 0xff),
                                   UInt8((segment.count >> 8) & 0xff), UInt8(segment.count & 0xff)])
        pseudo.append(contentsOf: [0, 0, 0, protoTCP])
        pseudo.append(segment)
        return onesComplement(pseudo)
    }

    private static func onesComplement(_ data: Data) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index < data.count {
            let hi = UInt32(data[index])
            let lo = index + 1 < data.count ? UInt32(data[index + 1]) : 0
            sum += (hi << 8) | lo
            index += 2
        }
        while (sum >> 16) != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        let result = UInt16(~sum & 0xffff)
        return result == 0 ? 0xffff : result
    }

    private static func write16(_ data: inout Data, _ offset: Int, _ value: UInt16) {
        data[offset] = UInt8((value >> 8) & 0xff)
        data[offset + 1] = UInt8(value & 0xff)
    }
    private static func write32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        data[offset] = UInt8((value >> 24) & 0xff)
        data[offset + 1] = UInt8((value >> 16) & 0xff)
        data[offset + 2] = UInt8((value >> 8) & 0xff)
        data[offset + 3] = UInt8(value & 0xff)
    }
    private static func read16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }
    private static func read32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
    }
}

final class UserspaceTcpStack {
    private let tunnel: UserspacePacketTunnel
    private let localAddress: Data
    private let remoteAddress: Data
    let mss: Int
    private let lock = NSLock()
    private var connections: [UInt16: UserspaceTcpConnection] = [:]
    private var nextPort: UInt16 = 40000
    private var disposed = false
    private var transportClosed = false
    private var readerThread: Thread?

    init(tunnel: UserspacePacketTunnel) {
        self.tunnel = tunnel
        self.localAddress = tunnel.clientAddress
        self.remoteAddress = tunnel.serverAddress
        self.mss = max(1, min(tunnel.mtu - 60, 1400))
        let thread = Thread { [weak self] in self?.readerLoop() }
        thread.name = "iphone-use.userspace-tcp-reader"
        thread.qualityOfService = .userInitiated
        thread.start()
        self.readerThread = thread
    }

    var isAlive: Bool { lock.withLock { !transportClosed && !disposed } }

    func connect(port: UInt16) throws -> UserspaceTcpConnection {
        guard port > 0 else { throw AXDTX.Failure("Invalid TCP port") }
        let localPort: UInt16
        let connection: UserspaceTcpConnection
        lock.lock()
        if disposed || transportClosed { lock.unlock(); throw AXDTX.Failure("Tunnel transport closed") }
        localPort = allocatePortLocked()
        connection = UserspaceTcpConnection(stack: self, local: localAddress, remote: remoteAddress,
                                            localPort: localPort, remotePort: port)
        connections[localPort] = connection
        lock.unlock()
        do {
            sendNudge()
            try connection.open()
            return connection
        } catch {
            removeConnection(localPort)
            connection.close()
            throw error
        }
    }

    func dispose() {
        lock.lock()
        guard !disposed else { lock.unlock(); return }
        disposed = true
        let all = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        for connection in all { connection.onTransportClosed() }
    }

    func sendTCP(src: Data, dst: Data, srcPort: UInt16, dstPort: UInt16,
                 seq: UInt32, ack: UInt32, flags: UInt8, payload: Data) throws {
        let packet = try UserspaceIPv6Tcp.buildTCP(local: src, remote: dst, srcPort: srcPort, dstPort: dstPort,
                                                   seq: seq, ack: ack, flags: flags, window: 65535, payload: payload)
        try tunnel.sendPacket(packet)
    }

    func sendNudge() {
        let packet = UserspaceIPv6Tcp.buildIcmp6Echo(local: localAddress, remote: remoteAddress)
        try? tunnel.sendPacket(packet)
    }

    func removeConnection(_ localPort: UInt16) {
        lock.withLock { _ = connections.removeValue(forKey: localPort) }
    }

    private func allocatePortLocked() -> UInt16 {
        for _ in 0..<2000 {
            let candidate = nextPort
            nextPort = nextPort == 65000 ? 40000 : nextPort + 1
            if connections[candidate] == nil { return candidate }
        }
        return 40000
    }

    private func readerLoop() {
        while true {
            if lock.withLock({ disposed }) { break }
            let packet: Data?
            do {
                packet = try tunnel.readPacket()
            } catch {
                FileHandle.standardError.write(Data("UserspaceTcp reader error: \(error)\n".utf8))
                break
            }
            guard let packet else { FileHandle.standardError.write(Data("UserspaceTcp reader EOF\n".utf8)); break }
            guard let segment = UserspaceIPv6Tcp.parseTCP(packet) else { continue }
            let connection = lock.withLock { connections[segment.dstPort] }
            connection?.onSegment(segment)
        }
        lock.lock()
        transportClosed = true
        let all = Array(connections.values)
        lock.unlock()
        for connection in all { connection.onTransportClosed() }
    }
}

final class UserspaceTcpConnection: AXByteStream {
    private let stack: UserspaceTcpStack
    private let localAddress: Data
    private let remoteAddress: Data
    private let localPort: UInt16
    private let remotePort: UInt16
    private let condition = NSCondition()
    private var receiveBuffer = Data()
    private var seq: UInt32 = UInt32.random(in: 1...0x7fff_ffff)
    private var recvNext: UInt32 = 0
    private var peerAck: UInt32 = 0
    private var connected = false
    private var closed = false
    private var reset = false
    private var finReceived = false
    let readTimeout: TimeInterval = 15
    let writeTimeout: TimeInterval = 15

    init(stack: UserspaceTcpStack, local: Data, remote: Data, localPort: UInt16, remotePort: UInt16) {
        self.stack = stack
        self.localAddress = local
        self.remoteAddress = remote
        self.localPort = localPort
        self.remotePort = remotePort
    }

    deinit { close() }

    func open() throws {
        condition.lock()
        let initial = seq
        condition.unlock()
        for _ in 0..<3 {
            condition.lock()
            if connected && !closed { condition.unlock(); return }
            condition.unlock()
            condition.lock()
            do {
                try sendLocked(flags: UserspaceIPv6Tcp.syn, seq: initial, ack: 0, payload: Data())
            } catch {
                condition.unlock()
                throw error
            }
            let deadline = Date().addingTimeInterval(1)
            while !connected && !closed && !reset {
                if !condition.wait(until: deadline) { break }
            }
            let done = connected && !closed
            condition.unlock()
            if done { return }
            stack.sendNudge()
        }
        condition.lock()
        defer { condition.unlock() }
        if reset { throw AXDTX.Failure("TCP connection reset during handshake") }
        if !connected { throw AXDTX.Failure("TCP SYN-ACK timeout") }
    }

    func onSegment(_ segment: UserspaceTcpSegment) {
        condition.lock()
        defer { condition.unlock() }
        if closed { return }
        if segment.flags & UserspaceIPv6Tcp.rst != 0 {
            reset = true
            closed = true
            condition.broadcast()
            return
        }
        if segment.flags & UserspaceIPv6Tcp.syn != 0 {
            if segment.flags & UserspaceIPv6Tcp.ack != 0 && !connected {
                guard segment.ack == seq &+ 1 else { return }
                seq = segment.ack
                recvNext = segment.seq &+ 1
                connected = true
                peerAck = segment.ack
                try? sendLocked(flags: UserspaceIPv6Tcp.ack, seq: seq, ack: recvNext, payload: Data())
                condition.broadcast()
            }
            return
        }
        guard connected else { return }
        if Int32(bitPattern: segment.ack &- peerAck) > 0 { peerAck = segment.ack }
        if !segment.payload.isEmpty {
            if segment.seq == recvNext {
                receiveBuffer.append(segment.payload)
                recvNext &+= UInt32(segment.payload.count)
            }
            try? sendLocked(flags: UserspaceIPv6Tcp.ack, seq: seq, ack: recvNext, payload: Data())
            condition.broadcast()
        }
        if segment.flags & UserspaceIPv6Tcp.fin != 0 {
            if segment.seq &+ UInt32(segment.payload.count) == recvNext {
                recvNext &+= 1
                finReceived = true
            }
            try? sendLocked(flags: UserspaceIPv6Tcp.ack, seq: seq, ack: recvNext, payload: Data())
            condition.broadcast()
        } else if segment.seq != recvNext {
            try? sendLocked(flags: UserspaceIPv6Tcp.ack, seq: seq, ack: recvNext, payload: Data())
        } else {
            condition.broadcast()
        }
    }

    func onTransportClosed() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    func read(_ count: Int) throws -> Data {
        guard count >= 0, count <= AXDTX.limit else { throw AXDTX.Failure("Invalid userspace TCP read size") }
        if count == 0 { return Data() }
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(readTimeout)
        while receiveBuffer.count < count && !finReceived && !closed {
            if !condition.wait(until: deadline) { throw AXDTX.Failure("TCP read timeout") }
        }
        guard receiveBuffer.count >= count else {
            throw AXDTX.Failure(closed || finReceived ? "TCP connection closed" : "TCP read timeout")
        }
        let result = receiveBuffer.prefix(count)
        receiveBuffer.removeFirst(count)
        return Data(result)
    }

    func send(_ data: Data) throws {
        guard !data.isEmpty else { return }
        var offset = 0
        while offset < data.count {
            let length = min(stack.mss, data.count - offset)
            let chunk = data.subdata(in: offset..<(offset + length))
            offset += length
            try writeSegmentWithAck(chunk)
        }
    }

    func close() {
        condition.lock()
        if !closed {
            closed = true
            if connected {
                try? sendLocked(flags: UserspaceIPv6Tcp.fin | UserspaceIPv6Tcp.ack, seq: seq, ack: recvNext, payload: Data())
                seq &+= 1
            }
            condition.broadcast()
        }
        condition.unlock()
        stack.removeConnection(localPort)
    }

    private func writeSegmentWithAck(_ payload: Data) throws {
        condition.lock()
        defer { condition.unlock() }
        let ackTimeout = writeTimeout > 0 ? writeTimeout : 2
        for _ in 0..<3 {
            if closed { throw AXDTX.Failure("TCP connection closed") }
            let startSeq = seq
            seq &+= UInt32(payload.count)
            try sendLocked(flags: UserspaceIPv6Tcp.psh | UserspaceIPv6Tcp.ack, seq: startSeq, ack: recvNext, payload: payload)
            let target = startSeq &+ UInt32(payload.count)
            let deadline = Date().addingTimeInterval(ackTimeout)
            while !closed && Int32(bitPattern: peerAck &- target) < 0 {
                if !condition.wait(until: deadline) { break }
            }
            if closed { throw AXDTX.Failure("TCP connection closed") }
            if Int32(bitPattern: peerAck &- target) >= 0 { return }
            seq = startSeq
        }
        closed = true
        stack.removeConnection(localPort)
        condition.broadcast()
        throw AXDTX.Failure("TCP ACK timeout")
    }

    private func sendLocked(flags: UInt8, seq: UInt32, ack: UInt32, payload: Data) throws {
        try stack.sendTCP(src: localAddress, dst: remoteAddress, srcPort: localPort, dstPort: remotePort,
                          seq: seq, ack: ack, flags: flags, payload: payload)
    }
}
