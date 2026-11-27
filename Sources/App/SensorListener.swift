import Foundation

/// Receives slap and turn events from the root helper over localhost UDP.
final class SensorListener {
    var onHit: ((Double) -> Void)?
    var onTurn: ((RotationEvent) -> Void)?
    /// "sim <g>" — a simulated slap for testing: printf 'sim 0.4' | nc -u -w0 127.0.0.1 47474
    var onSimulatedHit: ((Double) -> Void)?
    /// "simturn <degrees> <peak deg/s>" — a simulated turn for testing.
    var onSimulatedTurn: ((RotationEvent) -> Void)?
    var onAlive: ((Int, Double) -> Void)?

    private var fd: Int32 = -1
    private var source: DispatchSourceRead?

    /// Returns false when the port is taken (most likely another SlapBack instance).
    func start(port: UInt16) -> Bool {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { close(fd); fd = -1; return false }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in self?.drain() }
        source.resume()
        self.source = source
        return true
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            guard n > 0 else { return }
            let parts = String(decoding: buffer[0..<n], as: UTF8.self).split(separator: " ")
            switch parts.first {
            case "hit" where parts.count >= 2:
                if let g = Double(parts[1]) { onHit?(g) }
            case "sim" where parts.count >= 2:
                if let g = Double(parts[1]) { onSimulatedHit?(g) }
            case let kind? where (kind == "turn" || kind == "simturn") && parts.count >= 3:
                guard let angle = Double(parts[1]), let peak = Double(parts[2]) else { break }
                let event = RotationEvent(angle: angle, peakSpeed: peak)
                if kind == "turn" { onTurn?(event) } else { onSimulatedTurn?(event) }
            case "alive" where parts.count >= 3:
                if let hz = Int(parts[1]), let noise = Double(parts[2]) { onAlive?(hz, noise) }
            default:
                break
            }
        }
    }
}
