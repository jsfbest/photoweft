import Foundation

@main struct MirrorChecks {
    static func main() throws {
        let root = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent("mirror-checks")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        var failures = 0;var checks = 0
        func check(_ name:String,_ value:Bool) {checks += 1;print("[\(value ? "PASS":"FAIL")] Mirror: \(name)");if !value {failures += 1}}
        func fixture(_ name:String) throws -> (URL,URL,ManifestStore) {
            let source = root.appendingPathComponent(name+"-source"),dest = root.appendingPathComponent(name+"-dest")
            try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
            try FileManager.default.createDirectory(at:dest,withIntermediateDirectories:true)
            return (source,dest,try ManifestStore(sqliteURL:dest.appendingPathComponent(".immibridge/manifest.sqlite")))
        }
        func run(_ source:URL,_ dest:URL,_ store:ManifestStore,_ state:BackupRunState = .running,dry:Bool = false) -> FileBackupResult {
            FileBackupExporter().run(options:FileBackupOptions(sources:[source],destination:dest,mode:.mirror,dryRun:dry),manifest:store,runId:UUID().uuidString,progress:{event in if case .message(let text) = event,text.hasPrefix("ERROR") {print(text)}},runState:{state})
        }
        for state:BackupRunState in [.running,.paused,.cancelled] {
            let (source,dest,store) = try fixture("missing-\(state)")
            let saved = dest.appendingPathComponent("kept.txt")
            try Data("backup".utf8).write(to:saved)
            try store.upsert(.init(key:"file:kept.txt",relPath:"kept.txt",signature:"old",size:6,mtime:0,lastSeenRunId:"old"))
            try FileManager.default.removeItem(at:source)
            let result = run(source,dest,store,state)
            check("missing source or interrupted run retains backup (\(state))",FileManager.default.fileExists(atPath:saved.path) && result.deletedFiles == 0)
            if state == .running {check("missing source is reported as an error",result.errorCount > 0)}
        }
        let (source,dest,store) = try fixture("healthy")
        let original = source.appendingPathComponent("photo.txt"),saved = dest.appendingPathComponent("photo.txt")
        try Data("original".utf8).write(to:original)
        let first = run(source,dest,store)
        check("complete first scan copies and establishes scope",first.errorCount == 0 && FileManager.default.fileExists(atPath:saved.path))
        let paused = run(source,dest,store,.paused)
        check("pause with valid source cannot clean up",paused.deletedFiles == 0 && FileManager.default.fileExists(atPath:saved.path))
        try FileManager.default.removeItem(at:original)
        let dry = run(source,dest,store,dry:true)
        check("Dry Run never moves backup",dry.deletedFiles == 0 && FileManager.default.fileExists(atPath:saved.path))
        let other = root.appendingPathComponent("other-source")
        try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        let changedScope = run(other,dest,store)
        check("different source cannot clean another scope",changedScope.deletedFiles == 0 && FileManager.default.fileExists(atPath:saved.path))
        let deleted = run(source,dest,store)
        check("verified disappearance moves backup out of active directory",deleted.deletedFiles == 1 && !FileManager.default.fileExists(atPath:saved.path))
        let trash = dest.appendingPathComponent(".immibridge-trash")
        let retained = FileManager.default.enumerator(at:trash,includingPropertiesForKeys:nil)?.allObjects.compactMap {$0 as? URL}.filter {$0.lastPathComponent == "photo.txt"} ?? []
        check("moved backup remains recoverable with original bytes",retained.count == 1 && (try? Data(contentsOf:retained[0])) == Data("original".utf8))
        let legacy = dest.appendingPathComponent("legacy.txt")
        try Data("legacy".utf8).write(to:legacy)
        try store.upsert(.init(key:"file:legacy.txt",relPath:"legacy.txt",signature:"old",size:6,mtime:0,lastSeenRunId:"old"))
        _ = run(source,dest,store)
        check("legacy unscoped manifest entry remains untouched",FileManager.default.fileExists(atPath:legacy.path))
        do {try quarantineMirrorFile(destination:dest,relativePath:"../outside");check("path traversal rejected",false)}
        catch {check("path traversal rejected",true)}
        let escape = root.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to:escape)
        try FileManager.default.createSymbolicLink(at:dest.appendingPathComponent("link.txt"),withDestinationURL:escape)
        do {try quarantineMirrorFile(destination:dest,relativePath:"link.txt");check("symlink escape rejected",false)}
        catch {check("symlink escape rejected",FileManager.default.fileExists(atPath:escape.path))}
        let empty = FileBackupExporter().run(options:.init(sources:[],destination:dest,mode:.mirror),manifest:store,runId:UUID().uuidString,progress:{_ in},runState:{.running})
        check("empty source selection cannot clean up",empty.deletedFiles == 0 && FileManager.default.fileExists(atPath:legacy.path))
        let (vanishing,vanishingDest,vanishingStore) = try fixture("vanishing")
        try Data("backup".utf8).write(to:vanishing.appendingPathComponent("kept.txt"))
        _ = run(vanishing,vanishingDest,vanishingStore)
        let failure = FileBackupExporter().run(options:.init(sources:[vanishing],destination:vanishingDest,mode:.mirror),manifest:vanishingStore,runId:UUID().uuidString,progress:{event in
            if case .fileWillCopy = event {try? FileManager.default.removeItem(at:vanishing)}
        },runState:{.running})
        check("source disappears after scan: report error and keep previous backup",failure.errorCount > 0 && failure.deletedFiles == 0 && FileManager.default.fileExists(atPath:vanishingDest.appendingPathComponent("kept.txt").path))
        let (shared,sharedDest,sharedStore) = try fixture("shared")
        let second = root.appendingPathComponent("shared-second")
        try FileManager.default.createDirectory(at:second,withIntermediateDirectories:true)
        for folder in [shared,second] {try Data("shared bytes".utf8).write(to:folder.appendingPathComponent("shared.txt"))}
        _ = run(shared,sharedDest,sharedStore);_ = run(second,sharedDest,sharedStore)
        try FileManager.default.removeItem(at:shared.appendingPathComponent("shared.txt"))
        let retainedShared = run(shared,sharedDest,sharedStore)
        check("another scope retaining the same path prevents cleanup",retainedShared.deletedFiles == 0 && FileManager.default.fileExists(atPath:sharedDest.appendingPathComponent("shared.txt").path))
        print("Mirror checks: \(checks); failures: \(failures). Temporary synthetic files only; no Photos or network.")
        exit(failures == 0 ? 0:1)
    }
}
