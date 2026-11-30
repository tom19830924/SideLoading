import Foundation

/// A user-facing failure. Messages are written for the person running the tool,
/// not for a developer reading a stack trace.
public struct ResignError: Error, LocalizedError, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}
