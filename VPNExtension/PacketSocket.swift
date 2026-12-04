import Darwin
import Foundation
import NetworkExtension

/// Passes OpenVPN's IP datagrams to the public packet-flow API. The client
/// adapter keeps the peer descriptor alive until OpenVPN has stopped.
final class PacketSocket: @unchecked Sendable {
    let openVPNDescriptor: Int32
    private let localDescriptor: Int32
    private let flow: NEPacketTunnelFlow
    private let queue = DispatchQueue(label: "RUWAC VPN packets")
    private let readable: DispatchSourceRead
    private var running = false
    private var stopped = false
    private var buffer = [UInt8](repeating: 0, count: PacketSocket.maximumPacketBytes)
    private static let maximumPacketBytes = 65_600

    init(flow: NEPacketTunnelFlow) throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let local = descriptors[0]
        let peer = descriptors[1]
        var noSignal: Int32 = 1
        guard fcntl(local, F_SETFL, O_NONBLOCK) == 0,
              fcntl(local, F_SETFD, FD_CLOEXEC) == 0, fcntl(peer, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(local, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(local)
            close(peer)
            throw error
        }
        self.flow = flow
        localDescriptor = local
        openVPNDescriptor = peer
        readable = DispatchSource.makeReadSource(fileDescriptor: local, queue: queue)
        readable.setEventHandler { [weak self] in self?.writeToTunnel() }
        readable.setCancelHandler { close(local) }
        readable.activate()
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.running, !self.stopped else { return }
            self.running = true
            self.readFromTunnel()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.stopped = true
            self.readable.cancel()
        }
    }

    deinit {
        readable.cancel()
        close(openVPNDescriptor)
    }

    private func readFromTunnel() {
        flow.readPackets { [weak self] packets, protocols in
            self?.queue.async { [weak self] in
                guard let self, self.running else { return }
                for (packet, family) in zip(packets, protocols) {
                    if let frame = Self.encode(packet, family: family.uint32Value) {
                        // Congestion drops a datagram and applies backpressure to the IP transport.
                        _ = frame.withUnsafeBytes { send(self.localDescriptor, $0.baseAddress, $0.count, 0) }
                    }
                }
                self.readFromTunnel()
            }
        }
    }

    private func writeToTunnel() {
        guard running else { return }
        var packets: [Data] = []
        var protocols: [NSNumber] = []
        for _ in 0..<32 {
            let count = buffer.withUnsafeMutableBytes { recv(localDescriptor, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { break }
            if let packet = Self.decode(Data(buffer.prefix(count))) {
                packets.append(packet.bytes)
                protocols.append(NSNumber(value: packet.family))
            }
        }
        if !packets.isEmpty { flow.writePackets(packets, withProtocols: protocols) }
    }

    static func encode(_ bytes: Data, family: UInt32) -> Data? {
        guard valid(bytes, family: family) else { return nil }
        var order = family.bigEndian
        return withUnsafeBytes(of: &order) { Data($0) } + bytes
    }

    static func decode(_ frame: Data) -> (bytes: Data, family: UInt32)? {
        guard frame.count > 4, frame.count <= maximumPacketBytes else { return nil }
        let family = frame.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let payload = Data(frame.dropFirst(4))
        return valid(payload, family: family) ? (payload, family) : nil
    }

    private static func valid(_ bytes: Data, family: UInt32) -> Bool {
        guard bytes.count <= maximumPacketBytes - 4, let version = bytes.first.map({ $0 >> 4 }) else { return false }
        return (family == UInt32(AF_INET) && version == 4 && bytes.count >= 20) ||
            (family == UInt32(AF_INET6) && version == 6 && bytes.count >= 40)
    }
}
