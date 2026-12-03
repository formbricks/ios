import Foundation

extension Error {
    public var message: String {
        if let error = self as? FormbricksAPIClientError {
            return error.errorDescription
        }

        if let error = self as? FormbricksSDKError {
            return error.errorDescription
        }

        return localizedDescription
    }
}
