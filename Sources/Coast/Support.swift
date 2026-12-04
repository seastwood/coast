import Foundation
import Darwin

// MARK: - Fixed tunables

enum Tune {
    static let historyLen = 10          // recent samples kept for the velocity estimate
    static let velocityWindow = 0.05    // estimate release velocity from motion in this final window (s)
    static let staleSample = 0.08       // if the last motion is older than this at lift, don't fling
    static let launchPoll = 0.010       // launcher wakeup cadence while the pad is in use
    static let idlePoll = 0.25          // launcher wakeup cadence once the pad has gone idle
    static let padActive = 0.5          // "pad in use" = a real move event within this window
    static let minSpeed = 2.0           // px/frame below which the coast ends
    static let frameDT = 1.0 / 120.0    // animation tick rate
    static let coarseWait = 0.002       // the last part of each frame wait is a precise mach_wait_until:
                                        // a condvar wait alone overshoots by 1-3 ms under load, and in
                                        // captured mode tick-timing wobble IS remote cursor jitter
    static let tapHealth = 2.0          // how often to confirm the event tap is still enabled
    static let maxLaunchSpeed = 700.0   // px/frame ceiling; faster than any human flick -> a glitch
    static let mtStale = 0.25           // no multitouch frame within this while the pad is in use ->
                                        // contact detection has gone silent (typically after sleep)
    static let rtComputation = 0.0015   // real-time coast thread: CPU it may use each frame ...
    static let rtConstraint = 0.004     // ... and the window it must get that CPU within
    static let mtMouseFamilies: Set<Int32> = [112, 113]  // MTDeviceGetFamilyID values for Magic Mice
    static let mtSilentRebuild = 30.0   // min gap between rebuilds triggered by frame silence alone:
                                        // ordinary MOUSE movement mimics the dead-MT signature
    static let captureMinDelta = 1.0    // px/frame: delta motion below this never reads as "captured"
    static let capturePosRatio = 0.25   // captured = on-screen motion under this fraction of the delta motion
    static let syntheticTag: Int64 = 0x7242B411  // stamped on our own posted moves so the tap ignores them
    // Haptics (optional, off by default; Force Touch trackpads only)
    static let hapticStepPx = 180.0         // default glide distance between detent clicks
    static let hapticDragStep = 1.33        // under the finger, detents are this much farther apart ...
    static let hapticDragGain: Float = 0.45 // ... and this much softer
    static let hapticScrollStep = 0.75      // scroll detents sit this much closer than glide detents
    static let hapticToneMS = 3.8           // tone-style detent length (the coast-haptics original)
    static let hapticIdleClose = 1.5        // close the Taptic Engine after this long without detents (s)
    static let hapticMinInterval = 0.025    // never two detents closer than this (s), nor closer than twice the
                                            // push's own length: back-to-back pushes blur into a grinding buzz
    static let hapticHoldMargin = 1.12      // sources hold a due detent until this x the gap has passed, so fast
                                            // motion settles into an even beat instead of uneven dropped clicks
    static let hapticDetentAmplitude = 3.0  // detent push: Gaussian amplitude (a Force Touch click is ~20) at 6 ms;
                                            // the Tone slider sets the length, 16 ms (Soft) to 6 ms (Crisp)
    static let hapticMaxLevel = 2.0         // strength x gain is capped here (Strong is 1.35)
    static let hapticThudAmplitude = 24.0   // catch thud: its own push, apart from Tone: amplitude at Catch
                                            // strength 1 on a fast catch (max 2 gives 48, a firm Force Touch click) ...
    static let hapticThudMS = 8.0           // ... over 8 ms (a long, soft push gets lost) ...
    static let hapticThudDelay = 0.035      // ... played this long after the finger lands (s): at the very
                                            // instant of contact the landing itself masks it
    static let hapticFullSpeed = 3500.0     // px/s at which the detent curves reach their widest spacing
    static let hapticScrollPause = 0.12     // a scroll gap this long starts a fresh detent count (s)
    static let hapticCatchWindow = 0.06     // an inertial scroll event this recent can be caught (s)
}

let appName = "Coast"
let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"

// MARK: - Clocks

enum Clock {
    /// Seconds per mach_absolute_time tick.
    static let machToSec: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb.denom == 0 ? 1e-9 : Double(tb.numer) / Double(tb.denom) * 1e-9
    }()
    /// Monotonic seconds. Like Python's time.monotonic on macOS it stands still during sleep,
    /// which is what the sleep/wake detection relies on.
    static func now() -> Double { Double(mach_absolute_time()) * machToSec }
    /// Wall-clock seconds; keeps running through sleep.
    static func wall() -> Double { Date().timeIntervalSince1970 }
}

// MARK: - Debug log

let debugLogging = ProcessInfo.processInfo.environment["COAST_DEBUG"].map { !$0.isEmpty } ?? false
private let logPath = NSHomeDirectory() + "/.coast.log"
private let logLock = NSLock()
private let logTimeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

/// Appends a line to ~/.coast.log when COAST_DEBUG=1; a no-op otherwise. Lets us diagnose
/// post-sleep misbehaviour in the field without attaching a terminal.
func log(_ message: @autoclosure () -> String) {
    guard debugLogging else { return }
    logLock.lock(); defer { logLock.unlock() }
    let line = "\(logTimeFormat.string(from: Date())) \(message())\n"
    if let h = FileHandle(forWritingAtPath: logPath) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile()
    } else {
        FileManager.default.createFile(atPath: logPath, contents: Data(line.utf8))
    }
}

// MARK: - Signal (a threading.Event)

/// A settable flag threads can wait on with a timeout.
final class Signal {
    private let cond = NSCondition()
    private var flag = false

    func set() { cond.lock(); flag = true; cond.broadcast(); cond.unlock() }
    func clear() { cond.lock(); flag = false; cond.unlock() }
    var isSet: Bool { cond.lock(); defer { cond.unlock() }; return flag }

    /// Waits up to `timeout` seconds; true if the flag is set.
    @discardableResult func wait(_ timeout: Double) -> Bool {
        cond.lock(); defer { cond.unlock() }
        let until = Date(timeIntervalSinceNow: max(timeout, 0))
        while !flag { if !cond.wait(until: until) { break } }
        return flag
    }
}

// MARK: - Detent curve

/// How the distance between haptic detents responds to glide or scroll speed.
enum DetentCurve: String, CaseIterable {
    case linear = "linear"
    case momentum = "momentum"
    case fineTail = "fine_tail"

    var title: String {
        switch self {
        case .linear:   return "Linear (Crisp)"
        case .momentum: return "Momentum (Weighted)"
        case .fineTail: return "Fine Tail (Progressive)"
        }
    }

    /// Detent spacing in px for the current speed (px/s).
    func effectiveStep(_ baseStep: Double, speedPxPerSec: Double) -> Double {
        let norm = min(max(speedPxPerSec / Tune.hapticFullSpeed, 0), 1)
        switch self {
        case .linear:   return baseStep                                  // the same spacing at any speed
        case .momentum: return baseStep * (1 + norm * 1.15)              // wide when fast, tightening as it slows
        case .fineTail: return baseStep * (0.65 + norm * norm * 1.65)    // smooth when fast, dense right before it stops
        }
    }
}

// MARK: - Click style

/// What each detent is made of.
enum DetentStyle: String, CaseIterable {
    /// A smooth push of the glass (Coast's own): felt as a notch, silent.
    case push = "push"
    /// The coast-haptics fork's original click: a short tone whose pitch and strength rise with speed.
    case tone = "tone"

    var title: String {
        switch self {
        case .push: return "Push (smooth)"
        case .tone: return "Tone (coast-haptics original)"
        }
    }
}

// MARK: - Haptic feel presets

/// Starting points for people who don't know what they want yet. Each sets strength, tone, density
/// and curve together; any slider moved afterwards makes the setup custom.
enum HapticPreset: String, CaseIterable {
    case rollingBall, balanced, notchedWheel, subtle, classic

    var title: String {
        switch self {
        case .rollingBall:  return "Rolling Ball"
        case .balanced:     return "Balanced"
        case .notchedWheel: return "Notched Wheel"
        case .subtle:       return "Subtle"
        case .classic:      return "Classic (coast-haptics)"
        }
    }

    /// click style, strength (multiplier), tone (0...1; push style only), detent spacing (px), curve
    var values: (style: DetentStyle, strength: Double, tone: Double, stepPx: Double, curve: DetentCurve) {
        switch self {
        case .rollingBall:  return (.push, 0.60, 0.25, 40, .linear)     // faint, round, closely spaced: ball texture
        case .balanced:     return (.push, 1.00, 1.00, Tune.hapticStepPx, .momentum)  // the defaults
        case .notchedWheel: return (.push, 1.15, 1.00, 180, .linear)    // firm, crisp, evenly spaced notches
        case .subtle:       return (.push, 0.35, 0.50, 90, .fineTail)   // barely there, gathering as it stops
        case .classic:      return (.tone, 1.00, 1.00, 180, .momentum)  // the fork's own defaults
        }
    }

    /// The preset the current settings match, if any. Tone only matters in push style.
    static func matching(_ s: Settings) -> HapticPreset? {
        allCases.first { p in
            let v = p.values
            return s.hapticStyle == v.style && abs(s.hapticStrength - v.strength) < 0.02
                && (v.style == .tone || abs(s.hapticTone - v.tone) < 0.02)
                && abs(s.hapticStepPx - v.stepPx) < 2 && s.hapticCurve == v.curve
        }
    }
}

// MARK: - Settings

/// User-editable settings, changed from the menu bar and persisted to ~/.coast.json.
final class Settings {
    static let shared = Settings()
    /// False in the engine process: only the menu bar app writes the file.
    var persist = true

    // The menu's sliders run 0...1 on a log scale, so equal slider steps feel like equal changes.
    // Glide: the coast's length scales with 1 / (1 - friction), from 5 (friction 0.80) to 50 (0.98).
    // The old presets sit at about 30% (Short, 0.90), 46% (Medium, 0.93) and 76% (Long, 0.965).
    static func friction(slider t: Double) -> Double { 1 - 1 / (5 * pow(10, t)) }
    static func slider(friction f: Double) -> Double { min(max(log10(1 / (1 - min(f, 0.999)) / 5), 0), 1) }
    // Flick sensitivity: the slowest flick that launches, from 20 px/frame (Low) to 2 (High).
    // The old presets sit at about 15% (Low, 14), 40% (Medium, 8) and 70% (High, 4).
    static func minLaunchSpeed(slider t: Double) -> Double { 20 * pow(0.1, t) }
    static func slider(minLaunchSpeed s: Double) -> Double { min(max(log10(max(s, 0.01) / 20) / -1, 0), 1) }
    // Haptic strength: a 0.15 (Light) to 1.35 (Strong) multiplier.
    static func hapticStrength(slider t: Double) -> Double { 0.15 + 1.20 * min(max(t, 0), 1) }
    static func slider(hapticStrength s: Double) -> Double { min(max((s - 0.15) / 1.20, 0), 1) }
    // Detent density: glide distance between detents, from 200 px (Coarse) to 18 px (Fine).
    static func hapticStepPx(slider t: Double) -> Double { 200 - 182 * min(max(t, 0), 1) }
    static func slider(hapticStepPx px: Double) -> Double { min(max((200 - px) / 182, 0), 1) }
    // Tone: the detent push's length, from 16 ms (Soft, round) to 6 ms (Crisp). The setting is the
    // slider position itself. 6 ms is the length Apple's own clicks use and the shortest that stays
    // silent: shorter pushes make the glass tick audibly, a high-pitched click on top of the bump.
    // Catch strength: the stop-the-ball thud's own multiplier, from 0.25 (Light) to 2.0 (Strong).
    static func catchStrength(slider t: Double) -> Double { 0.25 + 1.75 * min(max(t, 0), 1) }
    static func slider(catchStrength s: Double) -> Double { min(max((s - 0.25) / 1.75, 0), 1) }
    static func hapticPushMS(tone t: Double) -> Double { 16 - 10 * min(max(t, 0), 1) }
    /// The closest two detents may sit, for the current click style and Tone (s).
    var hapticGap: Double {
        let ms = hapticStyle == .tone ? Tune.hapticToneMS : Settings.hapticPushMS(tone: hapticTone)
        return max(Tune.hapticMinInterval, 2 * ms / 1000)
    }

    private let path = NSHomeDirectory() + "/.coast.json"
    // Older config filenames, read once if the current one is missing so settings carry over.
    private let legacyPaths = [NSHomeDirectory() + "/.trackball_inertia.json"]
    private let lock = NSLock()
    private var _enabled = true
    // Defaults: Glide 60% (friction ~0.950) and Flick sensitivity 70% (~4 px/frame), chosen in testing.
    private var _friction = Settings.friction(slider: 0.60)          // velocity *= this every frame
    private var _minLaunchSpeed = Settings.minLaunchSpeed(slider: 0.70)  // slower flicks don't coast (px/frame)
    // Haptics are opt-in: off until turned on from the menu.
    private var _haptics = false
    private var _hapticStrength = 1.0
    private var _hapticStepPx = Tune.hapticStepPx
    private var _hapticCurve: DetentCurve = .momentum
    private var _hapticTone = 1.0
    private var _catchStrength = 1.0
    private var _hapticStyle: DetentStyle = .push
    // Which motions play haptics, each on its own switch.
    private var _hapticGlide = true, _hapticDrag = true, _hapticScroll = true, _hapticThud = true
    private var _hapticEdge = false   // off by default: the ball rolls on past edges, like a real trackball

    var enabled: Bool { get { read { _enabled } } set { write { _enabled = newValue } } }
    var haptics: Bool { get { read { _haptics } } set { write { _haptics = newValue } } }
    // Numbers are range-checked on read, so a hand-edited or damaged ~/.coast.json can't, say, make
    // the detent spacing zero (NaN arithmetic, then a buzz at the fastest rate).
    var hapticStrength: Double { get { read { Self.clamp(_hapticStrength, 0, Tune.hapticMaxLevel, 1.0) } } set { write { _hapticStrength = newValue } } }
    var hapticStepPx: Double { get { read { Self.clamp(_hapticStepPx, 10, 400, Tune.hapticStepPx) } } set { write { _hapticStepPx = newValue } } }
    var hapticGlide: Bool { get { read { _hapticGlide } } set { write { _hapticGlide = newValue } } }
    var hapticDrag: Bool { get { read { _hapticDrag } } set { write { _hapticDrag = newValue } } }
    var hapticScroll: Bool { get { read { _hapticScroll } } set { write { _hapticScroll = newValue } } }
    var hapticThud: Bool { get { read { _hapticThud } } set { write { _hapticThud = newValue } } }
    var hapticEdge: Bool { get { read { _hapticEdge } } set { write { _hapticEdge = newValue } } }
    var hapticStyle: DetentStyle { get { read { _hapticStyle } } set { write { _hapticStyle = newValue } } }
    var catchStrength: Double { get { read { Self.clamp(_catchStrength, 0, 2, 1.0) } } set { write { _catchStrength = newValue } } }
    var hapticTone: Double { get { read { Self.clamp(_hapticTone, 0, 1, 1.0) } } set { write { _hapticTone = newValue } } }
    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double, _ fallback: Double) -> Double {
        v.isFinite ? min(max(v, lo), hi) : fallback
    }
    var hapticCurve: DetentCurve { get { read { _hapticCurve } } set { write { _hapticCurve = newValue } } }
    var friction: Double { get { read { _friction } } set { write { _friction = newValue } } }
    var minLaunchSpeed: Double { get { read { _minLaunchSpeed } } set { write { _minLaunchSpeed = newValue } } }

    private func read<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func write(_ body: () -> Void) { lock.lock(); body(); lock.unlock(); if persist { save() } }

    func load() {
        for p in [path] + legacyPaths {
            guard let data = FileManager.default.contents(atPath: p),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            lock.lock()
            if let v = dict["enabled"] as? Bool { _enabled = v }
            if let v = (dict["friction"] as? NSNumber)?.doubleValue { _friction = v }
            if let v = (dict["min_launch_speed"] as? NSNumber)?.doubleValue { _minLaunchSpeed = v }
            if let v = dict["haptics"] as? Bool { _haptics = v }
            if let v = (dict["haptic_strength"] as? NSNumber)?.doubleValue { _hapticStrength = v }
            if let v = (dict["haptic_step_px"] as? NSNumber)?.doubleValue { _hapticStepPx = v }
            if let v = (dict["haptic_tone"] as? NSNumber)?.doubleValue { _hapticTone = v }
            if let v = (dict["catch_strength"] as? NSNumber)?.doubleValue { _catchStrength = v }
            if let v = dict["haptic_style"] as? String, let st = DetentStyle(rawValue: v) { _hapticStyle = st }
            if let v = dict["haptic_glide"] as? Bool { _hapticGlide = v }
            if let v = dict["haptic_drag"] as? Bool { _hapticDrag = v }
            if let v = dict["haptic_scroll"] as? Bool { _hapticScroll = v }
            if let v = dict["haptic_thud"] as? Bool { _hapticThud = v }
            if let v = dict["haptic_edge"] as? Bool { _hapticEdge = v }
            if let v = dict["haptic_curve"] as? String, let c = DetentCurve(rawValue: v) { _hapticCurve = c }
            lock.unlock()
            if p != path { save() }   // migrate to the current filename
            return
        }
    }

    func save() {
        let dict: [String: Any] = read {
            ["enabled": _enabled, "friction": _friction, "min_launch_speed": _minLaunchSpeed,
             "haptics": _haptics, "haptic_strength": _hapticStrength, "haptic_step_px": _hapticStepPx,
             "haptic_curve": _hapticCurve.rawValue, "haptic_tone": _hapticTone,
             "haptic_glide": _hapticGlide, "haptic_drag": _hapticDrag, "haptic_scroll": _hapticScroll,
             "haptic_thud": _hapticThud, "haptic_edge": _hapticEdge, "catch_strength": _catchStrength, "haptic_style": _hapticStyle.rawValue]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)   // a crash mid-write can't corrupt it
    }
}

// MARK: - Single instance

private var instanceLockFD: Int32 = -1   // kept open for the process lifetime; the flock dies with us

/// Refuses to run two Coasts at once (e.g. the installed app plus a dev run): both would post coast
/// moves and brake each other's coasts. The kernel releases the flock when the process exits, even
/// on a crash, so there are no stale locks to clean up.
func acquireSingleInstanceLock() -> Bool {
    let fd = open(NSHomeDirectory() + "/.coast.lock", O_WRONLY | O_CREAT, 0o644)
    guard fd >= 0 else { return true }   // can't create the lock file -> don't block startup over it
    if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return false }
    instanceLockFD = fd
    ftruncate(fd, 0)
    let pid = "\(getpid())"
    _ = pid.withCString { write(fd, $0, strlen($0)) }
    return true
}

// MARK: - Thread scheduling

/// Gives the calling thread the time-constraint (real-time) policy audio and display threads use:
/// a 1/120 s period with a little CPU guaranteed inside a few ms. QoS alone is a hint the scheduler
/// bends under load (a live stream, a game); this is a deadline it keeps. The kernel demotes a
/// thread that overruns its computation, so a misbehaving coast can never hog a core.
func makeThreadRealtime() {
    func ticks(_ seconds: Double) -> UInt32 { UInt32(seconds / Clock.machToSec) }
    var policy = thread_time_constraint_policy_data_t(
        period: ticks(Tune.frameDT), computation: ticks(Tune.rtComputation),
        constraint: ticks(Tune.rtConstraint), preemptible: 1)
    let thread = mach_thread_self()
    let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
    let rc = withUnsafeMutablePointer(to: &policy) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            thread_policy_set(thread, thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count)
        }
    }
    mach_port_deallocate(mach_task_self_, thread)
    if rc != KERN_SUCCESS { log("real-time coast thread refused: \(rc)") }
}
