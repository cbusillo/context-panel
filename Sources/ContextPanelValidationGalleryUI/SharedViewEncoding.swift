import Foundation

/// Draws a shared-view cell until one drawing encodes.
///
/// On hosted visionOS simulators the first drawing of a route sometimes can't be encoded as PNG,
/// and encoding that same image again fails again (#1271). A fresh drawing usually encodes.
/// Each failed attempt is described so a capture that still fails says why.
public enum SharedViewEncoding {
    public static let attempts = 3

    public struct Failure: Error, CustomStringConvertible {
        public let attempts: [String]
        public var description: String { attempts.joined(separator: "; ") }
    }

    /// `recovered` receives the failed attempts when a later drawing encodes, so CI logs show each rescue.
    public static func firstEncoded<Image>(
        attempts: Int = attempts,
        draw: () -> Image?,
        encode: (Image) -> Data?,
        describe: (Image) -> String,
        recovered: (Failure) -> Void = { _ in }
    ) -> Result<Data, Failure> {
        var failures: [String] = []
        for attempt in 1...max(1, attempts) {
            guard let image = draw() else {
                failures.append("attempt \(attempt): nothing drawn")
                continue
            }
            if let data = encode(image) {
                if !failures.isEmpty { recovered(Failure(attempts: failures)) }
                return .success(data)
            }
            failures.append("attempt \(attempt): \(describe(image))")
        }
        return .failure(Failure(attempts: failures))
    }
}
