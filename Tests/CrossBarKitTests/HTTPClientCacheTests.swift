import XCTest
@testable import CrossBarKit

/// Provider responses carry emails, org ids, and usage, and every read must reach the provider, so the
/// client's session keeps no URL cache, on disk or in memory.
final class HTTPClientCacheTests: XCTestCase {
    func testTheSessionCachesNoResponse() {
        let configuration = URLSessionHTTPClient.sessionConfiguration()
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }
}
