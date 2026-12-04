import Foundation

/// The scriptable fake agent (`AlloyFakeACP`), which the test target depends on so SwiftPM always builds it.
let fakeAgentPath: String = {
    let beside = Bundle.allBundles.first { $0.bundleURL.pathExtension == "xctest" }
        .map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("AlloyFakeACP").path }
    if let beside, FileManager.default.isExecutableFile(atPath: beside) { return beside }
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return root.appendingPathComponent(".build/debug/AlloyFakeACP").path
}()
