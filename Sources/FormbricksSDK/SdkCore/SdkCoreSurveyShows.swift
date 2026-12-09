import Foundation

/// The shell's half of showing surveys: `survey.show`, `survey.close` and `survey.update` in, the page's
/// events out. It keeps one rule of its own: exactly one `survey.closed` or `survey.failed` ends every
/// show, and only a show that is open. SDK Core alone decides "one survey at a time"; a second show that
/// still arrives is answered `busy`. A show the renderer has not drawn within `renderTimeout` ends as
/// failed, so a hung page cannot keep SDK Core waiting for the rest of the session.
///
/// Used on the shell's queue only. The presenter runs on the main thread, and its events come back here.
final class SdkCoreSurveyShows {
    private let presenter: SdkCoreSurveyPresenting
    private let queue: DispatchQueue
    private let send: ([String: Any]) -> Void
    private let renderTimeout: TimeInterval
    private var openShowId: String?
    /// Fails the open show unless the page reports `rendered` first.
    private var renderTimer: DispatchWorkItem?
    /// Bumped by `reset`, so an event from a show of an engine that has gone is dropped.
    private var epoch = 0

    /// `send` delivers a message to SDK Core; it is called on `queue`.
    init(
        presenter: SdkCoreSurveyPresenting, queue: DispatchQueue, renderTimeout: TimeInterval,
        send: @escaping ([String: Any]) -> Void
    ) {
        self.presenter = presenter
        self.queue = queue
        self.renderTimeout = renderTimeout
        self.send = send
    }

    /// The page loads the renderer from `props.appUrl`, so like HTTP it must be on `appOrigin`.
    func show(_ message: [String: Any], appOrigin: SdkCoreOrigin?) {
        guard let id = message["id"] as? String else { return }
        guard openShowId == nil else {
            send(["type": "survey.failed", "id": id, "reason": "busy"])
            return
        }
        guard let props = message["props"] as? [String: Any] else {
            send(["type": "survey.failed", "id": id, "reason": "survey.show carried no props"])
            return
        }
        guard let appOrigin, SdkCoreOrigin(props["appUrl"] as? String ?? "") == appOrigin else {
            send(["type": "survey.failed", "id": id, "reason": "survey.show's appUrl is not on the app URL's origin"])
            return
        }
        openShowId = id
        let showEpoch = epoch
        let reason = "the survey did not render within \(String(format: "%g", renderTimeout)) s"
        let timer = DispatchWorkItem { [weak self] in self?.end(id, type: "survey.failed", reason: reason) }
        renderTimer = timer
        queue.asyncAfter(deadline: .now() + renderTimeout, execute: timer)
        let presenter = presenter
        DispatchQueue.main.async {
            presenter.present(props: props) { [weak self] event in
                self?.receive(event, showId: id, epoch: showEpoch)
            }
        }
    }

    private func receive(_ event: SurveyShowEvent, showId: String, epoch eventEpoch: Int) {
        queue.async { self.handle(event, showId: showId, epoch: eventEpoch) }
    }

    func close(_ message: [String: Any]) {
        guard let id = message["id"] as? String else { return }
        end(id, type: "survey.closed", reason: nil)
    }

    func update(_ message: [String: Any]) {
        guard let id = message["id"] as? String, id == openShowId,
            let appearance = message["appearance"] as? String
        else { return }
        let presenter = presenter
        DispatchQueue.main.async { presenter.updateAppearance(appearance) }
    }

    /// The engine went away: take an open survey off the screen and forget it, without telling SDK Core.
    func reset() {
        epoch += 1
        cancelRenderTimer()
        guard openShowId != nil else { return }
        openShowId = nil
        let presenter = presenter
        DispatchQueue.main.async { presenter.dismiss() }
    }

    private func handle(_ event: SurveyShowEvent, showId: String, epoch eventEpoch: Int) {
        guard eventEpoch == epoch else { return }
        switch event {
        case .rendered:
            if openShowId == showId { cancelRenderTimer() }
        case .closed:
            end(showId, type: "survey.closed", reason: nil)
        case .failed(let reason):
            end(showId, type: "survey.failed", reason: reason)
        case .displayCreated, .responseCreated, .finished:
            forward(event, showId: showId)
        }
    }

    /// A display, a response or a finish. `survey.finished` may come just after the close, and SDK Core
    /// still counts it for a show that just ended; the others only count while the show is open.
    private func forward(_ event: SurveyShowEvent, showId: String) {
        let type: String
        var responseId: String?
        switch event {
        case .displayCreated: type = "survey.displayCreated"
        case .responseCreated(let id): (type, responseId) = ("survey.responseCreated", id)
        case .finished(let id): (type, responseId) = ("survey.finished", id)
        case .rendered, .closed, .failed: return
        }
        guard openShowId == showId || type == "survey.finished" else { return }
        var message: [String: Any] = ["type": type, "id": showId]
        if let responseId { message["responseId"] = responseId }
        send(message)
    }

    private func end(_ id: String, type: String, reason: String?) {
        guard openShowId == id else { return }
        openShowId = nil
        cancelRenderTimer()
        let presenter = presenter
        DispatchQueue.main.async { presenter.dismiss() }
        var message: [String: Any] = ["type": type, "id": id]
        if let reason { message["reason"] = reason }
        send(message)
    }

    private func cancelRenderTimer() {
        renderTimer?.cancel()
        renderTimer = nil
    }
}
