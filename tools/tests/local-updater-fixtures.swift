import Cocoa
import UserNotifications

extension String: @retroactive LocalizedError { public var errorDescription: String? { self } }
extension OperatingSystemVersion { func getFullVersion() -> String { "test" } }
extension URL { func checkFileExist() -> Bool { false } }
func debug(_ text: String) {}
func error_msg(_ text: String) {}
func showAlert(_ title: String, _ body: String, _ style: NSAlert.Style) {}

final class Store {
    static let shared=Store()
    var writes=0
    func int(key: String, defaultValue: Int) -> Int { defaultValue }
    func set(key: String, value: Int) { self.writes += 1 }
}
final class TestBundle {
    static let main=TestBundle()
    var marker: Any?
    var bundleURL: URL { URL(fileURLWithPath:"/tmp/Stats-updater-test.app") }
    func object(forInfoDictionaryKey key: String) -> Any? {
        switch key {
        case "StatsLocalRepairBuild": return self.marker
        case "CFBundleName": return "Stats"
        case "CFBundleShortVersionString": return "3.0.22"
        default: return nil
        }
    }
}
final class TestAlert {
    var messageText=""; var informativeText=""
    func addButton(withTitle: String) {}
    func runModal() -> NSApplication.ModalResponse { .alertFirstButtonReturn }
}
final class FakeDownload {
    let progress=Progress(totalUnitCount:100)
    func resume() { Probe.resumes += 1 }
}
enum Probe {
    static var requests=0, resumes=0, fileReads=0, networkChecks=0
    static func fileExists(_ path: String) -> Bool { self.fileReads += 1; return false }
    static func downloadTask(with url: URL, completionHandler: @escaping (URL?,URLResponse?,Error?) -> Void) -> FakeDownload {
        self.requests += 1; return FakeDownload()
    }
    static func reset() { self.requests=0;self.resumes=0;self.fileReads=0;self.networkChecks=0;Store.shared.writes=0 }
}
var checks=0
func check(_ truth: @autoclosure () -> Bool, _ name: String) {
    checks += 1
    guard truth() else { fatalError(name) }
}
check(isNewestVersion(currentVersion: "v3.1.3", latestVersion: " v3.1.10\n"), "Compare patch numbers numerically")
check(!isNewestVersion(currentVersion: "v3.1.3", latestVersion: "v3.1.3"), "Ignore the current release")
check(!isNewestVersion(currentVersion: "v3.1.3", latestVersion: "v3.2.0-beta1"), "Stable users skip betas")
check(isNewestVersion(currentVersion: "v3.1.3-beta1", latestVersion: "v3.1.3"), "A stable tag supersedes the matching beta")
let updaterReal=Updater(github:"example/test",url:"https://example.invalid/latest")
let url=URL(string:"https://example.invalid/Stats.dmg")!
for marker: Any in ["2026-10-20.3","",false,0] {
    TestBundle.main.marker=marker; Probe.reset()
    check(Updater.isLocallyMaintained,"Any present local-build marker protects the app")
    var installs=0
    updaterReal.install(path:"/tmp/unused.dmg") { error in installs += 1;check(error==Updater.maintenanceMessage,"Blocked installation explains custom maintenance") }
    check(installs==1 && Probe.fileReads==0 && Store.shared.writes==0,"Local install exits once before file reads, process launch, or saved timestamps")
    var downloads=0
    updaterReal.download(url, completion: { _ in downloads += 1 })
    check(Probe.requests==0 && Probe.resumes==0 && downloads==0,"Local download starts no network task and never claims success")
    var background=0
    updaterReal.check { result,error in background += 1;check(result==nil && error != nil,"Background check is safely skipped") }
    check(background==1 && Probe.networkChecks==0 && Store.shared.writes==0,"Local background check performs no network or preference mutations")
    var manual=0
    updaterReal.check(force:true) { _,error in manual += 1;check(error?.localizedDescription=="No internet connection","Manual check reaches existing read-only network branch") }
    check(manual==1 && Probe.networkChecks==1 && Probe.requests==0,"Forced local check can inspect releases without downloading")
}

TestBundle.main.marker=nil;Probe.reset()
#if STATS_LOCAL_ADMIN_HELPER
check(Updater.isLocallyMaintained,"Local compile flag remains a fallback if marker is missing")
updaterReal.install(path:"/tmp/unused.dmg") { error in check(error==Updater.maintenanceMessage,"Compile-flag fallback prevents vendor install") }
check(Probe.fileReads==0,"Fallback blocks before file access")
#else
check(!Updater.isLocallyMaintained,"Unmarked vendor build retains normal policy")
updaterReal.install(path:"/tmp/absent-test.dmg") { error in check(error=="DMG not found at /tmp/absent-test.dmg","Vendor install keeps existing missing-DMG behavior") }
check(Probe.fileReads==1,"Vendor installation reaches the existing file check")
updaterReal.download(url)
check(Probe.requests==1 && Probe.resumes==1,"Vendor download retains normal task creation and resume")
updaterReal.check { _,_ in }
check(Probe.networkChecks==1,"Vendor background checks retain the normal network path")
#endif

final class FakeAppUpdater {
    var checks=0,downloads=0,installs=0
    func check(completion: (version_s?,Error?) -> Void) {
        self.checks += 1;completion(version_s(current:"v3.0.22",latest:"v4.0.0",newest:true,url:"https://example.invalid/Stats.dmg"),nil)
    }
    func download(_ url: URL, completion: (String) -> Void) { self.downloads += 1;completion("unused") }
    func install(path: String, completion: (String?) -> Void) { self.installs += 1;completion(nil) }
}
let updater=FakeAppUpdater()
struct TestContent { var userInfo:[String:Any] }
struct TestRequest { var content:TestContent }
struct TestNotification { var request:TestRequest }
struct TestResponse { var notification:TestNotification }
struct TestNotificationCenter {}
final class AppDelegate {
    var clickInNotification=false
    func showUpdateNotification(version:version_s) {}
    func showUpdateWindow(version:version_s) {}
    // PRODUCTION_APP_METHODS
}
TestBundle.main.marker="2026-10-20.3"
let delegate=AppDelegate()
delegate.checkForNewVersion(silent:true)
check(updater.checks==0 && updater.downloads==0 && updater.installs==0,"Actual scheduled/remote update entry point stops before checking or downloading locally")
let response=TestResponse(notification:TestNotification(request:TestRequest(content:TestContent(userInfo:["url":url.absoluteString]))))
var completed=0
delegate.userNotificationCenter(TestNotificationCenter(),didReceive:response) { completed += 1 }
check(completed==1 && updater.downloads==0 && updater.installs==0,"Actual stale update notification exits once without local download or install")
#if !STATS_LOCAL_ADMIN_HELPER
TestBundle.main.marker=nil
delegate.checkForNewVersion(silent:true)
check(updater.checks==1 && updater.downloads==1 && updater.installs==1,"Actual vendor silent path retains check/download/install ordering")
delegate.userNotificationCenter(TestNotificationCenter(),didReceive:response) { completed += 1 }
check(completed==2 && updater.downloads==2 && updater.installs==2,"Actual vendor notification path retains download/install behavior")
#endif
print("PASS: \(checks) updater preservation checks; no real network, filesystem mutation, process launch, installation, preferences or UI touched.")
