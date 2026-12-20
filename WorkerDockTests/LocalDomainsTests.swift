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
