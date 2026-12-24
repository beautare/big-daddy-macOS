import XCTest
@testable import BigDaddy

final class SixDigitPromptTests: XCTestCase {
    /// 家长从聊天里转发过来的码常带空格、短横线，或者是中文输入法下的全角数字
    @MainActor
    func testPastedCodesAreCleanedUp() {
        XCTAssertEqual(SixDigitPrompt.digits(in: "123 456"), "123456")
        XCTAssertEqual(SixDigitPrompt.digits(in: "１２３－４５６"), "123456")
        XCTAssertEqual(SixDigitPrompt.digits(in: "绑定码：123456\n"), "123456")
        XCTAssertEqual(SixDigitPrompt.digits(in: "三abc"), "")
    }
}
