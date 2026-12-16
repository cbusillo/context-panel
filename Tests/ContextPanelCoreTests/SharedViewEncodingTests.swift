import Foundation
import Testing
@testable import ContextPanelValidationGalleryUI

// Breaks if a drawing that can't be encoded is encoded again instead of drawn again (#1271).
@Test func sharedViewEncodingDrawsAgainWhenADrawingCannotBeEncoded() throws {
    var drawings = 0
    var rescued: [String] = []
    let result = SharedViewEncoding.firstEncoded(
        draw: { () -> Int? in drawings += 1; return drawings },
        encode: { drawing in drawing == 1 ? nil : Data([UInt8(drawing)]) },
        describe: { "drawing \($0)" },
        recovered: { rescued.append($0.description) }
    )
    #expect(try result.get() == Data([2]))
    #expect(drawings == 2)
    #expect(rescued == ["attempt 1: drawing 1"])
}

// Breaks if a capture that never encodes fails without saying what each drawing was.
@Test func sharedViewEncodingDescribesEveryFailedAttempt() {
    var drawings = 0
    let result = SharedViewEncoding.firstEncoded(
        draw: { () -> Int? in drawings += 1; return drawings == 2 ? nil : drawings },
        encode: { _ in nil },
        describe: { "drawing \($0)" }
    )
    guard case .failure(let failure) = result else {
        Issue.record("Expected every attempt to fail")
        return
    }
    #expect(failure.attempts == ["attempt 1: drawing 1", "attempt 2: nothing drawn", "attempt 3: drawing 3"])
    #expect(drawings == SharedViewEncoding.attempts)
}
