import XCTest
import Darwin
@testable import DeletionSafety

final class ProcessCrashTests: XCTestCase {
    // The parent launches only this test in a separate process, then kills it at
    // the first backend write boundary after the durable request intent exists.
    func testCrashChild() async throws {
        guard ProcessInfo.processInfo.environment["IMMIBRIDGE_CRASH_CHILD"] == "1",
              let path = ProcessInfo.processInfo.environment["IMMIBRIDGE_CRASH_STATE"] else { return }
        let engine = try DeletionSafetyController(store:DeletionSafetyFileStore(url:URL(fileURLWithPath:path)))
        let now = Date()
        let observed = DeletionSafetyTests().input(now:now)
        try await engine.setEnabled(true)
        let plan = try await engine.preview(observed,now:now)
        let backend = FakeDeletionBackend(observed)
        await backend.setHook {
            _ = kill(getpid(),SIGKILL)
            while true { pause() }
        }
        try await engine.execute(planID:plan.id,backend:backend)
        XCTFail("child survived the crash boundary")
    }

    func testAbruptProcessDeathRetainsIntentAndBlocksAutomaticResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ib-crash-" + UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let file = root.appendingPathComponent("safety.json")
        let process = Process()
        process.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
        process.arguments = ["-XCTest","DeletionSafetyTests.ProcessCrashTests/testCrashChild",Bundle(for:ProcessCrashTests.self).bundlePath]
        var environment = ProcessInfo.processInfo.environment
        environment["IMMIBRIDGE_CRASH_CHILD"] = "1";environment["IMMIBRIDGE_CRASH_STATE"] = file.path
        let sanitizer = Bundle(for:ProcessCrashTests.self).bundleURL.appendingPathComponent("Contents/Frameworks/libclang_rt.tsan_osx_dynamic.dylib")
        if FileManager.default.fileExists(atPath:sanitizer.path) {environment["DYLD_INSERT_LIBRARIES"] = sanitizer.path}
        process.environment = environment
        let output = Pipe();process.standardOutput = output;process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile();process.waitUntilExit()
        XCTAssertEqual(process.terminationReason,.uncaughtSignal,String(decoding:data,as:UTF8.self))
        XCTAssertEqual(process.terminationStatus,SIGKILL,String(decoding:data,as:UTF8.self))
        let store = try DeletionSafetyFileStore(url:file)
        let before = try store.load()
        XCTAssertEqual(before.operations.count,1);XCTAssertEqual(before.operations.first?.status,.requested)
        let restarted = try DeletionSafetyController(store:store), after = await restarted.snapshot()
        XCTAssertFalse(after.enabled);XCTAssertNotNil(after.pausedReason)
        XCTAssertNil(after.approval)
        let encoder = JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(after.operations),try encoder.encode(before.operations))
        try await restarted.setEnabled(true)
        let now = Date()
        do {_ = try await restarted.preview(DeletionSafetyTests().input(now:now),now:now);XCTFail("unconfirmed crash request was bypassed")}
        catch {XCTAssertEqual(error as? DeletionSafetyError,.uncertainOperation)}
    }
}
