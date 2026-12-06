import AppKit
import CoreGraphics
import Foundation
import Photos

enum SearchSource {
    case photos
    case folder(URL)
    var logName: String {
        if case .photos = self { return "photos" }; return "folder"
    }
}
enum SearchItem {
    case photo(PHAsset)
    case file(URL)
    var id: String {
        switch self {
        case .photo(let asset): return "photo:" + asset.localIdentifier
        case .file(let url): return "file:" + url.path
        }
    }
    var date: Date? {
        switch self {
        case .photo(let asset): return asset.creationDate
        case .file(let url):
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            return values?.creationDate ?? values?.contentModificationDate
        }
    }
    var filename: String {
        switch self {
        case .photo(let asset): return PhotosAccess.originalResource(asset)?.originalFilename ?? "照片"
        case .file(let url): return url.lastPathComponent
        }
    }
    var isPhoto: Bool {
        if case .photo = self { return true }; return false
    }
    func load(maxSide: Int, cloud: Bool, token: CancelFlag, quality: PhotoLoadQuality = .detail) -> LoadResult {
        if token.isCancelled { return .failure(.cancelled) }
        switch self {
        case .photo(let asset): return PhotosAccess.load(asset, maxSide: maxSide, quality: quality, allowCloud: cloud, token: token)
        case .file(let url):
            guard let image = ImageFiles.load(url, maxSide: maxSide) else { return .failure(.unreadable) }
            return .image(image)
        }
    }
}

// Retain the lazy Photos fetch result, not a separate array of all asset objects.
private enum SearchInventory {
    case photos(PHFetchResult<PHAsset>)
    case files([URL])
    var count: Int {
        switch self {
        case .photos(let assets): return assets.count
        case .files(let urls): return urls.count
        }
    }
    func item(at index: Int) -> SearchItem {
        switch self {
        case .photos(let assets): return .photo(assets.object(at: index))
        case .files(let urls): return .file(urls[index])
        }
    }
}

struct Candidate: Identifiable {
    let item: SearchItem
    var thumb: CGImage
    var match: LMMatch
    var pixelWidth: Int
    var pixelHeight: Int
    var name: String
    var date: Date?
    var refined = false
    var usedHighResolution = false
    var id: String { item.id }
    #if PHOTOMATCH_FAST
    var visionDistance: Float?
    var priority: Float {
        let bonus = visionDistance.map { max(0, 0.65 - max(0, $0) * 0.035) } ?? 0
        return max(0, match.loss - bonus)
    }
    var similarity: Float { 100 * exp(-priority / 28) }
    #else
    var priority: Float { match.loss }
    var similarity: Float { match.similarity }
    #endif
}
enum SearchPhase: String {
    case preparing, scanning, refining, completed, stopped, failed
}
struct SearchSnapshot {
    var phase: SearchPhase = .preparing
    var total = 0
    var processed = 0
    var compared = 0
    var cloudSkipped = 0
    var otherSkipped = 0
    var detailTotal = 0
    var detailProcessed = 0
    var candidates: [Candidate] = []
    var revision = 0
    var message: String? = nil
    var pace = PaceDecision.normal
    var resources: ResourceSample? = nil
}

/// Updates are serialized by the search engine.
private final class ScanReporter {
    private var state = SearchSnapshot(phase: .preparing, message: "正在检查系统负载…")
    private var best: [Candidate] = []
    private let limit: Int
    private var lastPublish = -Double.infinity
    private var lastLog = -Double.infinity
    private let logger: LocalDiagnostics
    private let onUpdate: (SearchSnapshot) -> Void
    private var readSum: Double = 0
    private var readCount = 0
    private var readMax: Double = 0
    private var slowReads = 0
    private var matchSum: Double = 0
    private var matchCount = 0

    init(limit: Int, logger: LocalDiagnostics, onUpdate: @escaping (SearchSnapshot) -> Void) {
        self.limit = limit; self.logger = logger; self.onUpdate = onUpdate
        publish(force: true)
    }
    func beginScan(total: Int, workers: Int) {
        state.total = total; state.phase = .scanning; state.message = nil
        logger.log("scan_start total=\(total) maxWorkers=\(workers) thumbnailPx=\(SearchEngine.scanSide)", flush: true)
        publish(force: true)
    }
    func updatePace(_ pace: PaceDecision, sample: ResourceSample?) {
        let changed = pace != state.pace
        state.pace = pace; state.resources = sample
        publish(force: changed)
    }
    func recordRead(_ elapsed: Double) {
        readSum += elapsed; readCount += 1; readMax = max(readMax, elapsed)
        if elapsed >= 1.0 {
            slowReads += 1
            logger.log(String(format: "slow_read phase=%@ elapsedMs=%.0f", state.phase.rawValue, elapsed * 1000))
        }
    }
    func recordMatch(_ elapsed: Double) {
        matchSum += elapsed; matchCount += 1
    }
    func add(_ candidate: Candidate?, failure: ImageFailure? = nil) {
        state.processed += 1
        if let candidate {
            state.compared += 1
            if best.count < limit || candidate.priority < (best.last?.priority ?? .infinity) {
                best.append(candidate)
                sortBest()
                if best.count > limit { best.removeLast() }
            }
        } else if failure == .unavailableInCloud { state.cloudSkipped += 1 }
        else { state.otherSkipped += 1 }
        publish()
    }
    private func sortBest() {
        best.sort { $0.priority == $1.priority ? $0.id < $1.id : $0.priority < $1.priority }
    }
    func beginRefine(workers: Int) -> [Candidate] {
        state.phase = .refining
        state.detailTotal = best.count
        logger.log("refine_start count=\(best.count) maxWorkers=\(workers) detailPx=\(SearchEngine.refineSide)", flush: true)
        publish(force: true)
        return best
    }
    func refine(_ candidate: Candidate) {
        state.detailProcessed += 1
        if let index = best.firstIndex(where: { $0.id == candidate.id }) {
            best[index] = candidate; sortBest()
        }
        publish()
    }
    func finish(_ phase: SearchPhase, message: String? = nil) {
        state.phase = phase
        state.message = message
        if state.pace.level != .stopped { state.pace = .normal }
        logger.log("search_end phase=\(phase.rawValue) total=\(state.total) processed=\(state.processed) compared=\(state.compared) cloudSkipped=\(state.cloudSkipped) otherSkipped=\(state.otherSkipped) refined=\(state.detailProcessed)", flush: true)
        publish(force: true, forceLog: true)
    }
    private func publish(force: Bool = false, forceLog: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if forceLog || now - lastLog >= 8 {
            lastLog = now
            let avgRead = readCount == 0 ? 0 : readSum * 1000 / Double(readCount)
            let avgMatch = matchCount == 0 ? 0 : matchSum * 1000 / Double(matchCount)
            let timing = String(format: "meanReadMs=%.1f maxReadMs=%.1f slowReads=%d meanMatchMs=%.2f", avgRead, readMax*1000, slowReads, avgMatch)
            logger.log("progress phase=\(state.phase.rawValue) processed=\(state.processed)/\(state.total) compared=\(state.compared) skippedCloud=\(state.cloudSkipped) skippedOther=\(state.otherSkipped) refined=\(state.detailProcessed)/\(state.detailTotal) pace=\(state.pace.level.rawValue) \(timing) \(state.resources?.logFields ?? "resources=pending")", flush: true)
        }
        guard force || now - lastPublish >= (SearchEngine.usesParallelScan ? 0.25 : 0.9) else { return }
        lastPublish = now
        state.revision += 1
        var snapshot = state
        snapshot.candidates = Array(best.prefix(20))
        onUpdate(snapshot)
    }
}

enum SearchEngine {
    static let scanSide = 256
    #if PHOTOMATCH_FAST
    static let usesParallelScan = true
    static let refineSide = 768
    static let shortlistSize = 64
    #else
    static let usesParallelScan = false
    static let refineSide = 640
    static let shortlistSize = 48
    #endif

    private static func discover(_ source: SearchSource, token: CancelFlag) -> SearchInventory {
        switch source {
        case .photos:
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            opts.includeAllBurstAssets = true
            return .photos(PHAsset.fetchAssets(with: .image, options: opts))
        case .folder(let folder):
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
            guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return .files([]) }
            var items: [URL] = []
            while let url = enumerator.nextObject() as? URL {
                if token.isCancelled { break }
                guard ImageFiles.supportedExtensions.contains(url.pathExtension.lowercased()),
                    let values = try? url.resourceValues(forKeys: Set(keys)),
                    values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                items.append(url)
            }
            return .files(items)
        }
    }

    static func run(reference: CGImage, source: SearchSource, allowCloud: Bool, token: CancelFlag,
                    syntheticFolderTest: Bool = false, onUpdate: @escaping (SearchSnapshot) -> Void) {
        let logger = LocalDiagnostics.shared
        // Only the explicitly named folder-only regression CLI bypasses pacing.
        let bypass = syntheticFolderTest && source.logName == "folder"
        let workers = usesParallelScan ? min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2)) : 1
        let refineWorkers = min(workers, 3)
        let profile = usesParallelScan ? "fast" : "lowImpact"
        logger.log("search_begin source=\(source.logName) cloudDownload=\(allowCloud) workers=\(workers) profile=\(profile) syntheticTest=\(bypass)", flush: true)
        let reporter = ScanReporter(limit: shortlistSize, logger: logger, onUpdate: onUpdate)
        let reportingLock = NSLock()
        let pacer = usesParallelScan ? nil : ScanPacer(token: token, logger: logger, syntheticTest: bypass)
        func wait(_ detail: Bool) -> Bool {
            if let pacer {
                return pacer.waitForSlot(detail: detail) { decision, sample in reporter.updatePace(decision, sample: sample) }
            }
            while token.isPaused && !token.isCancelled { Thread.sleep(forTimeInterval: 0.05) }
            return !token.isCancelled
        }
        func stop() {
            reporter.finish(.stopped, message: pacer?.stopReason ?? "已停止搜索，保留当前候选。")
        }

        guard wait(false) else { stop(); return }
        guard let query = MatchQuery(image: reference) else {
            reporter.finish(.failed, message: "无法提取参考图的特征，请尝试其他图片。")
            return
        }
        let items = discover(source, token: token)
        pacer?.completedSlot()
        if token.isCancelled { stop(); return }
        reporter.beginScan(total: items.count, workers: workers)

        let quality: PhotoLoadQuality = usesParallelScan ? .detail : .thumbnail
        process(count: items.count, workers: workers) { index in
            guard wait(false) else { return false }
            autoreleasepool {
                let item = items.item(at: index)
                let readStart = ProcessInfo.processInfo.systemUptime
                let loaded = item.load(maxSide: scanSide, cloud: allowCloud, token: token, quality: quality)
                let readElapsed = ProcessInfo.processInfo.systemUptime - readStart
                reportingLock.withLock { reporter.recordRead(readElapsed) }
                guard !token.isCancelled else { return }
                switch loaded {
                case .failure(let reason):
                    reportingLock.withLock { reporter.add(nil, failure: reason) }
                case .image(let payload):
                    guard let raster = Raster(image: payload.image, maxSide: scanSide),
                        let preview = raster.image() else {
                        reportingLock.withLock { reporter.add(nil, failure: .unreadable) }
                        return
                    }
                    let matchStart = ProcessInfo.processInfo.systemUptime
                    let match = query.scan(raster)
                    let matchElapsed = ProcessInfo.processInfo.systemUptime - matchStart
                    let candidate: Candidate?
                    if match.valid && !token.isCancelled {
                        candidate = Candidate(item: item, thumb: preview, match: match,
                            pixelWidth: payload.pixelWidth, pixelHeight: payload.pixelHeight,
                            name: item.isPhoto ? "照片" : item.filename, date: item.date)
                    } else { candidate = nil }
                    reportingLock.withLock {
                        reporter.recordMatch(matchElapsed)
                        if !token.isCancelled { reporter.add(candidate, failure: .unreadable) }
                    }
                }
            }
            pacer?.completedSlot()
            return !token.isCancelled
        }
        guard !token.isCancelled else { stop(); return }

        let shortlist = reporter.beginRefine(workers: refineWorkers)
        #if PHOTOMATCH_FAST
        let vision = shortlist.isEmpty ? nil : VisionComparison(image: reference)
        #endif
        process(count: shortlist.count, workers: refineWorkers) { index in
            guard wait(true) else { return false }
            autoreleasepool {
                var candidate = shortlist[index]
                var preciseImage = candidate.thumb
                let readStart = ProcessInfo.processInfo.systemUptime
                if case .image(let payload) = candidate.item.load(maxSide: refineSide, cloud: allowCloud, token: token, quality: .detail) {
                    preciseImage = payload.image
                    candidate.usedHighResolution = max(preciseImage.width, preciseImage.height) > scanSide
                }
                let readElapsed = ProcessInfo.processInfo.systemUptime - readStart
                reportingLock.withLock { reporter.recordRead(readElapsed) }
                guard !token.isCancelled else { return }
                if let raster = Raster(image: preciseImage, maxSide: refineSide) {
                    let matchStart = ProcessInfo.processInfo.systemUptime
                    let match = query.refine(raster, previous: candidate.match)
                    let matchElapsed = ProcessInfo.processInfo.systemUptime - matchStart
                    reportingLock.withLock { reporter.recordMatch(matchElapsed) }
                    if match.valid {
                        candidate.match = match
                        candidate.refined = true
                        #if PHOTOMATCH_FAST
                        if let vision, match.loss < 34, !token.isCancelled {
                            candidate.visionDistance = vision.distance(image: preciseImage, rect: match.rect)
                        }
                        #endif
                    }
                }
                candidate.name = candidate.item.filename
                guard !token.isCancelled else { return }
                reportingLock.withLock { reporter.refine(candidate) }
            }
            pacer?.completedSlot()
            return !token.isCancelled
        }
        if token.isCancelled { stop() }
        else { reporter.finish(.completed) }
    }

    private static func process(count: Int, workers: Int, operation: (Int) -> Bool) {
        guard count > 0 else { return }
        if workers == 1 {
            for index in 0..<count {
                if !operation(index) { return }
            }
            return
        }
        let lock = NSLock()
        var next = 0
        DispatchQueue.concurrentPerform(iterations: min(workers, count)) { _ in
            while let index = lock.withLock({ () -> Int? in
                guard next < count else { return nil }
                defer { next += 1 }
                return next
            }) {
                if !operation(index) { return }
            }
        }
    }
}
