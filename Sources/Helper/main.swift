// slapd — optional root helper for SlapBack.
//
// Only needed on Macs where the motion sensor is asleep: waking it requires setting
// properties on the AppleSPUHIDDriver service, which only root may do. The helper
// keeps the accelerometer and gyroscope awake, detects slaps and turns itself and
// forwards them to the menu bar app over localhost UDP (the app ignores them while
// it reads the sensor directly).
//
// Calibration / debugging:  ./slapd --debug   (sudo only if the sensor is asleep)

import Foundation

let debug = CommandLine.arguments.contains("--debug")
let imuUsages: Set<Int> = [IMUUsage.accelerometer, IMUUsage.gyroscope]

func log(_ message: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write("\(ts) slapd: \(message)\n".data(using: .utf8)!)
}

final class Sender {
    private let fd = socket(AF_INET, SOCK_DGRAM, 0)
    private var address = sockaddr_in()

    init(port: UInt16) {
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
    }

    func send(_ message: String) {
        let bytes = Array(message.utf8)
        withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                _ = sendto(fd, bytes, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

let sender = Sender(port: SlapProtocol.port)
let sensor = MotionSensor()
// Report the running angle of each turn in small steps; the app applies its own threshold.
sensor.rotationDetector.progressStep = SlapProtocol.minTurnAngle
sensor.onHit = { peak, rotation in
    sender.send(String(format: "hit %.4f", peak))
    if debug { log(String(format: "HIT %.3f g (rotated %.1f°)", peak, rotation)) }
}
sensor.onMovedBump = { peak, reason in
    if debug { log(String(format: "bump %.3f g ignored: %@", peak, reason)) }
}
sensor.rotationDetector.onTurnEnded = { angle, peak, duration in
    if debug && angle >= 5 { log(String(format: "turn ended: %.0f° · peak %.0f°/s · %.2f s", angle, peak, duration)) }
}
sensor.onTurn = { turn in
    sender.send(String(format: "turn %.1f %.1f", turn.angle, turn.peakSpeed))
    if debug { log(String(format: "TURN %.0f° peak %.0f°/s", turn.angle, turn.peakSpeed)) }
}

guard sensor.accelerometer.isPresent else {
    log("no motion sensor found (needs an Apple Silicon MacBook, M2 or newer)")
    exit(2)
}
if geteuid() == 0 {
    log("woke \(wakeSensor(usages: imuUsages)) SPU driver(s)")
}
let openResult = sensor.open()
log(openResult == kIOReturnSuccess ? "motion sensor opened" : String(format: "open failed: 0x%08x", openResult))

var silentSeconds = 0
let heartbeat = Timer(timeInterval: 1.0, repeats: true) { _ in
    let hz = sensor.accelerometer.takeReportCount()
    let gyroHz = sensor.gyroscope.takeReportCount()
    if debug {
        log(String(format: "accel %4d Hz  noise %.4f g  max %.4f g   gyro %4d Hz  max %.1f°/s",
                   hz, sensor.slapDetector.noise, sensor.slapDetector.maxSinceReset,
                   gyroHz, sensor.rotationDetector.maxSpeedSinceReset))
    }
    sensor.slapDetector.maxSinceReset = 0
    sensor.rotationDetector.maxSpeedSinceReset = 0
    if hz > 0 {
        if silentSeconds >= 2 { log("sensor streaming (\(hz) Hz)") }
        silentSeconds = 0
        sender.send(String(format: "alive %d %.4f", hz, sensor.slapDetector.noise))
        return
    }
    // No data: right after start, after the Mac woke from sleep, or not root.
    silentSeconds += 1
    switch silentSeconds {
    case 2:
        if geteuid() == 0 { wakeSensor(usages: nil) } else { log("no data — try running as root (sudo)") }
    case 5, 10, 20:
        if geteuid() == 0 { wakeSensor(usages: nil) }
        sensor.open()
    case 30:
        log("sensor silent for 30 s, exiting (launchd restarts me)")
        exit(3)
    default:
        break
    }
}
RunLoop.main.add(heartbeat, forMode: .default)
log("started (pid \(getpid()), uid \(geteuid()))")
CFRunLoopRun()
