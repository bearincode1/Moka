import XCTest
@testable import MokaDatabase

final class MokaKeychainServiceTests: XCTestCase {
    func testService() {
        XCTAssertEqual(PasswordStore.service, "Moka.database")
    }
}
