// Reads the undocumented motion sensor (IMU) built into Apple Silicon MacBooks.
// It appears as AppleSPUHIDDevice services on vendor usage page 0xFF00:
//   usage 3 = accelerometer (g), usage 9 = gyroscope (deg/s).
// Both send 22-byte reports at ~800 Hz; x/y/z are little-endian Int32 in Q16 fixed
// point at byte offsets 6, 10 and 14.
//
// On many machines the sensor is already streaming (WindowServer keeps a client
// open) and any user process can read it. Where it is asleep, only root can wake
// it — see wakeSensor() and the slapd helper.

import Foundation
import IOKit
import IOKit.hid
import simd

enum IMUUsage {
    static let accelerometer = 3
    static let gyroscope = 9
}

// MARK: - IOKit helpers

func intProperty(_ service: io_service_t, _ key: String) -> Int? {
    let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
    return (value as? NSNumber)?.intValue
}

func forEachService(_ className: String, _ body: (io_service_t) -> Void) {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS
    else { return }
    defer { IOObjectRelease(iterator) }
    while case let service = IOIteratorNext(iterator), service != 0 {
        body(service)
        IOObjectRelease(service)
    }
}

func isIMU(_ service: io_service_t, usage: Int) -> Bool {
    intProperty(service, "PrimaryUsagePage") == 0xFF00 && intProperty(service, "PrimaryUsage") == usage
}

/// Switches sensor reporting on for the given usages (nil = every SPU sensor).
/// Only has an effect when running as root.
@discardableResult
func wakeSensor(usages: Set<Int>?) -> Int {
    var touched = 0
    forEachService("AppleSPUHIDDriver") { service in
        if let usages, !usages.contains(where: { isIMU(service, usage: $0) }) { return }
        for (key, value) in [("SensorPropertyReportingState", 1),
                             ("SensorPropertyPowerState", 1),
                             ("ReportInterval", 1000)] {           // microseconds
            IORegistryEntrySetCFProperty(service, key as CFString, NSNumber(value: Int32(value)))
        }
        touched += 1
    }
    return touched
}

// MARK: - Slap detector (accelerometer)

/// High-passes the acceleration (removes gravity and slow tilting), then looks for
/// short impulses that stand out from the background noise. Each impulse is reported
/// once, with its peak magnitude in g. Deciding whether it was hard enough to count
/// as a slap is left to the caller.
final class SlapDetector {
    private var lowPass: SIMD3<Double>?
    private var lastTime = 0.0
    private(set) var noise = 0.004          // running mean of |high-passed accel| in g
    private var capturing = false
    private var captureEnd = 0.0
    private var peak = 0.0
    private var quietUntil = 0.0
    var maxSinceReset = 0.0

    static let highPassTau = 0.02           // s  (~8 Hz cut-off: tilting the laptop is ignored)
    static let noiseTau = 2.0               // s
    static let captureWindow = 0.04         // s  peak search after the trigger
    static let refractory = 0.15            // s  after an event
    static let absoluteFloor = 0.012        // g  never trigger below this
    static let warmUp = 0.5                 // s  ignore everything right after the sensor opens

    /// Forget filter state, e.g. after re-opening the sensor.
    func reset() {
        lowPass = nil
        capturing = false
    }

    func process(_ a: SIMD3<Double>, at t: Double) -> Double? {
        guard var lp = lowPass else {
            lowPass = a
            lastTime = t
            quietUntil = t + Self.warmUp
            return nil
        }
        let dt = min(max(t - lastTime, 0.0002), 0.05)
        lastTime = t
        lp += (a - lp) * (1 - exp(-dt / Self.highPassTau))
        lowPass = lp
        let d = a - lp
        let dyn = (d * d).sum().squareRoot()
        maxSinceReset = max(maxSinceReset, dyn)

        if capturing {
            peak = max(peak, dyn)
            if t >= captureEnd {
                capturing = false
                quietUntil = t + Self.refractory
                return peak
            }
            return nil
        }
        if t >= quietUntil && dyn > max(Self.absoluteFloor, noise * 6) {
            capturing = true
            captureEnd = t + Self.captureWindow
            peak = dyn
            return nil
        }
        if t >= quietUntil {
            noise += (dyn - noise) * (1 - exp(-dt / Self.noiseTau))
        }
        return nil
    }
}

// MARK: - Rotation detector (gyroscope)

struct RotationEvent {
    /// Net rotation in degrees when the event fired (wobbling back and forth cancels out).
    let angle: Double
    /// Fastest angular speed during the turn, deg/s.
    let peakSpeed: Double
}

/// Tracks how far the Mac has actually been turned and fires once the net rotation
/// exceeds `minAngle`.
///
/// The angular velocity is integrated into an orientation (quaternion), so handling
/// wobble that goes back and forth cancels out; only a real change of orientation
/// counts. A turn starts above `startSpeed` and ends after `stopHold` below
/// `stopSpeed`. Before the first event, short pauses (re-gripping) keep accumulating;
/// after an event, a brief pause (`rearmHold`) re-arms it so the next turn swears
/// again. Without a pause, it fires again only after another `rearmAngle` degrees.
final class RotationDetector {
    var minAngle = 45.0                     // deg, set by the app
    /// Helper mode: report the running net angle of the current turn every
    /// `progressStep` degrees instead (the app applies its own threshold).
    var progressStep: Double?
    /// Called when a turn ends: largest net angle reached, peak speed, duration — for calibration.
    var onTurnEnded: ((_ angle: Double, _ peakSpeed: Double, _ duration: Double) -> Void)?

    /// Latest bias-corrected angular velocity (deg/s) and its magnitude.
    private(set) var omega = SIMD3<Double>(repeating: 0)
    private(set) var speed = 0.0
    private(set) var isTurning = false
    /// Net rotation since the current turn started, deg.
    private(set) var turnAngle = 0.0
    /// When the last turn ended (uptime) and how far it went (deg).
    private(set) var lastTurnEnd: (at: Double, angle: Double) = (0, 0)
    var maxSpeedSinceReset = 0.0

    private var bias = SIMD3<Double>(repeating: 0)   // gyro zero offset (~0.3 deg/s at rest)
    private var lastTime = 0.0
    private var warmUntil = 0.0
    private var sinceStart = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)   // rotation since the turn began
    private var sinceArm = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)     // rotation since last (re)arm
    private var threshold = 0.0
    private var fired = false
    private var maxAngle = 0.0
    private var peak = 0.0                          // since the last (re)arm — for the event's force
    private var turnPeak = 0.0                      // whole turn — for the log
    private var calmFor = 0.0
    private var turnStart = 0.0

    static let startSpeed = 8.0             // deg/s (gyro noise at rest stays under ~1°/s)
    static let stopSpeed = 4.0              // deg/s
    static let stopHold = 0.5               // s below stopSpeed ends a turn
    static let rearmHold = 0.25             // s below stopSpeed after an event re-arms it
    static let rearmAngle = 180.0           // deg: continuous turning fires again after this much more
    static let biasTau = 3.0                // s
    static let biasGate = 3.0               // deg/s: only learn the bias when (nearly) still

    func reset() {
        lastTime = 0
        isTurning = false
    }

    /// Rotation angle of a quaternion in degrees, 0…180.
    static func degrees(_ q: simd_quatd) -> Double {
        let a = q.angle * 180 / .pi                       // 0…360
        return a > 180 ? 360 - a : a
    }

    /// One integration step: orientation change for angular velocity `w` (deg/s) over `dt`.
    static func step(_ w: SIMD3<Double>, _ dt: Double) -> simd_quatd {
        let speed = (w * w).sum().squareRoot()
        guard speed > 0 else { return simd_quatd(ix: 0, iy: 0, iz: 0, r: 1) }
        return simd_quatd(angle: speed * dt * .pi / 180, axis: w / speed)
    }

    func process(_ raw: SIMD3<Double>, at t: Double) -> RotationEvent? {
        guard lastTime > 0 else {
            lastTime = t
            warmUntil = t + SlapDetector.warmUp
            return nil
        }
        // Up to 0.2 s: if a few reports were lost, assume the turn went on at the same speed.
        let dt = min(max(t - lastTime, 0.0002), 0.2)
        lastTime = t
        let w = raw - bias
        omega = w
        speed = (w * w).sum().squareRoot()
        maxSpeedSinceReset = max(maxSpeedSinceReset, speed)
        guard t >= warmUntil else { return nil }

        if !isTurning {
            if speed < Self.biasGate {
                bias += (raw - bias) * (1 - exp(-dt / Self.biasTau))
            }
            guard speed > Self.startSpeed else { return nil }
            isTurning = true
            sinceStart = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
            sinceArm = sinceStart
            threshold = progressStep ?? minAngle
            fired = false
            maxAngle = 0
            peak = 0
            turnPeak = 0
            calmFor = 0
            turnStart = t
        }

        let step = Self.step(w, dt)
        sinceStart = simd_normalize(sinceStart * step)
        sinceArm = simd_normalize(sinceArm * step)
        turnAngle = Self.degrees(sinceStart)
        maxAngle = max(maxAngle, turnAngle)
        peak = max(peak, speed)
        turnPeak = max(turnPeak, speed)

        if speed < Self.stopSpeed {
            calmFor += dt
            if calmFor >= Self.stopHold {
                isTurning = false
                lastTurnEnd = (t, maxAngle)
                onTurnEnded?(maxAngle, turnPeak, t - turnStart - calmFor)
            } else if fired && progressStep == nil && calmFor >= Self.rearmHold {
                fired = false                                   // paused after swearing: next turn counts anew
                sinceArm = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
                threshold = minAngle
                peak = 0
            }
            return nil
        }
        calmFor = 0

        if let step = progressStep {
            guard turnAngle >= threshold else { return nil }
            threshold += step
            return RotationEvent(angle: turnAngle, peakSpeed: peak)
        }
        let armedAngle = Self.degrees(sinceArm)
        guard armedAngle >= threshold else { return nil }
        fired = true
        sinceArm = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        threshold = max(Self.rearmAngle, minAngle)
        return RotationEvent(angle: armedAngle, peakSpeed: peak)
    }
}

// MARK: - Devices

/// One IMU device (accelerometer or gyroscope) delivering x/y/z samples.
final class IMUDevice {
    let usage: Int
    /// Called on the main run loop with the sample (g or deg/s) and uptime in seconds.
    var onSample: ((SIMD3<Double>, Double) -> Void)?
    private(set) var lastReportUptime = 0.0
    private var reportCount = 0
    private var devices: [IOHIDDevice] = []           // must stay referenced or the device closes
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)

    init(usage: Int) { self.usage = usage }

    var isPresent: Bool {
        var found = false
        forEachService("AppleSPUHIDDevice") { if isIMU($0, usage: usage) { found = true } }
        return found
    }

    var isLive: Bool { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 - lastReportUptime < 1.5 }

    /// Opens (or re-opens) the device. Returns the IOKit error if it fails.
    @discardableResult
    func open() -> IOReturn {
        close()
        var result = kIOReturnNotFound
        let context = Unmanaged.passUnretained(self).toOpaque()
        forEachService("AppleSPUHIDDevice") { service in
            guard isIMU(service, usage: usage),
                  let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { return }
            result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            guard result == kIOReturnSuccess else { return }
            IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, buffer, 4096, imuReportCallback, context)
            // Common modes: keep receiving while a menu is open (the run loop is in event-tracking mode then).
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            devices.append(device)
        }
        return result
    }

    func close() {
        for device in devices {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        devices.removeAll()
    }

    /// Seconds per mach absolute time tick (report timestamps use that clock, like uptime).
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()

    /// Number of reports since the previous call (call once per second for Hz).
    func takeReportCount() -> Int {
        defer { reportCount = 0 }
        return reportCount
    }

    /// `timestamp`: when the sensor took the sample (mach absolute time). Using it rather
    /// than the arrival time keeps the integration right when reports arrive in bursts.
    fileprivate func handle(_ report: UnsafeMutablePointer<UInt8>, length: Int, timestamp: UInt64) {
        guard length >= 18 else { return }
        func axis(_ offset: Int) -> Double {
            Double(Int32(littleEndian: UnsafeRawPointer(report + offset).loadUnaligned(as: Int32.self))) / 65536.0
        }
        reportCount += 1
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        lastReportUptime = now
        var t = Double(timestamp) * Self.secondsPerTick
        if timestamp == 0 || t > now + 0.1 || t < now - 10 { t = now }       // missing or implausible stamp
        onSample?(SIMD3(axis(6), axis(10), axis(14)), t)
    }
}

private let imuReportCallback: IOHIDReportWithTimeStampCallback = { context, _, _, _, _, report, length, timestamp in
    guard let context else { return }
    Unmanaged<IMUDevice>.fromOpaque(context).takeUnretainedValue().handle(report, length: length, timestamp: timestamp)
}

/// Accelerometer + gyroscope with slap and rotation detection wired up.
///
/// Grabbing and turning the Mac jolts the accelerometer as hard as a real slap
/// (0.7 g seen on an M4 MacBook Pro), so every bump is held for `slapConfirmDelay`
/// while the gyroscope decides whether the Mac was being handled rather than slapped:
/// - its orientation changed by `rockedAngle`° or more around the bump (a slap rocks
///   it back and forth — measured 0.1–2.7° of wobble — and ends where it started;
///   grabbing it to turn it does not), or
/// - it was in the middle of a turn that had already rotated it `turningAngle`° or more
///   (slaps rock back and forth, so they barely change the orientation), or
/// - a turn of `settleAngle`° or more ended less than `settleTime` ago (putting it down).
final class MotionSensor {
    /// Peak (g) of every confirmed bump and how far (deg) the Mac rotated around it.
    /// The caller decides what counts as a slap.
    var onHit: ((_ peak: Double, _ rotation: Double) -> Void)?
    /// A bump discarded because the Mac was being handled at the time.
    var onMovedBump: ((_ peak: Double, _ reason: String) -> Void)?
    /// A turn of at least `rotationDetector.minAngle` degrees.
    var onTurn: ((RotationEvent) -> Void)?

    let accelerometer = IMUDevice(usage: IMUUsage.accelerometer)
    let gyroscope = IMUDevice(usage: IMUUsage.gyroscope)
    let slapDetector = SlapDetector()
    let rotationDetector = RotationDetector()

    static let slapConfirmDelay = 0.15      // s
    static let rockedAngle = 4.0            // deg
    static let turningAngle = 8.0           // deg
    static let settleAngle = 20.0           // deg
    static let settleTime = 0.8             // s
    private var pendingHit: (peak: Double, at: Double)?
    private var gyroHistory: [(t: Double, omega: SIMD3<Double>)] = []
    /// Tests feed samples without real devices; they set this to use the gyro anyway.
    var assumeGyroLive = false

    init() {
        accelerometer.onSample = { [unowned self] a, t in
            if let peak = slapDetector.process(a, at: t) {
                if gyroscope.isLive || assumeGyroLive {
                    pendingHit = (peak, t)
                } else {
                    onHit?(peak, 0)                     // no gyro: cannot tell, assume a slap
                }
            }
            if let pending = pendingHit, t - pending.at > 0.4 {   // gyro stalled meanwhile
                pendingHit = nil
                onHit?(pending.peak, 0)
            }
        }
        gyroscope.onSample = { [unowned self] w, t in
            let event = rotationDetector.process(w, at: t)
            gyroHistory.append((t, rotationDetector.omega))
            if gyroHistory.count > 1000 { gyroHistory.removeFirst(gyroHistory.count - 500) }
            if let pending = pendingHit, t >= pending.at + Self.slapConfirmDelay {
                pendingHit = nil
                let rocked = rotationAngle(from: pending.at - 0.1, to: t)
                let r = rotationDetector
                if rocked >= Self.rockedAngle {
                    onMovedBump?(pending.peak, String(format: "orientation changed %.1f°", rocked))
                } else if r.isTurning && r.turnAngle >= Self.turningAngle {
                    onMovedBump?(pending.peak, String(format: "while turning, %.0f° so far", r.turnAngle))
                } else if t - r.lastTurnEnd.at < Self.settleTime && r.lastTurnEnd.angle >= Self.settleAngle {
                    onMovedBump?(pending.peak, String(format: "set down after a %.0f° turn", r.lastTurnEnd.angle))
                } else {
                    onHit?(pending.peak, rocked)
                }
            }
            if let event { onTurn?(event) }
        }
    }

    /// Net change of orientation (deg) between two uptimes, from the recent gyro history.
    private func rotationAngle(from start: Double, to end: Double) -> Double {
        var q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var previous: Double?
        for sample in gyroHistory where sample.t >= start && sample.t <= end {
            if let previous { q = q * RotationDetector.step(sample.omega, min(sample.t - previous, 0.05)) }
            previous = sample.t
        }
        return RotationDetector.degrees(q)
    }

    /// Opens (or re-opens) both devices; returns the accelerometer's result.
    @discardableResult
    func open() -> IOReturn {
        slapDetector.reset()
        rotationDetector.reset()
        pendingHit = nil
        gyroHistory.removeAll()
        gyroscope.open()
        return accelerometer.open()
    }
}
