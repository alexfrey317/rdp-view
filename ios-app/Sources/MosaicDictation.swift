import AVFoundation
import Speech
import UIKit
import WebKit

// Only the foreground Mosaic page may ask. A page gets its own consent
// prompt even when iOS has already granted the host app both permissions.
@MainActor
final class MosaicDictation: NSObject, WKScriptMessageHandlerWithReply {
    var enabled = false {
        didSet { if !enabled { reset() } }
    }
    private var consent = false
    private var active: Utterance?
    private weak var prompt: UIAlertController?

    func reset() {
        consent = false
        cancel()
    }

    private func cancel() {
        prompt?.dismiss(animated: false)
        prompt = nil
        active?.finish(error: "cancelled")
        active = nil
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard frame.isMainFrame, origin.protocol == "http", origin.host == "127.0.0.1",
              origin.port == 3200, let web = message.webView,
              let body = message.body as? [String: String], let id = body["id"],
              id.hasPrefix("dictation-"), UUID(uuidString: String(id.dropFirst(10))) != nil
        else { replyHandler(nil, "not-allowed"); return }

        switch body["action"] {
        case "abort", "stop":
            if active?.id == id {
                if body["action"] == "abort" { cancel() } else { active?.stop() }
            }
            replyHandler(nil, nil)
        case "start":
            guard enabled, UIApplication.shared.applicationState == .active,
                  let presenter = web.window?.rootViewController
            else { replyHandler(nil, "cancelled"); return }
            cancel()
            let run = Utterance(id: id, reply: replyHandler) { [weak web] text in
                // Target the initiating frame. A navigation must never
                // deliver a transcript to the next page.
                web?.callAsyncJavaScript("window.dispatchEvent(new CustomEvent(id, {detail: text}))",
                                         arguments: ["id": id, "text": text], in: frame, in: .page,
                                         completionHandler: nil)
            }
            active = run
            if consent { run.start(); return }
            guard presenter.presentedViewController == nil else { cancel(); return }
            let alert = UIAlertController(title: "Dictate in Mosaic?",
                message: "Apple may process audio to turn speech into a draft. Listening continues through pauses. Tap the square to stop.",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self, weak run] _ in
                if self?.active === run { self?.cancel() }
            })
            alert.addAction(UIAlertAction(title: "Allow dictation", style: .default) { [weak self, weak run] _ in
                guard let self, let run, self.active === run else { return }
                self.prompt = nil
                self.consent = true
                run.start()
            })
            prompt = alert
            presenter.present(alert, animated: true)
        default:
            replyHandler(nil, "unknown-action")
        }
    }
}

@MainActor
private final class Utterance {
    let id: String
    private var reply: ((Any?, String?) -> Void)?
    private var update: ((Any) -> Void)?
    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var recording = false
    private var last: [String: Any]?
    private var timeout: Task<Void, Never>?

    init(id: String, reply: @escaping (Any?, String?) -> Void, update: @escaping (Any) -> Void) {
        self.id = id
        self.reply = reply
        self.update = update
    }

    func start() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self, self.reply != nil else { return }
                guard status == .authorized else { self.finish(error: "not-allowed"); return }
                AVAudioSession.sharedInstance().requestRecordPermission { [weak self] allowed in
                    DispatchQueue.main.async {
                        guard let self, self.reply != nil else { return }
                        guard allowed else { self.finish(error: "not-allowed"); return }
                        do { try self.record() } catch { self.finish(error: "audio-capture") }
                    }
                }
            }
        }
    }

    private func record() throws {
        guard let speech = SFSpeechRecognizer(), speech.isAvailable else {
            finish(error: "service-unavailable")
            return
        }
        recognizer = speech
        request.taskHint = .dictation
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = speech.supportsOnDeviceRecognition
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            finish(error: "audio-capture")
            return
        }
        task = speech.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.reply != nil else { return }
                if let result {
                    let transcript = result.bestTranscription
                    if !transcript.formattedString.isEmpty {
                        if self.recording { self.deadline(seconds: 45) }
                        let start = transcript.segments.first?.timestamp ?? 0
                        let tail = transcript.segments.last
                        let end = (tail?.timestamp ?? start) + (tail?.duration ?? 0)
                        // Only timed segments can overlap a later correction.
                        // NSRange and JavaScript both count UTF-16 code units.
                        let cuts = transcript.segments.compactMap { segment -> [Double]? in
                            guard segment.duration > 0 else { return nil }
                            return [segment.timestamp + segment.duration, Double(NSMaxRange(segment.substringRange))]
                        }
                        let phrase: [String: Any] = [
                            "text": transcript.formattedString, "start": start, "end": end,
                            "complete": result.speechRecognitionMetadata != nil, "cuts": cuts
                        ]
                        self.last = phrase
                        if !result.isFinal { self.update?(phrase) }
                    }
                }
                if result?.isFinal == true || error != nil {
                    // Never retry an interrupted or unavailable microphone.
                    if let failure = error as NSError?, self.recording,
                       !(failure.domain == "kAFAssistantErrorDomain" && failure.code == 1110) {
                        self.finish(error: "interrupted")
                    } else {
                        self.finish(error: self.last == nil ? "no-input" : nil)
                    }
                }
            }
        }
        Self.capture(input, format, request) { [weak self] in self?.update?("") }
        recording = true
        engine.prepare()
        try engine.start()
        deadline(seconds: 15)
    }

    // The tap runs on the audio thread. Signal readiness with the first
    // buffer, never just because the engine accepted a start request.
    private nonisolated static func capture(_ input: AVAudioInputNode, _ format: AVAudioFormat,
                                            _ request: SFSpeechAudioBufferRecognitionRequest,
                                            started: @escaping @MainActor () -> Void) {
        var first = true
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            request.append(buffer)
            if first {
                first = false
                DispatchQueue.main.async { started() }
            }
        }
    }

    private func deadline(seconds: UInt64) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard let self else { return }
            self.finish(error: self.last == nil ? "no-input" : nil)
        }
    }

    private func stopAudio() {
        guard recording else { return }
        recording = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request.endAudio()
    }

    func stop() {
        stopAudio()
        deadline(seconds: 3)
    }

    func finish(error: String?) {
        guard let reply else { return }
        self.reply = nil
        update = nil
        timeout?.cancel()
        stopAudio()
        task?.cancel()
        task = nil
        if recognizer != nil {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        reply(error == nil ? last : nil, error)
    }
}
