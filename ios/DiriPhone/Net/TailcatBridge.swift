import Darwin
import Foundation
import TailcatKit

/// Bridges a local loopback TCP listener to one paired Mac's Tailcat endpoint.
///
/// The rest of the app keeps speaking ordinary HTTP/SSE/WebSocket URLs through URLSession:
/// a Tailcat gateway's requests go to `http://127.0.0.1:<localPort>`, and every accepted local
/// connection is forwarded over one TailcatKit TCP connection to the Mac's phone gateway port.
/// No system VPN, route or permission is involved.
final class TailcatBridge: @unchecked Sendable {
    let localBaseURL: URL
    private let listenFD: Int32
    private let port: UInt16
    private let client: TailcatClient
    private let queue = DispatchQueue(label: "dev.dirijor.tailcat-bridge")
    private let lock = NSLock()
    private var stopped = false
    private var connections: [Int: BridgeConnection] = [:]

    init(address: String, port: UInt16) throws {
        guard let tailcatAddress = TailcatAddress(rawValue: address) else {
            throw TailcatError.invalidAddress("Invalid Tailcat address")
        }
        _ = try tailcatAddress.parse()
        self.port = port
        self.client = try TailcatClient(address: tailcatAddress)
        let listener = try Self.loopbackListener()
        self.listenFD = listener.fd
        self.localBaseURL = URL(string: "http://127.0.0.1:\(listener.port)")!
        queue.async { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        queue.async { [weak self] in
            guard let self else { return }
            let live = self.connections.values
            self.connections.removeAll()
            for connection in live { connection.close() }
        }
        Task { await client.close() }
    }

    deinit {
        stop()
    }

    private static func loopbackListener() throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
        }
        var name = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
        }
        return (fd, UInt16(bigEndian: name.sin_port))
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let closing = stopped
            lock.unlock()
            if closing { return }
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &length)
                }
            }
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            let connection = BridgeConnection(fd: fd, remotePort: port, client: client) { [weak self] id in
                self?.remove(id)
            }
            let id = connection.id
            lock.lock()
            if stopped {
                lock.unlock()
                connection.close()
                return
            }
            connections[id] = connection
            lock.unlock()
            connection.start()
        }
    }

    private func remove(_ id: Int) {
        lock.lock()
        connections.removeValue(forKey: id)
        lock.unlock()
    }
}

/// One accepted localhost connection paired with one TailcatKit TCP stream.
private final class BridgeConnection: @unchecked Sendable {
    let id: Int
    private let fd: Int32
    private let remotePort: UInt16
    private let client: TailcatClient
    private let queue: DispatchQueue
    private let onEnd: @Sendable (Int) -> Void
    private let lock = NSLock()

    private var remote: Connection?
    private var source: DispatchSourceRead?
    private var sendTask: Task<Void, Never>?
    private var remoteTask: Task<Void, Never>?
    private var fdClosed = false
    private var ended = false

    init(fd: Int32, remotePort: UInt16, client: TailcatClient, onEnd: @escaping @Sendable (Int) -> Void) {
        self.id = Int(fd)
        self.fd = fd
        self.remotePort = remotePort
        self.client = client
        self.onEnd = onEnd
        self.queue = DispatchQueue(label: "dev.dirijor.tailcat-conn-\(fd)")
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let remote = try await self.client.connect(port: self.remotePort, timeout: .seconds(12))
                    self.queue.async { self.begin(with: remote) }
                } catch {
                    self.close()
                }
            }
        }
    }

    private func begin(with remote: Connection) {
        lock.lock()
        if ended {
            lock.unlock()
            Task { await remote.close() }
            return
        }
        self.remote = remote
        lock.unlock()

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readLocal() }
        source.setCancelHandler { [weak self] in self?.cancelSource() }
        self.source = source
        source.resume()

        remoteTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await chunk in remote.incoming {
                    try self.writeLocal(chunk)
                }
            } catch {
                // The tunnel dropped or closed; end the local HTTP stream too.
            }
            self.queue.async { self.close() }
        }
    }

    private func readLocal() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = buffer.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
        if count > 0 {
            let data = Data(buffer[0..<count])
            let remote = self.remote
            let previous = sendTask
            sendTask = Task {
                await previous?.value
                if let remote {
                    do { try await remote.send(data) } catch { self.queue.async { self.close() } }
                }
            }
        } else if count == 0 {
            finishLocalWriting()
        } else if errno != EAGAIN && errno != EINTR {
            close()
        }
    }

    private func finishLocalWriting() {
        source?.cancel()
        source = nil
        let remote = self.remote
        let previous = sendTask
        Task {
            await previous?.value
            if let remote { try? await remote.closeWrite() }
        }
    }

    private func cancelSource() {
        // The source is done reading; the local fd stays open until the remote side ends so the
        // response can still be written.
        lock.lock()
        let already = ended
        lock.unlock()
        if already { closeLocalFD() }
    }

    private func writeLocal(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.send(fd, base.advanced(by: written), raw.count - written, 0)
                if n > 0 {
                    written += n
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPIPE)
            }
        }
    }

    func close() {
        lock.lock()
        if ended {
            lock.unlock()
            return
        }
        ended = true
        let source = self.source
        let remote = self.remote
        let sendTask = self.sendTask
        let remoteTask = self.remoteTask
        self.source = nil
        self.remote = nil
        self.sendTask = nil
        self.remoteTask = nil
        lock.unlock()

        source?.cancel()
        sendTask?.cancel()
        remoteTask?.cancel()
        closeLocalFD()
        if let remote {
            Task { await remote.close() }
        }
        onEnd(id)
    }

    private func closeLocalFD() {
        lock.lock()
        if fdClosed {
            lock.unlock()
            return
        }
        fdClosed = true
        lock.unlock()
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    deinit {
        closeLocalFD()
    }
}


/// Keeps one loopback bridge per paired Tailcat Mac while the app is running.
@MainActor
final class TailcatBridgeManager {
    private var bridges: [String: TailcatBridge] = [:]

    func bridge(for endpoint: DiriClient.Endpoint) throws -> TailcatBridge {
        guard let address = endpoint.tailcatAddress else {
            throw TailcatError.invalidAddress("Not a Tailcat endpoint")
        }
        if let existing = bridges[endpoint.identityKey] { return existing }
        let bridge = try TailcatBridge(address: address, port: endpoint.tailcatPort)
        bridges[endpoint.identityKey] = bridge
        return bridge
    }

    func prune(keeping keys: Set<String>) {
        for (key, bridge) in bridges where !keys.contains(key) {
            bridge.stop()
            bridges.removeValue(forKey: key)
        }
    }

    /// Drops every loopback bridge and its Tailcat client so a fresh dial is
    /// made on the next request. The caller must rebuild the DiriClients that
    /// pointed at the old loopback ports.
    func resetAll() {
        let old = bridges
        bridges = [:]
        for (_, bridge) in old { bridge.stop() }
    }
}
