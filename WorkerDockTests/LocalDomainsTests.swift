import XCTest
@testable import WorkerDock

final class LocalDomainsTests: XCTestCase {
    private func query(_ name: String, type: UInt8) -> Data {
        var q: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") { q.append(UInt8(label.utf8.count)); q += Array(label.utf8) }
        q += [0, 0, type, 0, 1]
        return Data(q)
    }

    func testDNSAnswersTestNamesWithLoopback() throws {
        let r = [UInt8](try XCTUnwrap(LocalDNS.answer(query("dash.test", type: 1), suffix: ".test")))
        XCTAssertEqual(Array(r[0..<2]), [0x12, 0x34])
        XCTAssertEqual(r[3] & 0x0F, 0)            // NOERROR
        XCTAssertEqual(r[7], 1)                   // one answer
        XCTAssertEqual(Array(r.suffix(4)), [127, 0, 0, 1])
    }

    func testDNSGivesNoIPv6AndRefusesOtherNames() throws {
        let aaaa = [UInt8](try XCTUnwrap(LocalDNS.answer(query("dash.test", type: 28), suffix: ".test")))
        XCTAssertEqual(aaaa[7], 0)
        XCTAssertEqual(aaaa[3] & 0x0F, 0)
        let other = [UInt8](try XCTUnwrap(LocalDNS.answer(query("example.com", type: 1), suffix: ".test")))
        XCTAssertEqual(other[3] & 0x0F, 3)        // NXDOMAIN
    }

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
