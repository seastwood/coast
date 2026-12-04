import AppKit

// Coast runs as two processes from the same executable.
//
//   * The menu bar app (no arguments): the icon, the menu, the settings file, the single-instance lock.
//   * The engine (`--engine`), started by the app: the event tap, multitouch contact detection, the
//     launcher and the glide.
//
// The split is for macOS Game Mode. While a game (or a Nokcandu stream) is full screen, Game Mode
// throttles every other *app*, real-time threads included: coast ticks then land ~100 ms apart instead
// of 8.3 ms, a glide stepping ten times a second. A plain process the app starts is not an app and is
// left alone, so everything time-critical lives there. The engine brakes on touch itself, so braking
// stays instant too. It inherits Coast's Accessibility and Input Monitoring permissions as its child.
//
// The app sends one line per change on the engine's stdin: "enabled 0|1", "friction <x>",
// "minspeed <x>", "haptics 0|1", "hapticstrength <x>", "hapticstep <x>", "hapticcurve <name>",
// "haptictone <x>", "hapticglide|hapticdrag|hapticscroll|hapticthud|hapticedge 0|1", "catchstrength <x>",
// "hapticstyle push|tone", and
// the bare commands "previewhaptic" / "previewcurve" / "previewthud". The engine answers "ready 1" (input OK) or
// "ready 0" (no input permission) once, then "haptics 1|0" (whether a trackpad can play haptics).
// It exits when its stdin closes, so it never outlives the app.

/// Engine process entry point. Never returns.
func runEngineProcess() -> Never {
    signal(SIGPIPE, SIG_IGN)
    Settings.shared.persist = false
    Settings.shared.load()
    // Not an app, so not an App Nap target either, but this keeps its timers precise all the same.
    let activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Coast animates the cursor after a flick")
    let ok = Engine.shared.start()
    log("engine process \(getpid()) started (parent \(getppid()))")
    print(ok ? "ready 1" : "ready 0")
    print("haptics \(Engine.shared.multitouch.actuatorCount > 0 ? 1 : 0)")
    fflush(stdout)

    let reader = Thread {
        while let line = readLine() {
            let parts = line.split(separator: " ")
            guard let cmd = parts.first.map(String.init), parts.count <= 2 else { continue }
            let value = parts.count == 2 ? String(parts[1]) : ""
            DispatchQueue.main.async {
                switch cmd {
                case "enabled": Engine.shared.setEnabled(value == "1")
                case "friction": if let v = Double(value) { Settings.shared.friction = v }
                case "minspeed": if let v = Double(value) { Settings.shared.minLaunchSpeed = v }
                case "haptics": Settings.shared.haptics = value == "1"
                case "hapticstrength": if let v = Double(value) { Settings.shared.hapticStrength = v }
                case "hapticstep": if let v = Double(value) { Settings.shared.hapticStepPx = v }
                case "hapticglide": Settings.shared.hapticGlide = value == "1"
                case "hapticdrag": Settings.shared.hapticDrag = value == "1"
                case "hapticscroll": Settings.shared.hapticScroll = value == "1"
                case "hapticthud": Settings.shared.hapticThud = value == "1"
                case "hapticedge": Settings.shared.hapticEdge = value == "1"
                case "haptictone": if let v = Double(value) { Settings.shared.hapticTone = v }
                case "hapticcurve": if let c = DetentCurve(rawValue: value) { Settings.shared.hapticCurve = c }
                case "hapticstyle": if let st = DetentStyle(rawValue: value) { Settings.shared.hapticStyle = st }
                case "catchstrength": if let v = Double(value) { Settings.shared.catchStrength = v }
                case "previewthud": Engine.shared.multitouch.previewThud()
                case "previewhaptic": Engine.shared.multitouch.preview()
                case "previewcurve": Engine.shared.multitouch.previewCurve()
                default: break
                }
            }
        }
        // The app quit or crashed: go with it.
        Engine.shared.stop()
        exit(0)
    }
    reader.name = "Coast engine stdin"
    reader.start()
    withExtendedLifetime(activity) { CFRunLoopRun() }
    exit(0)
}

/// The app's handle on the engine process: starts it, restarts it if it dies, sends it settings.
final class EngineHost {
    /// Called on the main thread with the engine's input permission state.
    var onStatus: ((Bool) -> Void)?
    /// Called on the main thread with whether any trackpad can play haptics.
    var onHaptics: ((Bool) -> Void)?
    private var process: Process?
    private var input: FileHandle?
    private var stopping = false
    private var restarts: [Date] = []

    func start() {
        signal(SIGPIPE, SIG_IGN)   // writing to an engine that just died must not kill the app
        launch()
    }

    private func launch() {
        guard !stopping, let exe = Bundle.main.executablePath else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["--engine"]
        let toEngine = Pipe(), fromEngine = Pipe()
        p.standardInput = toEngine
        p.standardOutput = fromEngine
        fromEngine.fileHandleForReading.readabilityHandler = { [weak self] h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            for line in text.split(separator: "\n") {
                if line == "ready 1" || line == "ready 0" {
                    let ok = line == "ready 1"
                    DispatchQueue.main.async { self?.onStatus?(ok) }
                } else if line == "haptics 1" || line == "haptics 0" {
                    let ok = line == "haptics 1"
                    DispatchQueue.main.async { self?.onHaptics?(ok) }
                } else {
                    print(line)   // the engine's own console messages
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.engineExited(status: proc.terminationStatus) }
        }
        do {
            try p.run()
        } catch {
            log("could not start the engine: \(error)")
            return
        }
        process = p
        input = toEngine.fileHandleForWriting
        log("started engine process \(p.processIdentifier)")
        sendSettings()
    }

    private func engineExited(status: Int32) {
        input = nil
        process = nil
        guard !stopping else { return }
        // Restart it, backing off if it keeps dying so a crash loop can't spin.
        let now = Date()
        restarts = restarts.filter { now.timeIntervalSince($0) < 60 } + [now]
        let delay = restarts.count > 3 ? 10.0 : 0.5
        log("engine exited (\(status)); restarting in \(delay)s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.launch() }
    }

    /// Sends the current settings (after any change, and to a freshly started engine).
    func sendSettings() {
        let s = Settings.shared
        send("enabled \(s.enabled ? 1 : 0)")
        send("friction \(s.friction)")
        send("minspeed \(s.minLaunchSpeed)")
        send("haptics \(s.haptics ? 1 : 0)")
        send("hapticstrength \(s.hapticStrength)")
        send("hapticstep \(s.hapticStepPx)")
        send("hapticcurve \(s.hapticCurve.rawValue)")
        send("haptictone \(s.hapticTone)")
        send("hapticglide \(s.hapticGlide ? 1 : 0)")
        send("hapticdrag \(s.hapticDrag ? 1 : 0)")
        send("hapticscroll \(s.hapticScroll ? 1 : 0)")
        send("hapticthud \(s.hapticThud ? 1 : 0)")
        send("hapticedge \(s.hapticEdge ? 1 : 0)")
        send("catchstrength \(s.catchStrength)")
        send("hapticstyle \(s.hapticStyle.rawValue)")
    }

    /// Plays one sample detent (while a haptics slider moves).
    func previewHaptic() { send("previewhaptic") }

    /// Plays a sample catch thud.
    func previewThud() { send("previewthud") }

    /// Plays a short slowing glide's detents with the selected curve.
    func previewCurve() { send("previewcurve") }

    private func send(_ line: String) {
        // The throwing write: the old one raises an exception if the engine has just died.
        try? input?.write(contentsOf: Data((line + "\n").utf8))
    }

    func stop() {
        stopping = true
        try? input?.close()   // the engine exits when its stdin closes
        process?.terminate()
    }
}
