import Foundation

extension Notification.Name {
    /// Posted when the workspace state has been refreshed.
    public static let workspaceRefreshed = Notification.Name("Formbricks.workspaceRefreshed")

    /// Backward-compatible alias for `workspaceRefreshed`. The SDK posts both names.
    @available(
        *, deprecated, renamed: "workspaceRefreshed",
        message: "Use .workspaceRefreshed instead. environmentRefreshed will be removed in a future version."
    )
    public static let environmentRefreshed = Notification.Name("Formbricks.environmentRefreshed")
}

/// The main class of the Formbricks SDK. It contains the main methods to interact with the SDK.
///
/// Every method hands its call to SDK Core, which runs in JavaScriptCore inside `SdkCoreShell` and
/// decides which survey shows; this class only converts native types and maps SDK Core's errors onto
/// the public error types, which it logs.
@objc(Formbricks) public class Formbricks: NSObject {

    static internal var workspaceId: String?
    /// Backward-compatible alias for `workspaceId`.
    @available(
        *, deprecated, renamed: "workspaceId",
        message: "Use workspaceId instead. environmentId will be removed in a future version."
    )
    static internal var environmentId: String? {
        get { workspaceId }
        set { workspaceId = newValue }
    }
    static internal var language: String = "default"
    static internal var isInitialized: Bool = false

    static internal var logger: Logger?
    static internal let presentSurveyManager = PresentSurveyManager()
    /// One shell for the app's life. A `var` only so tests can run it on a fake SDK Core.
    static internal var shell: SdkCoreShell = makeLiveShell()

    // make this class not instantiatable outside of the SDK
    internal override init() {
        // This empty initializer prevents external instantiation of the Formbricks class.
        // All methods are static and the class serves as a namespace for the SDK,
        // so instance creation is not needed and should be restricted.
    }

    /// Initializes the Formbricks SDK with the given config ``FormbricksConfig``.
    /// This method is mandatory to be called, and should be only once per application lifecycle.
    ///
    /// Example:
    /// ```swift
    /// let config = FormbricksConfig.Builder(appUrl: "APP_URL_HERE", workspaceId: "TOKEN_HERE")
    ///    .setUserId("USER_ID_HERE")
    ///    .setLogLevel(.debug)
    ///    .build()
    ///
    /// Formbricks.setup(with: config)
    /// ```
    @objc public static func setup(with config: FormbricksConfig, force: Bool = false) {
        // Local state, not part of the SDK config, and must be in place before the first survey
        // renders, so it is applied ahead of everything else, even on a repeat setup.
        if let appearance = config.appearance {
            AppearanceState.set(appearance)
        }

        logger = Logger()

        if force {
            isInitialized = false
        }

        // A copy of SDK Core that failed to start is retried by the next setup, forced or not.
        guard !isInitialized || shell.currentState == .broken else {
            // The appearance above still applies, so SDK Core gets it too.
            if let appearance = config.appearance {
                send("setAppearance", ["appearance": appearance.rawValue])
            }
            let error = FormbricksSDKError(type: .sdkIsAlreadyInitialized)
            Formbricks.logger?.error(error.message)
            return
        }

        self.workspaceId = config.workspaceId
        self.logger?.logLevel = config.logLevel

        if config.usedDeprecatedEnvironmentId {
            Formbricks.logger?.debug(
                "environmentId is deprecated and will be removed in a future version. Please use workspaceId instead.")
        }

        // Validate appUrl before proceeding with setup
        guard let url = URL(string: config.appUrl) else {
            Formbricks.logger?.error("Invalid appUrl: \(config.appUrl). SDK setup aborted.")
            return
        }

        // Validate that appUrl uses HTTPS (block HTTP for security)
        guard url.scheme?.lowercased() == "https" else {
            let errorMessage =
                "HTTP requests are blocked for security. Only HTTPS URLs are allowed. Provided app url: \(config.appUrl). SDK setup aborted."
            Formbricks.logger?.error(errorMessage)
            return
        }

        shell.start(appUrl: config.appUrl, logLevel: config.logLevel)
        send("setup", setupArguments(config, force: force))
        sendUser(of: config)
        self.isInitialized = true
    }

    /// Sets the user id for the current user with the given `String`.
    ///
    /// - If the same userId is already set, this is a no-op.
    /// - If a different userId is already set, the previous user state is cleaned up first
    ///   before setting the new userId.
    ///
    /// The SDK must be initialized before calling this method.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setUserId("USER_ID_HERE")
    /// ```
    @objc public static func setUserId(_ userId: String) {
        guard requireInitialized() else { return }
        send("setUserId", ["userId": userId])
    }

    /// Adds a string attribute for the current user.
    /// The SDK must be initialized before calling this method.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setAttribute("John", forKey: "name")
    /// ```
    @objc public static func setAttribute(_ attribute: String, forKey key: String) {
        setAttributes([key: .string(attribute)])
    }

    /// Adds a numeric attribute for the current user.
    /// The SDK must be initialized before calling this method.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setAttribute(42.0, forKey: "age")
    /// ```
    public static func setAttribute(_ attribute: Double, forKey key: String) {
        setAttributes([key: .number(attribute)])
    }

    /// Adds a date attribute for the current user.
    /// The date is converted to an ISO 8601 string. The backend will detect the format and treat it as a date type.
    /// The SDK must be initialized before calling this method.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setAttribute(Date(), forKey: "signupDate")
    /// ```
    public static func setAttribute(_ attribute: Date, forKey key: String) {
        setAttributes([key: .string(ISO8601DateFormatter().string(from: attribute))])
    }

    /// Sets the user attributes for the current user.
    ///
    /// Attribute types are determined by the value:
    /// - String values -> string attribute
    /// - Number values -> number attribute
    /// - Use ISO 8601 date strings for date attributes
    ///
    /// On first write to a new attribute, the type is set based on the value type.
    /// On subsequent writes, the value must match the existing attribute type.
    ///
    /// The SDK must be initialized before calling this method.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setAttributes([
    ///     "name": "John",
    ///     "age": 30,
    ///     "score": 9.5
    /// ])
    /// ```
    public static func setAttributes(_ attributes: [String: AttributeValue]) {
        guard requireInitialized() else { return }
        send("setAttributes", ["attributes": attributes.mapValues(\.bridgeValue)])
    }

    /// Sets the language for the current user with the given `String`.
    /// This method can be called before or after SDK initialization.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setLanguage("de")
    /// ```
    @objc public static func setLanguage(_ language: String) {
        // Set the language property regardless of initialization status
        if Formbricks.language == language {
            return
        }

        Formbricks.language = language

        // Before setup it is kept, and `setup` applies it.
        if Formbricks.isInitialized {
            send("setLanguage", ["language": language])
        }
    }

    /// Sets how surveys render: `light` (default), `dark`, or `system` to follow the app's own theme
    /// (including `overrideUserInterfaceStyle`), not the phone's.
    ///
    /// Works before or after `setup`, and switches an open survey in place without losing answers.
    /// Kept across `logout`, forgotten on app restart, and never sent to the server.
    /// An unknown value is logged and falls back to light.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setAppearance("dark")
    /// ```
    @objc public static func setAppearance(_ appearance: String) {
        if !AppearanceState.set(appearance) {
            logger?.error("Unknown appearance \"\(appearance)\", falling back to light")
        }
        send("setAppearance", ["appearance": AppearanceState.current.rawValue])
    }

    /// Swift overload of ``setAppearance(_:)-swift.type.method`` taking a typed value.
    public static func setAppearance(_ appearance: FormbricksAppearance) {
        AppearanceState.set(appearance)
        send("setAppearance", ["appearance": appearance.rawValue])
    }

    /// Tracks an action with the given `String`. The SDK will process the action and it will present the survey if any of them can be triggered.
    /// The SDK must be initialized before calling this method. `completion` runs on the main thread once
    /// the action is handled, whatever the result.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.track("button_clicked")
    /// ```
    @objc public static func track(_ action: String, completion: (() -> Void)? = nil) {
        guard requireInitialized() else {
            if let completion { DispatchQueue.main.async(execute: completion) }
            return
        }
        send("track", ["code": action]) { _ in
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    /// Attaches Embedded Data to future responses without tying it to a trigger.
    ///
    /// Merges into an in-memory bag — last write wins per key, and an explicit `nil` removes a key.
    /// Values land only on the survey's declared *ingested* fields; anything else is dropped and
    /// logged by the survey renderer, never fatal.
    ///
    /// **`nil` removes; there is no "leave this alone" value.** Swift has no `undefined`, so this SDK
    /// maps `nil` onto the JS SDK's `{ key: null }` (remove) and has nothing that spells its
    /// `{ key: undefined }` (no-op). A host porting the cross-platform idiom of passing every field
    /// unconditionally — `["plan": user.plan.map(EmbeddedDataValue.string)]` — therefore *clears*
    /// `plan` here whenever the optional is empty, where the same code on web would leave the previous
    /// value standing. Build the dictionary from the keys you actually have, or use
    /// `clearEmbeddedData(_:)` when you mean to remove one.
    ///
    /// Deliberately callable **before** `setup(with:)`, unlike the methods above: a host that pushes
    /// context at launch must not have that value silently dropped because initialization had not
    /// finished. The bag is pure memory — nothing here needs the SDK to be running.
    ///
    /// The bag is snapshotted when a survey is displayed and frozen for its lifetime, so a value set
    /// while a survey is on screen reaches the *next* response, not that one. It is never persisted:
    /// a cold app start begins empty and the host re-pushes.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.setEmbeddedData([
    ///     "plan": "pro",
    ///     "seats": 25,
    ///     "isTrial": false,
    ///     "screen": nil,   // removes the key
    /// ])
    /// ```
    public static func setEmbeddedData(_ data: [String: EmbeddedDataValue?]) {
        var bridged: [String: Any] = [:]
        for (key, value) in data {
            guard let value else {
                bridged[key] = NSNull()
                continue
            }
            // Refused rather than sent: JSON has no NaN or infinity, so the whole call would fail
            // to encode. Never fatal, always logged.
            guard let jsonValue = value.jsonValue else {
                logger?.error("Embedded Data \"\(key)\" is not a finite number and was not set")
                continue
            }
            bridged[key] = jsonValue
        }
        send("setEmbeddedData", ["data": bridged])
    }

    /// Removes one Embedded Data key. A key that was never set is a no-op.
    ///
    /// The single-key and clear-everything forms are separate overloads on purpose: a `String` that
    /// cannot be `nil` means a host reading the key from its own state cannot accidentally wipe the
    /// whole bag.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.clearEmbeddedData("plan")
    /// ```
    public static func clearEmbeddedData(_ key: String) {
        send("clearEmbeddedData", ["key": key])
    }

    /// Clears the whole Embedded Data bag — logout, or a hard context switch.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.clearEmbeddedData()
    /// ```
    public static func clearEmbeddedData() {
        send("clearEmbeddedData")
    }

    /// Logs out the current user. This will clear the user attributes and the user id.
    /// The SDK must be initialized before calling this method.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.logout()
    /// ```
    @objc public static func logout() {
        guard requireInitialized() else { return }
        // SDK Core drops the language with the user, so the next `setLanguage` must reach it.
        language = "default"
        send("logout")
    }

    /// Cleans up the SDK. This will clear the user attributes, the user id and the workspace state.
    /// The SDK must be initialized before calling this method.
    /// If `waitForOperations` is set to `true`, it will wait for all operations to finish before cleaning up.
    /// If `waitForOperations` is set to `false`, it will clean up immediately.
    /// You can also provide a completion block that will be called when the cleanup is finished.
    ///
    /// Example:
    /// ```swift
    /// Formbricks.cleanup()
    ///
    /// Formbricks.cleanup(waitForOperations: true) {
    ///     // Cleanup completed
    /// }
    /// ```

    @objc public static func cleanup(waitForOperations: Bool = false, completion: (() -> Void)? = nil) {
        // The SDK reads as not set up from here on, so a `setup` right after this starts afresh; the
        // shell holds it back until SDK Core has finished cleaning up and stopped.
        isInitialized = false
        workspaceId = nil
        language = "default"
        shell.cleanup(waitForOperations: waitForOperations) {
            DispatchQueue.main.async {
                presentSurveyManager.dismissView()
                completion?()
            }
        }
    }
}

// MARK: - SDK Core

extension Formbricks {
    /// `transport` is replaceable for tests only; it also fetches the Loader's manifest and downloads.
    static func makeLiveShell(transport: URLSessionSdkCoreTransport = URLSessionSdkCoreTransport()) -> SdkCoreShell {
        let log: (LogLevel, String) -> Void = { level, message in Formbricks.log(level, message) }
        let storage = UserDefaultsSdkCoreStorage(log: log)
        let migration = OldSdkMigration(storage: storage, log: log)
        return SdkCoreShell(
            dependencies: SdkCoreShell.Dependencies(
                loader: SdkCoreLoader(
                    store: SdkCoreCopyStore(), fetcher: transport, bundled: { BundledSdkCore.load() }, log: log),
                storage: storage,
                transport: transport,
                presenter: presentSurveyManager,
                log: log,
                onWorkspaceRefreshed: postWorkspaceRefreshed,
                oldSdkData: migration.handOver,
                clearOldSdkUser: migration.clearOldUserKeys))
    }

    /// SDK Core's log lines and the shell's own, filtered again by the host's log level.
    static func log(_ level: LogLevel, _ message: String) {
        switch level {
        case .verbose: logger?.verbose(message)
        case .debug: logger?.debug(message)
        case .info: logger?.info(message)
        case .warning: logger?.warning(message)
        case .error, .none: logger?.error(message)
        }
    }

    /// Posts both `.workspaceRefreshed` (new) and `.environmentRefreshed` (legacy alias) after every
    /// workspace fetch SDK Core makes, also a failed one, so existing subscribers keep working.
    static func postWorkspaceRefreshed() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .workspaceRefreshed, object: nil)
            NotificationCenter.default.post(name: Notification.Name("Formbricks.environmentRefreshed"), object: nil)
        }
    }

    /// SDK Core's `setup` arguments. `force` sets up again now, even when already set up.
    fileprivate static func setupArguments(_ config: FormbricksConfig, force: Bool) -> [String: Any] {
        var args: [String: Any] = ["appUrl": config.appUrl, "workspaceId": config.workspaceId]
        if force {
            args["force"] = true
        }
        // The app's current appearance, not only the config's: a new copy after `cleanup` starts at light.
        args["appearance"] = AppearanceState.current.rawValue
        return args
    }

    /// The config's user, attributes and language, sent after `setup` as the matching calls would be.
    fileprivate static func sendUser(of config: FormbricksConfig) {
        if let userId = config.userId {
            send("setUserId", ["userId": userId])
        }
        if let attributes = config.attributes, !attributes.isEmpty {
            send("setAttributes", ["attributes": attributes.mapValues(\.bridgeValue)])
        }
        if let configLanguage = config.attributes?["language"]?.stringValue {
            language = configLanguage
        } else if language != "default" {
            send("setLanguage", ["language": language])
        }
    }

    /// False, after logging the not-set-up error, when the SDK is not set up.
    fileprivate static func requireInitialized() -> Bool {
        guard isInitialized else {
            logger?.error(FormbricksSDKError(type: .sdkIsNotInitialized).message)
            return false
        }
        return true
    }

    /// Sends a command. SDK Core logs a failure itself (`Global error: …`), so here it is only a
    /// debug line naming the public error it maps to.
    fileprivate static func send(
        _ name: String, _ args: [String: Any] = [:], completion: ((SdkCoreCommandResult) -> Void)? = nil
    ) {
        shell.call(name, args: args) { result in
            if case .failure(let code, let message) = result {
                let error = SdkCoreErrorMapping.error(forCode: code, command: name)
                logger?.debug("\(name) failed: \(error.message) (\(message))")
            }
            completion?(result)
        }
    }
}
