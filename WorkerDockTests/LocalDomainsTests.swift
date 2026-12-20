import XCTest
@testable import WorkerDock

final class LocalDomainsTests: XCTestCase {
    func testChunkedBodyEndIsFound() {
        let reader = ChunkReader()
        let body = Data("5\r\nhello\r\n0\r\n\r\nGET /next".utf8)
        let (used, done) = reader.consume(body)
        XCTAssertTrue(done)
        XCTAssertEqual(String(decoding: body.prefix(used), as: UTF8.self), "5\r\nhello\r\n0\r\n\r\n")
    }

    func testChunkedBodySplitAcrossReads() {
        let reader = ChunkReader()
        XCTAssertFalse(reader.consume(Data("a\r\n01234".utf8)).finished)
        XCTAssertFalse(reader.consume(Data("56789\r\n".utf8)).finished)
        XCTAssertTrue(reader.consume(Data("0\r\n\r\n".utf8)).finished)
    }

    func testRouteLookupIgnoresPortAndCase() {
        let proxy = LocalProxy()
        proxy.update(routes: ["dash": LocalRoute(port: 8787, title: "dash")], tld: "test")
        XCTAssertEqual(proxy.route(forHost: "Dash.TEST:443").route?.port, 8787)
        XCTAssertNil(proxy.route(forHost: "other.test").route)
    }

    @MainActor func testSlug() {
        XCTAssertEqual(AppModel.slug("My Cool_App!"), "my-cool-app")
        XCTAssertEqual(AppModel.slug("dash · cron"), "dash-cron")
        XCTAssertEqual(AppModel.slug("!!!"), "app")
    }
}

final class TakenNamesTests: XCTestCase {
    func testFindsHerdLocalAndHostsNames() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("taken-\(UUID().uuidString)")
        let valet = home.appendingPathComponent("Library/Application Support/Herd/config/valet")
        let parked = home.appendingPathComponent("Herd")
        let fm = FileManager.default
        try fm.createDirectory(at: valet.appendingPathComponent("Sites/linked-site"), withIntermediateDirectories: true)
        try fm.createDirectory(at: valet.appendingPathComponent("Nginx"), withIntermediateDirectories: true)
        try fm.createDirectory(at: parked.appendingPathComponent("parked-site"), withIntermediateDirectories: true)
        try Data().write(to: valet.appendingPathComponent("Nginx/proxied.test.conf"))
        try #"{"tld":"test","paths":["\#(parked.path)"]}"#.write(to: valet.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let local = home.appendingPathComponent("Library/Application Support/Local")
        try fm.createDirectory(at: local, withIntermediateDirectories: true)
        try #"{"a":{"domain":"wp-site.test"}}"#.write(to: local.appendingPathComponent("sites.json"), atomically: true, encoding: .utf8)
        let hosts = home.appendingPathComponent("hosts")
        try "127.0.0.1 localhost\n127.0.0.1 manual.test # mine\n::1 ours.test # WorkerDock\n".write(to: hosts, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: home) }

        let taken = TakenNames.scan(tld: "test", home: home, hostsFile: hosts.path)
        XCTAssertEqual(taken["linked-site.test"], TakenNames.herd)
        XCTAssertEqual(taken["parked-site.test"], TakenNames.herd)
        XCTAssertEqual(taken["proxied.test"], TakenNames.herd)
        XCTAssertEqual(taken["wp-site.test"], TakenNames.localSite)
        XCTAssertEqual(taken["manual.test"], TakenNames.hostsLine)
        XCTAssertNil(taken["ours.test"])
        XCTAssertNil(taken["localhost"])
        XCTAssertTrue(TakenNames.scan(tld: "localhost", home: home, hostsFile: hosts.path).isEmpty)
    }
}

@MainActor final class AddressTableTests: XCTestCase {
    /// The fast titles used for addresses must match displayName(_:) for every project.
    func testAddressTitlesMatchDisplayNames() {
        let m = AppModel()
        m.settings.localDomains = true
        let names = m.addressNames()
        for p in m.visibleProjects {
            XCTAssertEqual(m.preferredAddress(p), AppModel.slug(p.address ?? m.displayName(p)))
            XCTAssertNotNil(names[p.id])
        }
        XCTAssertEqual(Set(names.values).count, names.count, "address names must be unique")
    }
}
