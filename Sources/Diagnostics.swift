import Foundation
import Darwin

/// A small, private local log. Never record photo names, paths, identifiers, image bytes
/// or exception descriptions that might include them.
final class LocalDiagnostics: @unchecked Sendable {
    static let shared = LocalDiagnostics()
    static let directory: URL = {
        let args = CommandLine.arguments
        // The override is only for the explicit synthetic/folder test entrypoint.
        if (args.contains("--match-folder-test") || args.contains("--match-folder") || args.contains("--guard-self-test")),
           let path = ProcessInfo.processInfo.environment["PHOTOMATCH_LOG_DIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/PhotoMatch", isDirectory: true)
    }()
    let fileURL: URL?
    private let queue = DispatchQueue(label: "local.photomatch.log", qos: .utility)
    private let handle: FileHandle?
    private let formatter = ISO8601DateFormatter()
    private var bytesWritten = 0
    private let maxBytes = 512 * 1024

    private init() {
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .current
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        let name = "PhotoMatch-" + df.string(from: Date()) + "-" + String(UUID().uuidString.prefix(8)) + ".log"
        let url = Self.directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                fileURL = nil; handle = nil; return
            }
            handle = try FileHandle(forWritingTo: url)
            fileURL = url
        } catch {
            fileURL = nil; handle = nil
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1.0"
        log("session_start version=\(version) cores=\(ProcessInfo.processInfo.activeProcessorCount) memoryMiB=\(ProcessInfo.processInfo.physicalMemory / 1_048_576) privacy=aggregate_only", flush: true)
    }

    func log(_ message: String, flush: Bool = false) {
        let time = Date()
        let safe = message.replacingOccurrences(of: "\n", with: " ")
        // Never make the UI or the cancellation path wait on disk I/O.
        queue.async { [self] in
            guard let handle, bytesWritten < maxBytes else { return }
            let entry = "\(formatter.string(from: time)) \(safe)\n"
            guard let data = entry.data(using: .utf8) else { return }
            do {
                try handle.write(contentsOf: data)
                bytesWritten += data.count
                if flush { try handle.synchronize() }
            } catch { bytesWritten = maxBytes }
        }
    }
    func flushPending(timeout: TimeInterval = 0.20) {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            try? handle?.synchronize()
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }
    deinit { try? handle?.close() }
}

enum MemoryPressureLevel: String {
    case normal, warning, critical
}
struct ResourceSample {
    let cores: Int
    let load: Double?
    let thermal: ProcessInfo.ThermalState
    let pressure: MemoryPressureLevel
    let footprintMiB: Double?
    let appCPU: Double?
    var thermalName: String {
        switch thermal {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
    var logFields: String {
        let loadText = load.map { String(format: "%.2f", $0) } ?? "unavailable"
        let memText = footprintMiB.map { String(format: "%.1f", $0) } ?? "unavailable"
        let cpuText = appCPU.map { String(format: "%.1f", $0) } ?? "unavailable"
        return "load1=\(loadText) cores=\(cores) thermal=\(thermalName) memoryPressure=\(pressure.rawValue) appFootprintMiB=\(memText) appCPUPercentOneCore=\(cpuText)"
    }
}

final class ResourceMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var pressure: MemoryPressureLevel = .normal
    private var criticalObserved = false
    private let onCritical: (() -> Void)?
    private let source: DispatchSourceMemoryPressure
    private var previousCPU: (time: TimeInterval, cpu: Double)?
    private let logger: LocalDiagnostics
    init(logger: LocalDiagnostics, onCritical: (() -> Void)? = nil) {
        self.logger = logger
        self.onCritical = onCritical
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                         queue: DispatchQueue(label: "local.photomatch.pressure", qos: .utility))
        source.setEventHandler { [weak self] in self?.handlePressure() }
        source.resume()
    }
    deinit { source.cancel() }

    private func handlePressure() {
        let event = source.data
        let value: MemoryPressureLevel = event.contains(.critical) ? .critical : (event.contains(.warning) ? .warning : .normal)
        lock.lock()
        let changed = pressure != value
        pressure = value
        if value == .critical { criticalObserved = true }
        lock.unlock()
        if value == .critical { onCritical?() }
        if changed { logger.log("memory_pressure changed=\(value.rawValue)", flush: value != .normal) }
    }
    var memoryPressure: MemoryPressureLevel {
        lock.lock(); defer { lock.unlock() }; return pressure
    }

    var hadCriticalPressure: Bool { lock.lock(); defer { lock.unlock() }; return criticalObserved }

    func sample() -> ResourceSample {
        let uptime = ProcessInfo.processInfo.systemUptime
        var loadValues = [Double](repeating: 0, count: 3)
        let loadCount = loadValues.withUnsafeMutableBufferPointer { getloadavg($0.baseAddress, Int32($0.count)) }
        let load = loadCount > 0 && loadValues[0].isFinite && loadValues[0] >= 0 ? loadValues[0] : nil

        var usage = rusage()
        var cpuPercent: Double?
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            let total = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000 +
                        Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
            if let previousCPU, uptime - previousCPU.time > 0.01 {
                cpuPercent = max(0, (total - previousCPU.cpu) * 100 / (uptime - previousCPU.time))
            }
            previousCPU = (uptime, total)
        }

        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : nil

        return ResourceSample(cores: max(1, ProcessInfo.processInfo.activeProcessorCount),
                              load: load, thermal: ProcessInfo.processInfo.thermalState,
                              pressure: memoryPressure, footprintMiB: footprint, appCPU: cpuPercent)
    }
}

enum PaceLevel: String { case normal, slow, paused, stopped }
struct PaceDecision: Equatable {
    let level: PaceLevel
    let reason: String
    let message: String?
    static let normal = PaceDecision(level: .normal, reason: "normal", message: nil)
}
struct SafetyRules {
    // A load average is not a CPU percentage; use broad thresholds and hysteresis.
    static func decide(_ sample: ResourceSample, previous: PaceDecision) -> PaceDecision {
        if sample.pressure == .critical {
            return PaceDecision(level: .stopped, reason: "critical_memory_pressure",
                                message: "系统内存压力严重，已自动停止搜索，保留当前候选。")
        }
        if let footprint = sample.footprintMiB, footprint >= 768 {
            return PaceDecision(level: .stopped, reason: "app_memory_limit",
                                message: "应用内存占用超过 768 MB，已自动停止搜索，保留当前候选。")
        }
        if sample.thermal == .critical {
            return PaceDecision(level: .stopped, reason: "critical_thermal",
                                message: "Mac 温度压力严重，已自动停止搜索。")
        }
        if sample.thermal == .serious {
            return PaceDecision(level: .paused, reason: "thermal",
                                message: "Mac 温度压力较高，已自动暂停，恢复后继续。")
        }
        if let load = sample.load {
            let coreCount = Double(sample.cores)
            let wasPausedForLoad = previous.level == .paused && previous.reason == "high_load"
            if load >= coreCount * 2.0 || (wasPausedForLoad && load >= coreCount * 1.25) {
                return PaceDecision(level: .paused, reason: "high_load",
                                    message: "系统负载较高，已自动暂停。负载恢复后会自动继续。")
            }
        }
        if sample.pressure == .warning {
            return PaceDecision(level: .slow, reason: "memory_warning", message: "系统内存压力较高，已进一步降低扫描速度。")
        }
        if let footprint = sample.footprintMiB, footprint >= 420 {
            return PaceDecision(level: .slow, reason: "app_memory", message: "应用内存占用偏高，已进一步降低扫描速度。")
        }
        if sample.thermal == .fair {
            return PaceDecision(level: .slow, reason: "warm", message: "Mac 温度压力有所增加，正在降低扫描速度。")
        }
        if let load = sample.load, load >= Double(sample.cores) {
            return PaceDecision(level: .slow, reason: "busy", message: "系统比较繁忙，正在降低扫描速度。")
        }
        return .normal
    }
}

/// Only one scan request is in flight. This guard inserts an idle interval between
/// every photo, checks system state at least once per second and never busy-waits.
final class ScanPacer {
    private let token: CancelFlag
    private let monitor: ResourceMonitor
    private let logger: LocalDiagnostics
    private let syntheticTest: Bool
    private var previousDecision = PaceDecision.normal
    private var displayedDecision = PaceDecision.normal
    private var lastStart: TimeInterval?
    private var lastFinish: TimeInterval?
    private var lastSampleAt = -Double.infinity
    private(set) var sample: ResourceSample?
    private var storedStopReason: String?
    var stopReason: String? {
        storedStopReason ?? (monitor.hadCriticalPressure ? "系统内存压力严重，已自动停止搜索，保留当前候选。" : nil)
    }

    init(token: CancelFlag, logger: LocalDiagnostics, syntheticTest: Bool = false) {
        self.token = token; self.logger = logger; self.syntheticTest = syntheticTest
        monitor = ResourceMonitor(logger: logger, onCritical: { token.cancel() })
    }
    func completedSlot() { lastFinish = ProcessInfo.processInfo.systemUptime }

    func waitForSlot(detail: Bool, update: (PaceDecision, ResourceSample?) -> Void) -> Bool {
        while !token.isCancelled {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastSampleAt >= 1 || sample == nil || sample?.pressure != monitor.memoryPressure {
                sample = monitor.sample(); lastSampleAt = now
                if let sample, !syntheticTest { previousDecision = SafetyRules.decide(sample, previous: previousDecision) }
            }
            var decision = previousDecision
            if decision.level == .stopped {
                storedStopReason = decision.message
                logger.log("safety_stop reason=\(decision.reason) \(sample?.logFields ?? "")", flush: true)
                update(decision, sample)
                token.cancel()
                return false
            }
            if token.isPaused && decision.level != .stopped {
                decision = PaceDecision(level: .paused, reason: "manual", message: "已手动暂停，点击继续恢复搜索。")
            }
            if decision.level != displayedDecision.level || decision.reason != displayedDecision.reason {
                logger.log("pace_update mode=\(decision.level.rawValue) reason=\(decision.reason) \(sample?.logFields ?? "")", flush: true)
                displayedDecision = decision
            }
            update(decision, sample)
            if decision.level == .paused {
                Thread.sleep(forTimeInterval: 0.35)
                continue
            }
            // The bypass is ONLY used by the folder-only regression test CLI.
            if syntheticTest { lastStart = now; return true }
            let slow = decision.level == .slow
            let interval: Double = detail ? (slow ? 0.85 : 0.32) : (slow ? 0.38 : 0.12)
            let idle: Double = detail ? (slow ? 0.40 : 0.15) : (slow ? 0.19 : 0.06)
            let target = max((lastStart ?? now-interval) + interval, (lastFinish ?? now-idle) + idle)
            let remaining = target - now
            if remaining <= 0 { lastStart = now; return true }
            Thread.sleep(forTimeInterval: min(0.10, remaining))
        }
        return false
    }
}
