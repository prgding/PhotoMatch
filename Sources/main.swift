import AppKit
import Foundation
import CoreGraphics
import SwiftUI

// Folder-only commands for regression tests and optional advanced use. These entrypoints
// never request Photos access. The normal GUI always uses the conservative pacing policy.
let args = CommandLine.arguments
if args.count == 4 && (args[1] == "--match-folder" || args[1] == "--match-folder-test") {
    let referenceURL = URL(fileURLWithPath: args[2])
    let folderURL = URL(fileURLWithPath: args[3], isDirectory: true)
    guard let reference = ImageFiles.load(referenceURL, maxSide: 2048)?.image else {
        fputs("Cannot load the reference image.\n", stderr); exit(2)
    }
    let started = Date()
    SearchEngine.run(reference: reference, source: .folder(folderURL), allowCloud: false, token: CancelFlag(),
                     syntheticFolderTest: args[1] == "--match-folder-test") { snapshot in
        if snapshot.phase == .completed || snapshot.phase == .stopped || snapshot.phase == .failed {
            let rows = snapshot.candidates.map { c -> [String: Any] in
                ["filename": c.name, "id": c.id, "loss": c.priority, "similarity": c.similarity,
                 "rect": [c.match.x, c.match.y, c.match.width, c.match.height],
                 "refined": c.refined, "width": c.pixelWidth, "height": c.pixelHeight]
            }
            let report: [String: Any] = ["phase": snapshot.phase.rawValue, "total": snapshot.total,
                "compared": snapshot.compared, "skipped": snapshot.otherSkipped,
                "elapsedSeconds": Date().timeIntervalSince(started), "results": rows]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
                let string = String(data: data, encoding: .utf8) { print(string) }
        }
    }
    LocalDiagnostics.shared.flushPending(timeout: 1.0)
} else if args.count == 4 && args[1] == "--match-one" {
    guard let ref = ImageFiles.load(URL(fileURLWithPath: args[2]), maxSide: 2048)?.image,
        let source = ImageFiles.load(URL(fileURLWithPath: args[3]), maxSide: SearchEngine.refineSide)?.image,
        let q = MatchQuery(image: ref), let low = Raster(image: source, maxSide: SearchEngine.scanSide),
        let high = Raster(image: source, maxSide: SearchEngine.refineSide) else { exit(2) }
    let t = Date()
    let first = q.scan(low)
    let mid = Date()
    let final = q.refine(high, previous: first)
    let report: [String:Any] = ["initialLoss":first.loss,"loss":final.loss,"similarity":final.similarity,
       "rect":[final.x,final.y,final.width,final.height],"scanMs":mid.timeIntervalSince(t)*1000,"refineMs":Date().timeIntervalSince(mid)*1000]
    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
       let string = String(data: data, encoding: .utf8) { print(string) }
} else if args.count == 2 && args[1] == "--guard-self-test" {
    func sample(_ load: Double?, thermal: ProcessInfo.ThermalState = .nominal,
                pressure: MemoryPressureLevel = .normal, mem: Double = 90) -> ResourceSample {
        ResourceSample(cores: 8, load: load, thermal: thermal, pressure: pressure, footprintMiB: mem, appCPU: 5)
    }
    let paused = SafetyRules.decide(sample(18), previous: .normal)
    let cases: [(String, ResourceSample, PaceDecision, PaceLevel)] = [
        ("normal",sample(2),.normal,.normal),
        ("busy slows",sample(9),.normal,.slow),
        ("high load pauses",sample(18),.normal,.paused),
        ("pause hysteresis",sample(12),paused,.paused),
        ("load recovers",sample(4),paused,.normal),
        ("warm slows",sample(2,thermal:.fair),.normal,.slow),
        ("hot pauses",sample(2,thermal:.serious),.normal,.paused),
        ("critical heat stops",sample(2,thermal:.critical),.normal,.stopped),
        ("memory warning slows",sample(2,pressure:.warning),.normal,.slow),
        ("critical memory stops",sample(2,pressure:.critical),.normal,.stopped),
        ("large footprint slows",sample(2,mem:450),.normal,.slow),
        ("footprint ceiling stops",sample(2,mem:800),.normal,.stopped),
        ("missing load fallback",sample(nil),.normal,.normal)
    ]
    var count = 0
    for (name,input,previous,expected) in cases {
        let got = SafetyRules.decide(input, previous: previous)
        guard got.level == expected else {
            fputs("FAILED: \(name), expected \(expected), got \(got.level)\n", stderr); exit(3)
        }
        count += 1
    }
    let token = CancelFlag()
    let pacer = ScanPacer(token: token, logger: LocalDiagnostics.shared, syntheticTest: true)
    token.setPaused(true)
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.18) { token.setPaused(false) }
    var sawPaused = false
    let start = ProcessInfo.processInfo.systemUptime
    guard pacer.waitForSlot(detail: false, update: { decision, _ in if decision.reason == "manual" { sawPaused = true } }),
          sawPaused, ProcessInfo.processInfo.systemUptime - start >= 0.15 else {
        fputs("FAILED: manual pause/resume\n", stderr); exit(3)
    }
    count += 1
    token.cancel()
    guard !pacer.waitForSlot(detail: false, update: { _,_ in }) else {
        fputs("FAILED: cancellation\n", stderr); exit(3)
    }
    count += 1
    LocalDiagnostics.shared.log("guard_self_test passed=\(count)", flush: true)
    LocalDiagnostics.shared.flushPending(timeout: 1.0)
    print("PASS: \(count) resource guard, pause/resume and cancellation checks")
} else {
    PhotoMatchApp.main()
}
