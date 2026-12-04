import Foundation
import CoreFoundation

// MultitouchSupport (private framework): detects actual finger contact for instant braking.
// Only the finger COUNT argument is read, never the per-finger structs, so a change to the private
// Finger layout can't break it. It also drives the Taptic Engine of Force Touch trackpads for the
// optional haptic detents; those symbols are looked up separately and fail open, so a Mac without
// them still coasts.

/// int callback(MTDeviceRef device, Finger *data, int nFingers, double timestamp, int frame)
typealias MTContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32

/// Runs on the multitouch frame thread; keep it tiny.
private let contactCallback: MTContactCallback = { _, _, fingers, _, _ in
    Engine.shared.contactFrame(fingers: Int(fingers))
    return 0
}

final class Multitouch {
    private typealias CreateList = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias Register = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
    private typealias Start = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias Stop = @convention(c) (UnsafeMutableRawPointer) -> Void
    private typealias FamilyID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetDeviceID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias ActuatorCreate = @convention(c) (UInt64) -> UnsafeMutableRawPointer?
    private typealias ActuatorOpen = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias ActuatorClose = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
    private typealias ActuationActuate = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int32, Float, Int32) -> Int32

    private var createList: CreateList?
    private var register: Register?
    private var start: Start?
    private var stop: Stop?
    private var familyID: FamilyID?
    private var getDeviceID: GetDeviceID?
    private var actuatorCreate: ActuatorCreate?
    private var actuatorOpen: ActuatorOpen?
    private var actuatorClose: ActuatorClose?
    private var actuationCreate: ActuationCreate?
    private var actuationActuate: ActuationActuate?
    private var devices: [UnsafeMutableRawPointer] = []   // touched only on the main thread
    private let hapticLock = NSLock()                     // guards the haptic devices and the throttles
    // The Taptic Engine is held open ONLY while detents are playing, and closed after a short quiet
    // spell. Held open for good, it made a Force Touch trackpad tick unevenly on its own (high,
    // grindy clicks) whenever the pointer or a page moved, even with haptics switched off; Coast 2.0
    // never opened it and never ticked, and closing it when idle made the ticks stop.
    private var hapticDeviceIDs: [UInt64] = []           // trackpads with a Taptic Engine
    private var actuators: [UnsafeMutableRawPointer] = [] // open handles while detents play, else empty
    private var closeScheduled = false                    // hapticQueue only
    private var lastTick = 0.0, lastPreview = 0.0
    // Detents fire off the caller's thread (the glide is real-time and must never wait on the
    // actuator). Each waveform is built once and reused: MTActuation is a CF object that can be
    // actuated any number of times. Touched only on hapticQueue.
    private let hapticQueue = DispatchQueue(label: "Coast haptics", qos: .userInteractive)
    private var waveforms: [Int: UnsafeMutableRawPointer] = [:]
    private var lastFire = 0.0, lastFireEnd = 0.0   // when the last push started and ends (hapticQueue only)
    /// Contact detection came up at launch (at least one trackpad).
    private(set) var active = false

    /// Loads the framework and starts every trackpad. False if it's unavailable.
    func open() -> Bool {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
              let c = dlsym(h, "MTDeviceCreateList"), let r = dlsym(h, "MTRegisterContactFrameCallback"),
              let s = dlsym(h, "MTDeviceStart"), let t = dlsym(h, "MTDeviceStop") else { return false }
        createList = unsafeBitCast(c, to: CreateList.self)
        register = unsafeBitCast(r, to: Register.self)
        start = unsafeBitCast(s, to: Start.self)
        stop = unsafeBitCast(t, to: Stop.self)
        familyID = dlsym(h, "MTDeviceGetFamilyID").map { unsafeBitCast($0, to: FamilyID.self) }
        getDeviceID = dlsym(h, "MTDeviceGetDeviceID").map { unsafeBitCast($0, to: GetDeviceID.self) }
        actuatorCreate = dlsym(h, "MTActuatorCreateFromDeviceID").map { unsafeBitCast($0, to: ActuatorCreate.self) }
        actuatorOpen = dlsym(h, "MTActuatorOpen").map { unsafeBitCast($0, to: ActuatorOpen.self) }
        actuatorClose = dlsym(h, "MTActuatorClose").map { unsafeBitCast($0, to: ActuatorClose.self) }
        actuationCreate = dlsym(h, "MTActuationCreateFromDictionary").map { unsafeBitCast($0, to: ActuationCreate.self) }
        actuationActuate = dlsym(h, "MTActuationActuate").map { unsafeBitCast($0, to: ActuationActuate.self) }
        devices = openDevices()
        active = !devices.isEmpty
        log("multitouch: \(devices.count) trackpad(s), \(actuatorCount) with haptics")
        return active
    }

    /// Rebuilds contact detection after it stops delivering frames (notably across a long lid-closed
    /// sleep). Stopping and re-starting the SAME handles is not enough: after a deep sleep they are dead
    /// and deliver nothing, so they are dropped and a brand-new device list is created.
    func restart() {
        guard active, let stop else { return }
        for d in devices { stop(d) }   // a no-op if the handle is already dead
        devices = []
        hapticLock.withLock { closeActuators() }
        usleep(50_000)
        devices = openDevices()
        log("rebuilt multitouch -> \(devices.count) device(s)")
    }

    /// Creates, registers and starts a FRESH set of devices. Magic Mice are skipped: only trackpads feed
    /// contact detection, which is what keeps the coast effect trackpad-only. The list is deliberately
    /// never released (as before), so no device object it owns can be freed under the framework.
    private func openDevices() -> [UnsafeMutableRawPointer] {
        guard let createList, let register, let start, let raw = createList() else { return [] }
        let list = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue()
        var out: [UnsafeMutableRawPointer] = [], hapticIDs: [UInt64] = []
        // A trackpad already known to have haptics keeps them if the probe below fails: a detent
        // playing at that moment (after a wake, say) can hold the actuator and make the probe miss.
        let known = hapticLock.withLock { hapticDeviceIDs }
        for i in 0..<CFArrayGetCount(list) {
            guard let item = CFArrayGetValueAtIndex(list, i) else { continue }
            let device = UnsafeMutableRawPointer(mutating: item)
            if isMagicMouse(device) { log("skipping Magic Mouse multitouch device"); continue }
            register(device, contactCallback)
            start(device, 0)
            out.append(device)
            // Does it have a Taptic Engine (Force Touch trackpads)? Checked by opening it once and
            // closing it straight away; it's opened again only while detents play.
            var id: UInt64 = 0
            if let getDeviceID, getDeviceID(device, &id) == 0 {
                if let act = openActuator(id) {
                    actuatorClose?(act).discard()
                    Unmanaged<AnyObject>.fromOpaque(act).release()
                    hapticIDs.append(id)
                } else if known.contains(id) {
                    hapticIDs.append(id)
                }
            }
        }
        hapticLock.withLock { hapticDeviceIDs = hapticIDs }
        return out
    }

    /// Family IDs are private-API folklore (112 confirmed for the Magic Mouse), so this fails OPEN: if
    /// the family can't be read the device counts as a trackpad, rather than silently disabling
    /// coasting on some future trackpad.
    private func isMagicMouse(_ device: UnsafeMutableRawPointer) -> Bool {
        guard let familyID else { return false }
        var family: Int32 = -1
        return familyID(device, &family) == 0 && Tune.mtMouseFamilies.contains(family)
    }

    // MARK: Haptics

    /// Trackpads that can play haptic detents.
    var actuatorCount: Int { hapticLock.withLock { hapticDeviceIDs.count } }

    /// A created and opened actuator for a trackpad, or nil. The caller owns it (close, then release).
    private func openActuator(_ id: UInt64) -> UnsafeMutableRawPointer? {
        guard let actuatorCreate, let actuatorOpen, let act = actuatorCreate(id) else { return nil }
        if actuatorOpen(act) == 0 { return act }
        Unmanaged<AnyObject>.fromOpaque(act).release()
        return nil
    }

    /// Closes and releases every open actuator. Caller holds hapticLock.
    private func closeActuators() {
        for a in actuators {
            actuatorClose?(a).discard()
            Unmanaged<AnyObject>.fromOpaque(a).release()
        }
        if !actuators.isEmpty { log("haptics: closed the Taptic Engine") }
        actuators = []
    }

    /// Opens the actuators if they're closed, and schedules them to close once detents stop.
    /// Runs on hapticQueue.
    private func holdActuatorsOpen() {
        hapticLock.withLock {
            if actuators.isEmpty {
                actuators = hapticDeviceIDs.compactMap(openActuator)
                if !actuators.isEmpty { log("haptics: opened the Taptic Engine") }
            }
        }
        guard !closeScheduled else { return }
        closeScheduled = true
        hapticQueue.asyncAfter(deadline: .now() + Tune.hapticIdleClose) { self.closeIfIdle() }
    }

    /// Runs on hapticQueue.
    private func closeIfIdle() {
        let idle = Clock.now() - lastFireEnd
        if idle < Tune.hapticIdleClose {
            hapticQueue.asyncAfter(deadline: .now() + (Tune.hapticIdleClose - idle)) { self.closeIfIdle() }
            return
        }
        closeScheduled = false
        hapticLock.withLock { closeActuators() }
    }

    /// One detent. In push style every detent of a kind plays at the same level, set by the strength
    /// slider: scaling by speed made some land harder than their neighbors, because the speed of a
    /// single event is noisy. (Speed still sets the spacing, through the detent curve.) Tone style
    /// follows the fork and rises with speed. Callers hold detents to the minimum gap, so fast motion
    /// gives an even beat. Cheap and non-blocking: safe to call from the glide's real-time thread and
    /// the event tap.
    func tick(speedPxPerSec: Double, gain: Float = 1) {
        // Only a hand-off here: the glide calls this from its real-time thread, so the settings reads
        // and the spacing check happen on the haptics queue instead.
        hapticQueue.async { self.detent(gain: gain, speed: speedPxPerSec) }
    }

    /// Runs on hapticQueue.
    private func detent(gain: Float, speed: Double) {
        let s = Settings.shared
        guard s.haptics else { return }
        let style = s.hapticStyle
        let gap = s.hapticGap - 0.003   // sources already hold detents to the gap; this is timing slack
        let now = Clock.now()
        let due: Bool = hapticLock.withLock {
            guard now - lastTick >= gap else { return false }
            lastTick = now
            return true
        }
        guard due else { return }
        switch style {
        case .push:
            fire(.detent, level: Double(gain) * s.hapticStrength)
        case .tone:
            // The fork's recipe: pitch and strength both rise with speed.
            let norm = min(max(speed / Tune.hapticFullSpeed, 0), 1)
            fire(.tone(hz: 155 + norm * 95), level: (0.28 + norm * 0.52) * Double(gain) * s.hapticStrength)
        }
    }

    /// A finger caught a gliding cursor or an inertial scroll: a bigger, rounder push, weighted by the
    /// speed it stopped and scaled by its own Catch strength slider (not the detents' strength). It lands
    /// a moment after contact, as a spinning ball pushes back once it's caught.
    func brakeThud(speedPxPerSec: Double) {
        guard Settings.shared.haptics, Settings.shared.hapticThud else { return }
        let norm = min(max(speedPxPerSec / 3000, 0), 1)
        guard norm > 0.06 else { log("thud skipped: caught \(Int(speedPxPerSec)) px/s, too slow"); return }
        let level = (0.50 + norm * 0.50) * Settings.shared.catchStrength
        let s = Waveform.thud.shape(tone: Settings.shared.hapticTone, level: level)
        log(String(format: "thud: caught %d px/s -> push %.2f over %.1f ms", Int(speedPxPerSec), s.amplitude, s.durationMS))
        play(.thud, level: Float(level), after: Tune.hapticThudDelay)
    }

    /// A glide ran into the edge of the screen and stopped there: a thud like a ball rolling into a
    /// wall, weighted by how fast it hit and scaled by the Bump strength slider. Safe to call from the
    /// glide's real-time thread: everything else happens on the haptics queue.
    func edgeBump(speedPxPerSec: Double) {
        hapticQueue.async {
            let s = Settings.shared
            guard s.haptics, s.hapticEdge else { return }
            let norm = min(max(speedPxPerSec / 3000, 0), 1)
            guard norm > 0.08 else { return }   // a slow drift onto the edge just stops
            let level = (0.45 + norm * 0.55) * s.catchStrength
            log(String(format: "edge bump: hit at %d px/s, level %.2f", Int(speedPxPerSec), level))
            self.fire(.thud, level: level)
        }
    }

    /// A sample thud, as if catching a brisk glide, played while the Catch strength slider moves.
    func previewThud() {
        guard Settings.shared.haptics, previewDue(after: 0.12) else { return }
        play(.thud, level: Float(0.8 * Settings.shared.catchStrength))
    }

    /// A single sample detent, played while a haptics slider moves.
    func preview() {
        guard Settings.shared.haptics, previewDue(after: 0.045) else { return }
        let strength = Settings.shared.hapticStrength
        switch Settings.shared.hapticStyle {
        case .push: play(.detent, level: Float(strength))
        case .tone: play(.tone(hz: 205), level: Float(0.55 * strength))
        }
    }

    /// Three detents of a slowing glide, spaced by the selected curve.
    func previewCurve() {
        guard Settings.shared.haptics, previewDue(after: 0.12) else { return }
        let curve = Settings.shared.hapticCurve, step = Settings.shared.hapticStepPx
        let strength = Settings.shared.hapticStrength
        var delay = 0.0
        for (i, speed) in [3200.0, 1500.0, 450.0].enumerated() {
            if i > 0 { delay += min(max(curve.effectiveStep(step, speedPxPerSec: speed) / speed * 2.2, 0.025), 0.14) }
            switch Settings.shared.hapticStyle {
            case .push:
                play(.detent, level: Float(strength), after: delay)
            case .tone:
                let norm = min(max(speed / Tune.hapticFullSpeed, 0), 1)
                play(.tone(hz: 155 + norm * 95), level: Float((0.32 + norm * 0.50) * strength), after: delay)
            }
        }
    }

    private func previewDue(after gap: Double) -> Bool {
        let now = Clock.now()
        return hapticLock.withLock {
            guard now - lastPreview >= gap else { return false }
            lastPreview = now
            return true
        }
    }

    /// The waveforms. The detent and thud are a smooth Gaussian push of the glass with no tones: the
    /// push is what a finger feels as a physical notch, where tones read as buzz and are audible.
    /// (Apple's own clicks are built the same way, at 16-48; a detent is about a tenth of one.) The
    /// tone detent is the coast-haptics fork's original click, for those who prefer it.
    private enum Waveform {
        case detent, thud
        case tone(hz: Double)

        /// Shape at a Tone setting and level. A shorter push is raised by sqrt(6 ms / length), so
        /// Tone changes the feel, not the strength. The level (strength slider x the kind's gain)
        /// scales the waveform's own amplitudes: MTActuationActuate's level argument doesn't reliably
        /// scale a Gaussian push. Tone, level and pitch are rounded, so the cache stays small.
        func shape(tone: Double, level: Double)
            -> (key: Int, amplitude: Double, durationMS: Double, tones: [(hz: Double, amp: Double)]) {
            let toneStep = Int((min(max(tone, 0), 1) * 20).rounded())
            let levelStep = Int((min(max(level, 0), Tune.hapticMaxLevel) * 20).rounded())
            let lvl = Double(levelStep) / 20
            switch self {
            case .detent:
                let ms = Settings.hapticPushMS(tone: Double(toneStep) / 20)
                return (toneStep * 100 + levelStep, Tune.hapticDetentAmplitude * (6 / ms).squareRoot() * lvl, ms, [])
            case .thud:
                return (100_000 + levelStep, Tune.hapticThudAmplitude * lvl, Tune.hapticThudMS, [])
            case .tone(let hz):
                // A base tone plus a 2.4x overtone, pitch rounded to 5 Hz; never louder than full level.
                let q = Int((hz / 5).rounded()), f = Double(q) * 5, t = min(lvl, 1)
                return (200_000 + q * 100 + levelStep, 0, Tune.hapticToneMS,
                        t > 0 ? [(f, 0.72 * t), (f * 2.4, 0.28 * t)] : [])
            }
        }

        var isThud: Bool { if case .thud = self { return true } else { return false } }
        var name: String {
            switch self {
            case .detent: return "detent"
            case .thud: return "thud"
            case .tone: return "tone detent"
            }
        }
    }

    private func play(_ w: Waveform, level: Float, after delay: Double = 0) {
        guard level > 0 else { return }
        if delay > 0 {
            hapticQueue.asyncAfter(deadline: .now() + delay) { self.fire(w, level: Double(level)) }
        } else {
            hapticQueue.async { self.fire(w, level: Double(level)) }
        }
    }

    /// Plays a waveform on every trackpad's actuator. Runs on hapticQueue.
    ///
    /// Spacing is checked again HERE, when the push really starts: tick() spaces detents when they are
    /// requested, but a briefly delayed queue can still run two back to back, and a push that cuts into
    /// the one before it makes the glass tick audibly. So a detent too close to the last push is
    /// dropped, and a thud waits for the push in progress to finish.
    private func fire(_ w: Waveform, level: Double) {
        guard let actuationCreate, let actuationActuate else { return }
        let s = w.shape(tone: Settings.shared.hapticTone, level: level)
        guard s.amplitude > 0 || !s.tones.isEmpty else { return }
        var now = Clock.now()
        let since = now - lastFire
        if w.isThud {
            if now < lastFireEnd {
                mach_wait_until(UInt64(lastFireEnd / Clock.machToSec))
                now = Clock.now()
            }
        } else {
            let gap = max(Tune.hapticMinInterval, 2 * s.durationMS / 1000) - 0.003   // a little timing slack
            if since < gap {
                log(String(format: "haptic: dropped detent %.1f ms after the last push", since * 1000))
                return
            }
        }
        holdActuatorsOpen()
        lastFire = now
        lastFireEnd = now + s.durationMS / 1000
        if debugLogging {
            log(String(format: "haptic: %@ push %.2f, %d tone(s), over %.1f ms, %.1f ms after the last",
                       w.name, s.amplitude, s.tones.count, s.durationMS, since * 1000))
        }
        var waveform = waveforms[s.key]
        if waveform == nil {
            let shape: [String: Any] = [
                "BaseWaveform": ["Type": "Gaussian", "Amplitude": s.amplitude, "DurationMS": s.durationMS],
                "Tones": s.tones.map {
                    ["Type": "Sine", "Amplitude": $0.amp, "DurationMS": s.durationMS, "DelayMS": 0.0,
                     "FrequencykHz": $0.hz / 1000] as [String: Any]
                },
            ]
            waveform = actuationCreate(shape as CFDictionary, 0)
            waveforms[s.key] = waveform
        }
        guard let waveform else { return }
        hapticLock.withLock {
            for a in actuators { _ = actuationActuate(waveform, a, 0, 1, 0) }
        }
    }
}

private extension Int32 {
    /// Ignores a status code the caller can do nothing about.
    func discard() {}
}
