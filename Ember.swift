// Ember — a desktop widget that shows which apps are eating your CPU / battery,
// and lets you stop them with one click.
//
// Build: ./build.sh  →  ~/Applications/Ember.app

import AppKit
import Darwin
import IOKit
import IOKit.ps
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Settings

enum Pref {
    static let d = UserDefaults.standard
    static var widgetVisible: Bool { get { d.object(forKey: "ember.visible") as? Bool ?? true } set { d.set(newValue, forKey: "ember.visible") } }
    /// How long an app must stay hot before you get a notification, in seconds.
    static var alertDelay: Double { get { d.object(forKey: "ember.alertDelay") as? Double ?? 60 } set { d.set(newValue, forKey: "ember.alertDelay") } }
}

/// Smoothed CPU (% of one core) above which an app counts as "running hot".
let hotThreshold = 60.0
/// Time constant of the heat average, in seconds.
let heatTau = 20.0

/// Never offer to stop these: macOS falls over (or logs you out) without them.
let protectedNames: Set<String> = [
    "kernel_task", "launchd", "WindowServer", "loginwindow", "Ember",
    "opendirectoryd", "securityd", "runningboardd", "launchservicesd", "logd", "configd", "coreaudiod",
    "notifyd", "distnoted", "cfprefsd", "UserEventAgent", "powerd", "diskarbitrationd", "mds", "fseventsd",
    "coreservicesd", "syslogd", "kextd", "watchdogd", "airportd", "bluetoothd", "hidd", "tccd", "trustd",
]
/// System daemons that are safe to stop because macOS relaunches them when needed
/// (these are the usual "why is my Mac hot" suspects: Spotlight, Time Machine, Photos analysis).
let restartableSystem: Set<String> = [
    "mds_stores", "mdworker", "mdworker_shared", "mdsync", "backupd", "backupd-helper", "softwareupdated",
    "XprotectService", "photoanalysisd", "mediaanalysisd", "corespotlightd", "bird", "cloudd",
]
let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/usr/bin/", "/bin/"]

// MARK: - Model

/// One process, pinned to the exact process instance (pid + start time), so a reused pid
/// can never be killed by mistake.
struct Member: Equatable {
    let pid: pid_t
    let start: UInt64       // ri_proc_start_abstime, for processes we can read
    let lstart: String?     // `ps -o lstart` text, for root / other-user processes
    var root: Bool { lstart != nil }
}

struct AppGroup: Identifiable, Equatable {
    let id: String            // bundle path, or "pid:N:start" for a bare process
    var name: String
    var bundlePath: String?
    var leaderPid: pid_t       // the app's main process (-1 if not seen)
    var members: [Member]
    var cpu: Double            // last sample, % of one core (Activity Monitor style)
    var heat: Double           // smoothed cpu, ~20 s time constant
    var memory: UInt64         // bytes
    var systemPath: Bool       // binary lives in a macOS system folder

    var pids: [pid_t] { members.map(\.pid) }
    var allRoot: Bool { !members.isEmpty && members.allSatisfy(\.root) }
    var anyRoot: Bool { members.contains(where: \.root) }
    /// Stopping needs the admin password (only when nothing in it is ours).
    var otherUser: Bool { allRoot }
    var isProtected: Bool {
        if protectedNames.contains(name) || leaderPid == 0 || leaderPid == 1 { return true }
        return allRoot && systemPath && !restartableSystem.contains(name)
    }
    var isHot: Bool { heat >= hotThreshold }
}

struct Snapshot {
    var groups: [AppGroup] = []
    var totalCPU: Double = 0          // 0…100, whole machine
    var thermal: ProcessInfo.ThermalState = .nominal
    var battery: Battery? = nil
}

struct Battery {
    var percent: Int
    var charging: Bool
    var onAC: Bool
    var watts: Double?   // draw from the battery while discharging
}

func rusage(_ pid: pid_t) -> rusage_info_v6? {
    var ri = rusage_info_v6()
    let r = withUnsafeMutablePointer(to: &ri) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
    }
    return r == 0 ? ri : nil
}

/// Where a binary sits inside an .app, if it's genuinely part of that app (its executable, helper,
/// framework, XPC service or plug-in). CLI tools that merely ship inside a bundle, like Xcode's
/// `swift` or Docker's CLI, are NOT treated as the app: stopping them must not quit the app.
func appBundle(of path: String) -> (bundle: String, isMain: Bool)? {
    let subdirs = ["Contents/MacOS/", "Contents/Frameworks/", "Contents/XPCServices/",
                   "Contents/PlugIns/", "Contents/Helpers/", "Contents/Library/"]
    var search = path.startIndex..<path.endIndex
    while let r = path.range(of: ".app/", range: search) {
        let rest = path[r.upperBound...]
        if let sub = subdirs.first(where: { rest.hasPrefix($0) }) {
            let bundle = String(path[..<r.upperBound].dropLast())
            let isMain = sub == "Contents/MacOS/" && !rest.dropFirst(sub.count).contains("/")
            return (bundle, isMain)
        }
        search = r.upperBound..<path.endIndex   // e.g. Simulator.app nested inside Xcode.app
    }
    return nil
}

// MARK: - Sampler (only ever used on its serial background queue)

final class Sampler {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private let responsible: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()
    private let tbRatio: Double = {
        var tb = mach_timebase_info(); mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()
    private struct Key: Hashable { let pid: pid_t; let start: UInt64 }
    private typealias PSRow = (cpu: Double, rss: UInt64, uid: uid_t, lstart: String, path: String)

    private var lastCPU: [Key: UInt64] = [:]   // ns of cpu time
    private var lastWall: UInt64 = 0
    private var lastTicks: (busy: UInt64, total: UInt64)? = nil
    private var heat: [String: Double] = [:]
    private var pathCache: [Key: String] = [:]
    private var nameCache: [String: String] = [:]
    private var cachedPS: [pid_t: PSRow] = [:]
    private var cachedBattery: Battery? = nil
    private var tickCount = 0
    private let myPid = getpid()
    private let myUid = getuid()

    private func path(_ pid: pid_t, start: UInt64) -> String {
        let k = Key(pid: pid, start: start)
        if let p = pathCache[k] { return p }
        var buf = [CChar](repeating: 0, count: 4096)
        let p = proc_pidpath(pid, &buf, 4096) > 0 ? String(cString: buf) : ""
        pathCache[k] = p
        return p
    }

    /// cpu%, rss, owner and start time for processes we can't read directly (root / other users).
    private func psSnapshot() -> [pid_t: PSRow] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,pcpu=,rss=,uid=,lstart=,comm="]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var out: [pid_t: PSRow] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            // pid pcpu rss uid  Mon Dec 7 16:01:02 2026  /path/with spaces
            // (split's maxSplits also counts runs of padding spaces, so tokenize by hand)
            var f: [Substring] = []
            var rest = line[...]
            while f.count < 9 {
                rest = rest.drop(while: { $0 == " " })
                guard let sp = rest.firstIndex(of: " ") else { break }
                f.append(rest[..<sp]); rest = rest[sp...]
            }
            f.append(rest.drop(while: { $0 == " " }))
            guard f.count == 10, !f[9].isEmpty, let pid = pid_t(f[0]), let cpu = Double(f[1]),
                  let rss = UInt64(f[2]), let uid = uid_t(f[3]) else { continue }
            out[pid] = (cpu, rss * 1024, uid, f[4...8].joined(separator: " "), String(f[9]))
        }
        return out
    }

    private func machineCPU() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return 0 }
        let t = info.cpu_ticks
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)  // user + system + nice
        let total = busy + UInt64(t.2)                       // + idle
        defer { lastTicks = (busy, total) }
        guard let last = lastTicks, total > last.total, busy >= last.busy else { return 0 }
        return min(100, Double(busy - last.busy) / Double(total - last.total) * 100)
    }

    func sample(slow: Bool) -> Snapshot {
        tickCount += 1
        let now = DispatchTime.now().uptimeNanoseconds
        let dtNs = lastWall == 0 ? 0 : Double(now - lastWall)
        lastWall = now

        var pids = [pid_t](repeating: 0, count: 8192)
        let n = max(0, Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))))

        var groups: [String: AppGroup] = [:]
        var newCPU: [Key: UInt64] = [:]
        var unreadable: [pid_t] = [0]   // kernel_task: shown (locked) so throttling is visible

        func add(pid: pid_t, member: Member, own: String, cpu: Double, mem: UInt64) {
            var bundle = appBundle(of: own)
            var isMain = bundle?.isMain ?? false
            // Safari / Mail web content runs from WebKit.framework, outside the app bundle; fold it
            // into the app that spawned it. Other XPC services stay separate rows: their
            // "responsible" app can be a terminal, and we never want Stop to quit the terminal.
            if bundle == nil, own.contains("/WebKit.framework/"), let r = responsible?(pid), r > 0, r != pid,
               let rs = rusage(r), let rb = appBundle(of: path(r, start: rs.ri_proc_start_abstime)) {
                bundle = (rb.bundle, false); isMain = false
            }
            let key: String, name: String
            if let b = bundle?.bundle {
                key = b
                if let n = nameCache[b] { name = n } else {
                    name = (FileManager.default.displayName(atPath: b) as NSString).deletingPathExtension
                    nameCache[b] = name
                }
            } else {
                key = "pid:\(pid):\(member.lstart ?? String(member.start))"
                name = own.isEmpty ? (pid == 0 ? "kernel_task" : "pid \(pid)") : (own as NSString).lastPathComponent
            }
            var g = groups[key] ?? AppGroup(id: key, name: name, bundlePath: bundle?.bundle,
                                             leaderPid: bundle == nil ? pid : -1, members: [], cpu: 0, heat: 0,
                                             memory: 0, systemPath: systemPrefixes.contains { own.hasPrefix($0) })
            if isMain { g.leaderPid = pid }
            g.members.append(member); g.cpu += cpu; g.memory += mem
            groups[key] = g
        }

        for pid in pids.prefix(n) where pid > 0 && pid != myPid {
            guard let ri = rusage(pid) else { unreadable.append(pid); continue }
            let key = Key(pid: pid, start: ri.ri_proc_start_abstime)
            let cpuNs = UInt64(Double(ri.ri_user_time + ri.ri_system_time) * tbRatio)
            newCPU[key] = cpuNs
            var cpu = 0.0
            if dtNs > 0, let old = lastCPU[key], cpuNs >= old { cpu = Double(cpuNs - old) / dtNs * 100 }
            add(pid: pid, member: Member(pid: pid, start: key.start, lstart: nil),
                own: path(pid, start: key.start), cpu: cpu, mem: ri.ri_phys_footprint)
        }
        lastCPU = newCPU
        pathCache = pathCache.filter { newCPU[$0.key] != nil }

        // Spawning ps is the costliest part of a sample: root processes refresh every 3rd tick.
        if cachedPS.isEmpty || tickCount % 3 == 0 { cachedPS = psSnapshot() }
        for pid in unreadable {
            // Same-user processes we can't read are zombies / exiting: nothing to show or stop.
            guard let e = cachedPS[pid], e.uid != myUid || pid == 0 else { continue }
            add(pid: pid, member: Member(pid: pid, start: 0, lstart: e.lstart), own: e.path, cpu: e.cpu, mem: e.rss)
        }

        // Smooth over ~20 s of wall time so a short spike doesn't light everything up.
        let alpha = dtNs > 0 ? 1 - exp(-(dtNs / 1e9) / heatTau) : 1
        var result: [AppGroup] = []
        var newHeat: [String: Double] = [:]
        for var g in groups.values {
            let h = heat[g.id].map { $0 + (g.cpu - $0) * alpha } ?? (dtNs > 0 ? g.cpu * alpha : 0)
            g.heat = h; newHeat[g.id] = h
            result.append(g)
        }
        heat = newHeat
        result.sort { ($0.cpu + $0.heat) > ($1.cpu + $1.heat) }

        if cachedBattery == nil || tickCount % (slow ? 2 : 5) == 0 { cachedBattery = readBattery() }
        return Snapshot(groups: Array(result.prefix(12)), totalCPU: machineCPU(),
                        thermal: ProcessInfo.processInfo.thermalState, battery: cachedBattery)
    }

    private func readBattery() -> Battery? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for src in list {
            guard let d = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
            let max = d[kIOPSMaxCapacityKey] as? Int ?? 100
            let charging = d[kIOPSIsChargingKey] as? Bool ?? false
            let onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            var watts: Double? = nil
            let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            if svc != 0 {
                defer { IOObjectRelease(svc) }
                func num(_ k: String) -> Int64? {
                    (IORegistryEntryCreateCFProperty(svc, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.int64Value
                }
                if let mA = num("InstantAmperage") ?? num("Amperage"), let mV = num("Voltage"), mA < 0 {
                    watts = Double(-mA) * Double(mV) / 1_000_000
                }
            }
            return Battery(percent: max > 0 ? cur * 100 / max : cur, charging: charging, onAC: onAC, watts: onAC ? nil : watts)
        }
        return nil
    }
}

// MARK: - Store (main actor)

@MainActor
final class Store: ObservableObject {
    @Published var snap = Snapshot()
    @Published var quitting: [String: Date] = [:]   // group id → when we asked it to quit
    @Published var adminPending: Set<String> = []   // password prompt open for these groups
    @Published var hovered: String? = nil
    @Published var size = WidgetSize(rawValue: UserDefaults.standard.string(forKey: "ember.size") ?? "") ?? .large
    var onUpdate: (() -> Void)?

    private let sampler = Sampler()
    private let queue = DispatchQueue(label: "ember.sampler", qos: .utility)
    private var timer: Timer?

    /// 2 s while the widget is on screen; 10 s when it's covered or hidden (still enough for alerts).
    var fast = true {
        didSet { if fast != oldValue { schedule() } }
    }

    func start() {
        tick()
        schedule()
    }

    private func schedule() {
        timer?.invalidate()
        let t = Timer(timeInterval: fast ? 2 : 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = fast ? 0.5 : 3   // let macOS coalesce wakeups
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        nonisolated(unsafe) let sampler = sampler
        let slow = !fast
        queue.async {
            let s = sampler.sample(slow: slow)
            Task { @MainActor in
                self.snap = s
                let alive = Set(s.groups.map(\.id))
                self.quitting = self.quitting.filter { alive.contains($0.key) && Date().timeIntervalSince($0.value) < 30 }
                self.onUpdate?()
            }
        }
    }

    var hogs: [AppGroup] { snap.groups.filter(\.isHot) }

    /// Whether this group already got a polite quit and is still alive after 3 s.
    func needsForce(_ g: AppGroup) -> Bool {
        guard let t = quitting[g.id] else { return false }
        return Date().timeIntervalSince(t) > 3
    }

    func stop(_ g: AppGroup) {
        guard !g.isProtected, !adminPending.contains(g.id) else { return }
        let force = needsForce(g)
        let mine = g.members.filter { !$0.root }

        if !mine.isEmpty {
            // Our own processes. Root helpers of a mixed app (e.g. a VPN's daemon) are left alone:
            // quitting the app normally is what the user asked for, not a password prompt.
            quitting[g.id] = quitting[g.id] ?? Date()
            let app = g.bundlePath.flatMap { b in
                NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL.path == b }
            } ?? (g.leaderPid > 1 ? NSRunningApplication(processIdentifier: g.leaderPid) : nil)
            if let app, app.bundleURL != nil {
                if force { app.forceTerminate() } else { app.terminate() }
            }
            if force || app == nil {
                for m in mine {
                    // Only signal the exact process we sampled, never a reused pid.
                    guard let ri = rusage(m.pid), ri.ri_proc_start_abstime == m.start else { continue }
                    kill(m.pid, force ? SIGKILL : SIGTERM)
                }
            }
            return
        }

        // Entirely root / other-user (e.g. Spotlight's mds_stores): standard macOS admin prompt.
        // Each pid is re-checked against its start time inside the privileged shell, so a pid
        // reused while the password dialog sat open is never touched.
        let sig = force ? "-KILL" : "-TERM"
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789: ")
        let cmds = g.members.compactMap { m -> String? in
            guard let ls = m.lstart, ls.unicodeScalars.allSatisfy(safe.contains) else { return nil }
            return "[ \"$(echo $(/bin/ps -o lstart= -p \(m.pid)))\" = '\(ls)' ] && /bin/kill \(sig) \(m.pid)"
        }
        guard !cmds.isEmpty else { return }
        let shell = (cmds + ["true"]).joined(separator: "; ")
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        adminPending.insert(g.id)
        let id = g.id
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            var ok = false
            if (try? p.run()) != nil { p.waitUntilExit(); ok = p.terminationStatus == 0 }
            Task { @MainActor in
                self.adminPending.remove(id)
                if ok { self.quitting[id] = self.quitting[id] ?? Date() }   // cancelled = nothing sent
            }
        }
    }
}

// MARK: - Widget UI

struct Blur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

@MainActor
enum Icons {
    static var cache: [String: NSImage] = [:]
    static func icon(_ g: AppGroup) -> NSImage {
        let key = g.bundlePath ?? "exec"
        if let i = cache[key] { return i }
        let i = g.bundlePath.map { NSWorkspace.shared.icon(forFile: $0) }
            ?? NSWorkspace.shared.icon(for: .unixExecutable)
        cache[key] = i
        return i
    }
}

func heatColor(_ cpu: Double) -> Color {
    switch cpu {
    case ..<25: return Color(red: 0.45, green: 0.85, blue: 0.6)
    case ..<60: return Color(red: 0.98, green: 0.78, blue: 0.3)
    case ..<120: return Color(red: 1.0, green: 0.55, blue: 0.2)
    default: return Color(red: 1.0, green: 0.3, blue: 0.25)
    }
}

func fmtMem(_ b: UInt64) -> String {
    let mb = Double(b) / 1_048_576
    return mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
}

enum WidgetSize: String, CaseIterable {
    case small, medium, large
    /// Same dimensions as macOS's own desktop widgets.
    var dims: CGSize {
        switch self {
        case .small: CGSize(width: 170, height: 170)
        case .medium: CGSize(width: 364, height: 170)
        case .large: CGSize(width: 364, height: 382)
        }
    }
    var title: String { rawValue.capitalized }
}

struct WidgetView: View {
    @ObservedObject var store: Store
    var setSize: (WidgetSize) -> Void
    var hide: () -> Void

    var body: some View {
        let size = store.size
        Group {
            switch size {
            case .small:
                VStack(alignment: .leading, spacing: 6) {
                    smallHeader
                    Spacer(minLength: 0)
                    VStack(spacing: 2) { ForEach(store.snap.groups.prefix(3)) { CompactRow(g: $0, store: store, showMem: false) } }
                }
            case .medium:
                VStack(alignment: .leading, spacing: 6) {
                    header(compact: true)
                    VStack(spacing: 2) { ForEach(store.snap.groups.prefix(4)) { CompactRow(g: $0, store: store, showMem: true) } }
                    Spacer(minLength: 0)
                }
            case .large:
                VStack(alignment: .leading, spacing: 8) {
                    header(compact: false)
                    Divider().opacity(0.4)
                    VStack(spacing: 3) { ForEach(store.snap.groups.prefix(7)) { Row(g: $0, store: store) } }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(size == .large ? 14 : 12)
        .frame(width: size.dims.width, height: size.dims.height, alignment: .topLeading)
        .background(Blur())
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .gesture(WindowDragGesture())           // drag from anywhere, like system widgets
        .contextMenu {
            ForEach(WidgetSize.allCases, id: \.self) { s in
                Button { setSize(s) } label: {
                    if s == size { Label(s.title, systemImage: "checkmark") } else { Text(s.title) }
                }
            }
            Divider()
            Button("Open Activity Monitor") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            }
            Button("Hide Widget", action: hide)
        }
    }

    var flame: some View {
        Image(systemName: store.hogs.isEmpty ? "flame" : "flame.fill")
            .foregroundStyle(store.hogs.isEmpty ? Color.secondary : heatColor(store.hogs[0].heat))
    }

    var smallHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { flame.font(.system(size: 15)); Spacer(); thermalPill }
            Text(store.hogs.isEmpty ? "All calm" : store.hogs.count == 1 ? "\(store.hogs[0].name) hot" : "\(store.hogs.count) apps hot")
                .font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(shortSub).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
    }

    func header(compact: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            flame
            if compact {
                Text(headline).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(subline).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(headline).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(subline).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            thermalPill
        }
    }

    var headline: String {
        let h = store.hogs
        if h.isEmpty { return "All calm" }
        return h.count == 1 ? "\(h[0].name) is running hot" : "\(h.count) apps running hot"
    }

    var shortSub: String {
        var s = String(format: "CPU %.0f%%", store.snap.totalCPU)
        if let b = store.snap.battery {
            s += b.watts.map { String(format: " · %.0f W", $0) } ?? " · \(b.percent)%"
        }
        return s
    }

    var subline: String {
        var parts = [String(format: "CPU %.0f%%", store.snap.totalCPU)]
        if let b = store.snap.battery {
            if let w = b.watts { parts.append(String(format: "%d%% · %.1f W drain", b.percent, w)) }
            else { parts.append("\(b.percent)%\(b.charging ? " · charging" : b.onAC ? " · plugged in" : "")") }
        }
        return parts.joined(separator: "  ·  ")
    }

    var thermalPill: some View {
        let (label, color): (String, Color) = switch store.snap.thermal {
        case .nominal: ("Cool", .green)
        case .fair: ("Warm", .yellow)
        case .serious: ("Hot", .orange)
        case .critical: ("Critical", .red)
        @unknown default: ("—", .gray)
        }
        return Text(label).font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.22), in: Capsule())
            .foregroundStyle(color)
            .help("macOS thermal state")
    }
}

/// One-line row for the small and medium widgets.
struct CompactRow: View {
    let g: AppGroup
    @ObservedObject var store: Store
    let showMem: Bool
    var hover: Bool { store.hovered == g.id }

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: Icons.icon(g)).resizable().frame(width: 16, height: 16)
            Text(g.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
            if showMem { Text(fmtMem(g.memory)).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1) }
            Spacer(minLength: 2)
            Text(String(format: "%.0f%%", g.cpu))
                .font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(heatColor(g.cpu))
            StopButton(g: g, store: store, hover: hover, small: true)
        }
        .padding(.horizontal, 5).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 7).fill(g.isHot ? heatColor(g.heat).opacity(0.13) : (hover ? .white.opacity(0.06) : .clear)))
        .onHover { inside in
            if inside { store.hovered = g.id } else if store.hovered == g.id { store.hovered = nil }
        }
    }
}

struct StopButton: View {
    let g: AppGroup
    @ObservedObject var store: Store
    let hover: Bool
    var small = false

    var body: some View {
        let force = store.needsForce(g)
        let pending = (store.quitting[g.id] != nil && !force) || store.adminPending.contains(g.id)
        let w: CGFloat = small ? 18 : 24
        if g.isProtected {
            Image(systemName: "lock.fill").font(.system(size: small ? 8 : 10)).foregroundStyle(.tertiary)
                .frame(width: w).help("Part of macOS, can't be stopped")
        } else {
            Button { store.stop(g) } label: {
                Group {
                    if pending { ProgressView().controlSize(.mini) }
                    else if force { Image(systemName: "bolt.fill") }
                    else { Image(systemName: "stop.fill") }
                }
                .font(.system(size: small ? 7 : 10, weight: .bold))
                .frame(width: w, height: small ? 18 : 22)
                .background(Circle().fill(force ? Color.red.opacity(0.85) : Color.white.opacity(hover || g.isHot ? 0.16 : 0.07)))
                .foregroundStyle(force ? .white : .primary)
            }
            .buttonStyle(.plain)
            .disabled(pending)
            .help(force ? "Still running — click to force quit"
                  : g.otherUser ? "Stop (asks for your password)" : "Quit \(g.name)")
        }
    }
}

struct Row: View {
    let g: AppGroup
    @ObservedObject var store: Store
    var hover: Bool { store.hovered == g.id }

    var body: some View {
        HStack(spacing: 9) {
            Image(nsImage: Icons.icon(g)).resizable().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(g.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 3) {
                Text(String(format: "%.0f%%", g.cpu))
                    .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(heatColor(g.cpu))
                Capsule().fill(.white.opacity(0.1)).frame(width: 46, height: 3)
                    .overlay(alignment: .leading) {
                        Capsule().fill(heatColor(g.cpu)).frame(width: 46 * min(g.cpu / 200, 1), height: 3)
                    }
            }
            .help("Average over last ~30 s: \(Int(g.heat))%")
            StopButton(g: g, store: store, hover: hover)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 9).fill(g.isHot ? heatColor(g.heat).opacity(0.13) : (hover ? .white.opacity(0.06) : .clear)))
        .onHover { inside in
            if inside { store.hovered = g.id } else if store.hovered == g.id { store.hovered = nil }
        }
    }

    var detail: String {
        var s = fmtMem(g.memory)
        if g.pids.count > 1 { s += " · \(g.pids.count) processes" }
        if g.anyRoot { s += " · system" }
        return s
    }

}

// MARK: - Panel + menu bar

final class WidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let store = Store()
    var panel: WidgetPanel!
    var host: NSHostingController<WidgetView>!
    var status: NSStatusItem!

    func applicationDidFinishLaunching(_ n: Notification) {
        panel = WidgetPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 300),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        host = NSHostingController(rootView: WidgetView(store: store,
                                                        setSize: { [weak self] in self?.setSize($0) },
                                                        hide: { [weak self] in self?.setVisible(false) }))
        host.sizingOptions = []
        panel.contentView = host.view
        if !panel.setFrameUsingName("EmberWidget") {
            let vf = NSScreen.main?.visibleFrame ?? .zero
            panel.setFrameTopLeftPoint(NSPoint(x: vf.maxX - 340, y: vf.maxY - 20))
        }
        panel.setFrameAutosaveName("EmberWidget")
        applyLevel()

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.target = self
        status.button?.action = #selector(statusClicked)
        status.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateStatusIcon()

        setUpNotifications()
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.updateSpeed() }
        }
        store.onUpdate = { [weak self] in self?.onSample() }
        store.start()
        setVisible(Pref.widgetVisible)
    }

    func applyLevel() {
        // Always on the desktop, under every window — like a real widget.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    func setVisible(_ v: Bool) {
        Pref.widgetVisible = v
        v ? panel.orderFrontRegardless() : panel.orderOut(nil)
        updateSpeed()
    }

    func updateSpeed() {
        store.fast = panel.isVisible && panel.occlusionState.contains(.visible)
    }

    /// Fit the panel to the SwiftUI content, keeping the top-left corner where the user put it.
    func fitPanel() {
        let size = store.size.dims
        let f = panel.frame
        guard size.width > 0, abs(size.height - f.height) > 0.5 || abs(size.width - f.width) > 0.5 else { return }
        panel.setFrame(NSRect(x: f.minX, y: f.maxY - size.height, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }

    func setSize(_ s: WidgetSize) {
        store.size = s
        UserDefaults.standard.set(s.rawValue, forKey: "ember.size")
        fitPanel()
    }

    func onSample() {
        DispatchQueue.main.async { self.fitPanel() }
        updateStatusIcon()
        notifyIfNeeded()
    }

    // MARK: Notifications

    var notified: [String: Date] = [:]        // group id → last alert (10-min cooldown per app)
    var hotSince: [String: Date] = [:]        // group id → when it went hot and stayed hot
    var lastThermal: ProcessInfo.ThermalState = .nominal

    func setUpNotifications() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let quit = UNNotificationAction(identifier: "quit", title: "Quit", options: [.destructive])
        let show = UNNotificationAction(identifier: "show", title: "Show Ember", options: [])
        c.setNotificationCategories([
            UNNotificationCategory(identifier: "hog", actions: [quit, show], intentIdentifiers: []),
            UNNotificationCategory(identifier: "thermal", actions: [show], intentIdentifiers: []),
        ])
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    @objc func notificationSettings() {
        UNUserNotificationCenter.current().getNotificationSettings { st in
            let undecided = st.authorizationStatus == .notDetermined
            DispatchQueue.main.async {
                if undecided {
                    NSApp.activate(ignoringOtherApps: true)
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                } else {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=local.ember")!)
                }
            }
        }
    }

    /// One line per alert in ~/Library/Logs/Ember.log ("why did it ping me?").
    func logAlert(_ text: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Ember.log")
        let line = ISO8601DateFormatter().string(from: Date()) + "  " + text + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    func post(_ id: String, title: String, body: String, category: String, info: [String: String] = [:]) {
        logAlert("\(title) — \(body)")
        let n = UNMutableNotificationContent()
        n.title = title; n.body = body; n.categoryIdentifier = category
        n.sound = .default; n.userInfo = info
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: n, trigger: nil))
    }

    func notifyIfNeeded() {
        let now = Date()
        notified = notified.filter { now.timeIntervalSince($0.value) < 600 }
        // Hot timer with hysteresis: starts when the average crosses the line, and only resets
        // once it drops clearly below it, so a brief dip doesn't restart the countdown.
        var still: [String: Date] = [:]
        for g in store.snap.groups where !g.isProtected {
            if let t = hotSince[g.id], g.heat >= hotThreshold - 10 { still[g.id] = t }
            else if g.isHot { still[g.id] = now }
        }
        hotSince = still
        for g in store.snap.groups where !g.isProtected {
            guard let since = hotSince[g.id], now.timeIntervalSince(since) >= Pref.alertDelay else { continue }
            if let t = notified[g.id], now.timeIntervalSince(t) < 600 { continue }
            notified[g.id] = now
            let mins = Int(now.timeIntervalSince(since) / 60)
            var body = mins >= 1 ? "Using \(Int(g.heat))% CPU for \(mins) min" : "Using \(Int(g.heat))% CPU for \(Int(now.timeIntervalSince(since))) s"
            if let w = store.snap.battery?.watts { body += String(format: " — battery draining at %.0f W", w) }
            post("hog-\(g.id)", title: "\(g.name) is running hot", body: body + ".", category: "hog", info: ["group": g.id])
        }
        let th = store.snap.thermal
        if th.rawValue >= ProcessInfo.ThermalState.serious.rawValue, th.rawValue > lastThermal.rawValue {
            let top = store.snap.groups.first { !$0.isProtected }
            post("thermal", title: th == .critical ? "Your Mac is overheating" : "Your Mac is getting hot",
                 body: top.map { "Biggest load right now: \($0.name) at \(Int($0.cpu))% CPU." } ?? "macOS is slowing things down to cool off.",
                 category: "thermal")
        }
        lastThermal = th
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let action = r.actionIdentifier
        let gid = r.notification.request.content.userInfo["group"] as? String
        Task { @MainActor in
            if action == "quit", let gid, let g = self.store.snap.groups.first(where: { $0.id == gid }) {
                self.store.stop(g)
            }
            self.setVisible(true)   // widget stays on the desktop; this just makes sure it isn't hidden
            done()
        }
    }

    func updateStatusIcon() {
        let hot = store.hogs.first
        let thermalBad = store.snap.thermal == .serious || store.snap.thermal == .critical
        let img = NSImage(systemSymbolName: hot != nil || thermalBad ? "flame.fill" : "flame", accessibilityDescription: "Ember")!
        if let hot {
            let c = NSColor(heatColor(max(hot.heat, thermalBad ? 150 : 0)))
            status.button?.image = img.withSymbolConfiguration(.init(paletteColors: [c]))
            status.button?.toolTip = "\(hot.name) is using \(Int(hot.heat))% CPU"
        } else {
            img.isTemplate = !thermalBad
            status.button?.image = thermalBad ? img.withSymbolConfiguration(.init(paletteColors: [.systemOrange])) : img
            status.button?.toolTip = thermalBad ? "Mac is running hot" : "Ember — all calm"
        }
    }

    @objc func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu(); return }
        setVisible(!panel.isVisible)
    }

    func showMenu() {
        let m = NSMenu()
        for g in store.snap.groups.prefix(3) {
            let it = NSMenuItem(title: String(format: "%@ — %.0f%%", g.name, g.cpu), action: nil, keyEquivalent: "")
            it.isEnabled = false; m.addItem(it)
        }
        m.addItem(.separator())
        m.addItem(item(panel.isVisible ? "Hide Widget" : "Show Widget", #selector(toggleWidget)))
        let alert = NSMenuItem(title: "Alert After", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (label, secs) in [("30 seconds", 30.0), ("1 minute", 60), ("2 minutes", 120), ("5 minutes", 300)] {
            let i = item(label, #selector(setAlertDelay(_:)), on: Pref.alertDelay == secs)
            i.representedObject = secs
            sub.addItem(i)
        }
        alert.submenu = sub
        m.addItem(alert)
        m.addItem(item("Notifications…", #selector(notificationSettings)))
        m.addItem(item("Launch at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        m.addItem(item("Open Activity Monitor", #selector(openAM)))
        m.addItem(.separator())
        m.addItem(item("Quit Ember", #selector(NSApplication.terminate(_:)), key: "q"))
        status.menu = m
        status.button?.performClick(nil)
        status.menu = nil
    }

    func item(_ t: String, _ a: Selector, on: Bool = false, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: t, action: a, keyEquivalent: key)
        i.target = a == #selector(NSApplication.terminate(_:)) ? NSApp : self
        i.state = on ? .on : .off
        return i
    }

    @objc func setAlertDelay(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? Double { Pref.alertDelay = v }
    }
    @objc func toggleWidget() { setVisible(!panel.isVisible) }
    @objc func openAM() { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")) }
    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do { s.status == .enabled ? try s.unregister() : try s.register() }
        catch { NSSound.beep() }
    }
}

@main
struct EmberMain {
    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        app.delegate = d
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
