import Foundation

public enum FormbricksAPIErrorType: Int {
    case invalidResponse
    case responseError

    var description: String {
        switch self {
        case .invalidResponse:
            return "Unknown error. Please check your connection and try again."
        case .responseError:
            return "Response error."
        }
    }
}

public final class FormbricksAPIClientError: LocalizedError {
    public let type: FormbricksAPIErrorType
    public let statusCodeInt: Int?

    public var errorDescription: String

    init(type: FormbricksAPIErrorType, statusCode: Int? = nil) {
        self.type = type
        self.statusCodeInt = statusCode
        self.errorDescription = type.description
    }
}
