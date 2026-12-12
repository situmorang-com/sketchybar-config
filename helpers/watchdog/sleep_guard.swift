// Keeps sketchybar out of the post-wake window rebuild that wedges it.
//
// sketchybar 2.24.x tears down and recreates every bar and item window when the
// system wakes or the display set changes. Right after a wake, with external
// displays still coming back, that rebuild can block forever inside a window-
// server call (SLSRemoveSurface / SLSOrderWindow): the process stays alive,
// `--query` prints nothing and the bar is blank (FelixKratz/SketchyBar#776).
// A freshly started sketchybar on a settled display set doesn't hit it.
//
// So this agent stops the sketchybar service as the Mac or its screens go to
// sleep, and starts it again on wake once the display layout has stopped
// changing. The new process loads while the lock screen is still up, and never
// sees a wake to rebuild for. watchdog.sh stays as the backstop for anything
// this misses (a wake that came without a sleep notification).
//
// It also restarts a bar whose display list no longer matches the real screens
// (a monitor that came back after the bar started, or was replugged while
// awake); see "Display reconcile" below. `sleep_guard check` prints both lists.
//
// It only restarts a service it stopped itself (marker file), so
// `brew services stop sketchybar` is respected.
//
// Build: make (see makefile). Runs under the LaunchAgent
// com.edmundsitumorang.sketchybar-sleep-guard; install.sh sets both up.
// Manual test: `sleep_guard park` / `sleep_guard unpark` run one step and exit.
import AppKit
import Foundation

let uid = getuid()
let service = "gui/\(uid)/sh.brew.sketchybar"
let plist = NSHomeDirectory() + "/Library/LaunchAgents/sh.brew.sketchybar.plist"
let stateDir = NSHomeDirectory() + "/.local/state/sketchybar"
let marker = stateDir + "/parked-by-sleep-guard"
let logFile = stateDir + "/sketchybar.log"
// Shared with wake_restart.sh and watchdog.sh: a fresh stamp tells them a
// restart is already under way.
let guardStamp = (ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
    .replacingOccurrences(of: "//", with: "/") + "/sketchybar_wake_restart.stamp"

// Display layout must be unchanged this long before sketchybar starts...
let settleSeconds: TimeInterval = 1.5
// ...but never wait longer than this after a wake (a monitor that keeps
// flapping would otherwise keep the bar off).
let maxWaitSeconds: TimeInterval = 10
let pollInterval: TimeInterval = 0.25

let queue = DispatchQueue(label: "sketchybar-sleep-guard")  // serialises state
var generation = 0  // bumped on every park, so a stale unpark gives up

func log(_ msg: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(f.string(from: Date())) [sleep_guard] \(msg)\n"
    if let h = FileHandle(forWritingAtPath: logFile) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        FileManager.default.createFile(atPath: logFile, contents: line.data(using: .utf8))
    }
}

@discardableResult
func launchctl(_ args: [String]) -> (Int32, String) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    task.arguments = args
    let out = Pipe()
    task.standardOutput = out
    task.standardError = out
    do { try task.run() } catch { return (-1, "\(error)") }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func serviceLoaded() -> Bool { launchctl(["print", service]).0 == 0 }

func touchStamp() {
    FileManager.default.createFile(atPath: guardStamp, contents: nil)
}

// Stop sketchybar before the sleep. Only if it is running: a service the user
// stopped stays stopped, because no marker gets written.
func park(_ reason: String) {
    generation += 1
    guard serviceLoaded() else { return }
    FileManager.default.createFile(atPath: marker, contents: nil)
    touchStamp()
    let (status, out) = launchctl(["bootout", service])
    log("\(reason): stopped sketchybar" + (status == 0 ? "" : " (bootout \(status): \(out.trimmingCharacters(in: .whitespacesAndNewlines)))"))
}

func start(_ reason: String) {
    guard FileManager.default.fileExists(atPath: marker) else { return }
    try? FileManager.default.removeItem(atPath: marker)
    guard FileManager.default.fileExists(atPath: plist) else {
        log("\(reason): \(plist) is gone; leaving sketchybar stopped")
        return
    }
    if serviceLoaded() {
        log("\(reason): sketchybar already running")
        return
    }
    touchStamp()
    let (status, out) = launchctl(["bootstrap", "gui/\(uid)", plist])
    log("\(reason): started sketchybar" + (status == 0 ? "" : " (bootstrap \(status): \(out.trimmingCharacters(in: .whitespacesAndNewlines)))"))
}

// Active displays and where they sit; changes while monitors reconnect.
func displayLayout() -> String {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return "error" }
    return ids.prefix(Int(count)).sorted().map { id -> String in
        let b = CGDisplayBounds(id)
        return "\(id):\(Int(b.origin.x)),\(Int(b.origin.y)),\(Int(b.width))x\(Int(b.height))"
    }.joined(separator: ";")
}

func screensAwake() -> Bool { CGDisplayIsAsleep(CGMainDisplayID()) == 0 }

// Start sketchybar once the screens are on and the layout has held still for
// settleSeconds (or maxWaitSeconds have passed since the wake).
func unparkWhenSettled(_ reason: String) {
    guard FileManager.default.fileExists(atPath: marker) else { return }
    let myGeneration = generation
    let began = Date()
    var layout = displayLayout()
    var stableSince = Date()

    func tick() {
        guard myGeneration == generation else { return }  // slept again meanwhile
        let now = Date()
        guard screensAwake() else {
            // Woke into a dark screen (DarkWake, or the guard started while the
            // display sleeps): check back slowly; screensDidWake also restarts this.
            stableSince = now
            queue.asyncAfter(deadline: .now() + 2, execute: tick)
            return
        }
        let current = displayLayout()
        if current != layout {
            layout = current
            stableSince = now
        }
        let waited = now.timeIntervalSince(began)
        if now.timeIntervalSince(stableSince) >= settleSeconds {
            start("\(reason), displays settled after \(String(format: "%.1f", waited))s")
        } else if waited >= maxWaitSeconds {
            start("\(reason), displays still changing after \(Int(maxWaitSeconds))s")
        } else {
            queue.asyncAfter(deadline: .now() + pollInterval, execute: tick)
        }
    }
    queue.asyncAfter(deadline: .now() + pollInterval, execute: tick)
}

// --- Display reconcile -------------------------------------------------------
// A bar started before every screen is back keeps the layout it saw at start:
// 2026-12-13 03:32 the guard started it 1.6s after wake, the Mi Monitor and the
// built-in's final resolution arrived later, and sketchybar went on drawing for
// one 2048x1330 screen that no longer existed. It still answered --query, so
// watchdog.sh saw nothing wrong; the bar was missing until restarted by hand.
// So after any display change (and every reconcileInterval as a backstop),
// once the layout has held still, compare sketchybar's own display list with
// the real one and start a fresh bar if they differ.

let reconcileSettle: TimeInterval = 3
let reconcileMaxWait: TimeInterval = 30
let reconcileInterval: TimeInterval = 30
let restartWindow: TimeInterval = 600   // at most maxRestarts in this window,
let maxRestarts = 3                     // so a bar that can't agree never loops
var reconcileGeneration = 0
var reconcileRestarts: [Date] = []

// sketchybar's display list in displayLayout()'s format, or nil if it gave no
// usable answer (starting, wedged: watchdog.sh's business, not ours).
func sketchybarLayout() -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/sketchybar")
    task.arguments = ["--query", "displays"]
    let out = Pipe()
    task.standardOutput = out
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return nil }
    let killer = DispatchWorkItem { if task.isRunning { task.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: killer)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    killer.cancel()
    guard task.terminationStatus == 0,
          let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
          !list.isEmpty else { return nil }
    var parts: [(UInt32, String)] = []
    for d in list {
        guard let id = (d["DirectDisplayID"] as? NSNumber)?.uint32Value,
              let f = d["frame"] as? [String: Any],
              let x = (f["x"] as? NSNumber)?.doubleValue, let y = (f["y"] as? NSNumber)?.doubleValue,
              let w = (f["w"] as? NSNumber)?.doubleValue, let h = (f["h"] as? NSNumber)?.doubleValue
        else { return nil }
        parts.append((id, "\(id):\(Int(x)),\(Int(y)),\(Int(w))x\(Int(h))"))
    }
    return parts.sorted { $0.0 < $1.0 }.map { $0.1 }.joined(separator: ";")
}

func recentlyRestarted(_ seconds: TimeInterval) -> Bool {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: guardStamp),
          let modified = attrs[.modificationDate] as? Date else { return false }
    return Date().timeIntervalSince(modified) < seconds
}

// Compares the bar with the screens; a mismatch must still be there
// confirmDelay later (sketchybar may be mid-way through its own redraw) before
// the bar is restarted.
let confirmDelay: TimeInterval = 5
func reconcile(_ reason: String, confirmed: Bool = false) {
    guard !FileManager.default.fileExists(atPath: marker),  // parked: start() handles it
          screensAwake(), serviceLoaded(),
          !recentlyRestarted(30),                            // a fresh bar is still loading
          let seen = sketchybarLayout() else { return }
    let real = displayLayout()
    guard seen != real, real != "error" else { return }
    guard confirmed else {
        queue.asyncAfter(deadline: .now() + confirmDelay) { reconcile(reason, confirmed: true) }
        return
    }
    let now = Date()
    reconcileRestarts = reconcileRestarts.filter { now.timeIntervalSince($0) < restartWindow }
    guard reconcileRestarts.count < maxRestarts else { return }
    reconcileRestarts.append(now)
    touchStamp()
    let (status, out) = launchctl(["kickstart", "-k", service])
    log("\(reason): bar saw [\(seen)] but screens are [\(real)]; restarted sketchybar"
        + (status == 0 ? "" : " (kickstart \(status): \(out.trimmingCharacters(in: .whitespacesAndNewlines)))"))
}

// After a display change, wait for the layout to hold still, then reconcile.
func reconcileWhenSettled(_ reason: String) {
    reconcileGeneration += 1
    let myGeneration = reconcileGeneration
    let began = Date()
    var layout = displayLayout()
    var stableSince = Date()
    func tick() {
        guard myGeneration == reconcileGeneration else { return }  // a newer change took over
        let now = Date()
        let current = displayLayout()
        if current != layout { layout = current; stableSince = now }
        if now.timeIntervalSince(stableSince) >= reconcileSettle
            || now.timeIntervalSince(began) >= reconcileMaxWait {
            reconcile(reason)
        } else {
            queue.asyncAfter(deadline: .now() + pollInterval, execute: tick)
        }
    }
    queue.asyncAfter(deadline: .now() + pollInterval, execute: tick)
}

try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)

// One-shot modes for testing.
if CommandLine.arguments.count > 1 {
    switch CommandLine.arguments[1] {
    case "park": park("manual"); exit(0)
    case "unpark": start("manual"); exit(0)
    case "check":
        print("screens:    \(displayLayout())")
        print("sketchybar: \(sketchybarLayout() ?? "no answer")")
        exit(0)
    default: print("usage: sleep_guard [park|unpark|check]"); exit(2)
    }
}

let center = NSWorkspace.shared.notificationCenter
let sleeps: [(NSNotification.Name, String)] = [
    (NSWorkspace.willSleepNotification, "system sleep"),
    (NSWorkspace.screensDidSleepNotification, "screens off"),
]
let wakes: [(NSNotification.Name, String)] = [
    (NSWorkspace.didWakeNotification, "system wake"),
    (NSWorkspace.screensDidWakeNotification, "screens on"),
]
for (name, reason) in sleeps {
    // Synchronous on purpose: willSleep gives the app a moment before the
    // system sleeps, and bootout returns once the process has exited.
    center.addObserver(forName: name, object: nil, queue: nil) { _ in
        queue.sync { park(reason) }
    }
}
for (name, reason) in wakes {
    center.addObserver(forName: name, object: nil, queue: nil) { _ in
        queue.async { unparkWhenSettled(reason) }
    }
}

// Restarted (crash, reinstall) while sketchybar was parked: bring it back.
queue.async { unparkWhenSettled("guard started") }

// Screens added, removed, moved or resized while awake (and the late arrivals
// after a wake): check the bar once the layout settles.
CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
    guard !flags.contains(.beginConfigurationFlag) else { return }
    queue.async { reconcileWhenSettled("display change") }
}, nil)

// Backstop for a change no callback reported.
let reconcileTimer = DispatchSource.makeTimerSource(queue: queue)
reconcileTimer.schedule(deadline: .now() + reconcileInterval, repeating: reconcileInterval)
reconcileTimer.setEventHandler { reconcile("periodic check") }
reconcileTimer.resume()

RunLoop.main.run()
