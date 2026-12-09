struct JsMessageData: Codable {
    let event: EventType
    /// Sent with `onResponseCreated` and `onFinished` by renderers that know the server's response id.
    let responseId: String?
}
