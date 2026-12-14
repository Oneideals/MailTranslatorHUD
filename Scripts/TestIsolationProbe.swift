import Foundation

// This executable is used only by test_isolated.sh, never by the application's targets.
let environment = ProcessInfo.processInfo.environment
let manager = FileManager.default
func fail(_ reason: String) -> Never {
    print("Isolation check failed: \(reason)")
    exit(1)
}
guard let expectedHome = environment["MAILHUD_TEST_HOME"],
      let outsidePath = environment["MAILHUD_OUTSIDE_WRITE_PROBE"] else {
    fail("the test runner did not supply its isolation paths")
}
let expected = URL(fileURLWithPath: expectedHome).resolvingSymlinksInPath().standardizedFileURL
let home = manager.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
let caches = manager.urls(for: .cachesDirectory, in: .userDomainMask).first?
    .resolvingSymlinksInPath().standardizedFileURL
guard home == expected, caches?.path.hasPrefix(expected.path + "/") == true else {
    fail("Foundation home/cache paths still point outside the temporary test home")
}
let workspace = expected.deletingLastPathComponent().path
let outside = URL(fileURLWithPath: outsidePath).resolvingSymlinksInPath().standardizedFileURL
guard !outside.path.hasPrefix(workspace + "/"), !manager.fileExists(atPath: outside.path) else {
    fail("the external-write sentinel is not a new path outside the test workspace")
}
// No existing file is touched: the runner supplies a UUID-named sentinel.
do {
    try Data("test-isolation-sentinel".utf8).write(to: outside)
    fail("the sandbox permitted a write outside the isolated directories")
} catch {
    let error = error as NSError
    guard error.domain == NSCocoaErrorDomain, error.code == NSFileWriteNoPermissionError else {
        fail("the external-write check did not establish a permission denial (\(error.code))")
    }
}
// cfprefsd access and external writes are denied by the runner's profile. In-process
// preferences must still work, because AppStorage and the existing tests rely on them.
let key = "mailhud-isolation-probe-\(UUID().uuidString)"
let defaults = UserDefaults.standard
defaults.set("temporary-test-data", forKey: key)
guard defaults.string(forKey: key) == "temporary-test-data" else {
    fail("in-process UserDefaults updates are unavailable")
}
defaults.removeObject(forKey: key)
print("Isolation verified: temporary Foundation home/cache, external writes denied, in-process preferences available.")
