import XCTest
@testable import ClearlineKit

final class DirectDomainTests: XCTestCase {
    func testExactURLAndWildcardAreIndependent() throws {
        let defaults = ["*.local", "169.254/16"]
        let one = try DirectDomain.update(defaults, input: "https://Admin.Example.com:443/path?q=a", remove: false)
        XCTAssertEqual(one, defaults + ["admin.example.com"])
        let both = try DirectDomain.update(one, input: " *.Example.com ", remove: false)
        XCTAssertEqual(both, one + ["*.example.com"])
        XCTAssertEqual(try DirectDomain.update(both, input: "*.example.COM", remove: false), both)
        XCTAssertEqual(try DirectDomain.update(both, input: "*.example.com", remove: true), one)
        XCTAssertThrowsError(try DirectDomain.update(one, input: "*.example.com", remove: true))
    }
    func testRejectInvalidRules() {
        for text in ["*", "*.com", "-x.example", "foo..example", "foo bar", "http://user@demo.example", "Empty", "a.*.com", "http://*.example.com", "foo.example,bar.example"] {
            XCTAssertNil(DirectDomain.normalized(text), text)
        }
    }
}
