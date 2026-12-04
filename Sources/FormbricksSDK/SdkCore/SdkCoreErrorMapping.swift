import Foundation

/// SDK Core's command error codes, mapped onto the public error types the SDK already had. No new case
/// is added: the public enums are part of the API (spec section 7).
enum SdkCoreErrorMapping {
    static func error(forCode code: String, command: String) -> Error {
        switch code {
        case "not_setup", SdkCoreCommandResult.droppedCode:
            return FormbricksSDKError(type: .sdkIsNotInitialized)
        case "network_error":
            return FormbricksSDKError(type: .networkError)
        case "forbidden":
            return FormbricksAPIClientError(type: .responseError, statusCode: 403)
        case "invalid_input":
            // Setup's only inputs are the app URL and the workspace id.
            return FormbricksSDKError(type: command == "setup" ? .invalidAppUrl : .invalidJavascriptMessage)
        default:
            // "unsupported", or a code a newer SDK Core added: the message did not fit this shell.
            return FormbricksSDKError(type: .invalidJavascriptMessage)
        }
    }
}

extension AttributeValue {
    /// The value as SDK Core's `setAttributes` takes it: a string or a number.
    var bridgeValue: Any {
        switch self {
        case .string(let value): return value
        case .number(let value): return value
        }
    }
}
