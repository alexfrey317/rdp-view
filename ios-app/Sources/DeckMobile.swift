import SwiftUI

struct DeckMobile: View {
    let showOptions: () -> Void
    let disconnect: () -> Void
    @Environment(\.displayScale) private var scale
    @Environment(\.scenePhase) private var phase
    @State private var image: UIImage?
    @State private var typing = false
    @State private var failed = false
    @State private var retry = 0

    @discardableResult
    static func send(_ input: [String: Any]) -> Bool {
        guard let bytes = try? JSONSerialization.data(withJSONObject: input),
              let json = String(data: bytes, encoding: .utf8) else { return false }
        return json.withCString { rdpview_deck_input($0) != 0 }
    }

    var body: some View {
        GeometryReader { bounds in
            ZStack {
                if let image, !failed {
                    DeckSurface(image: image, typing: typing, showOptions: showOptions)
                } else {
                    VStack(spacing: 16) {
                        if failed {
                            Text("Couldn’t load Deck on the workstation.")
                            Button("Try again") {
                                failed = false
                                retry += 1
                                Self.send(["type": "reload"])
                            }
                        } else {
                            ProgressView("Opening Deck…")
                        }
                        Button("Disconnect", action: disconnect)
                    }
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
            .task(id: phase == .active ? bounds.size : .zero) {
                guard phase == .active, bounds.size.width > 0, bounds.size.height > 0 else { return }
                var buffer = [UInt8](repeating: 0, count: 2_097_152)
                var deadline = ContinuousClock.now
                var waiting = false
                while !Task.isCancelled {
                    let count = buffer.withUnsafeMutableBufferPointer { rdpview_deck_frame($0.baseAddress, $0.count) }
                    if count > 0 {
                        waiting = false
                        deadline = .now
                        failed = buffer[0] == 2
                        typing = buffer[0] == 1
                    }
                    if ContinuousClock.now >= deadline {
                        if waiting { failed = true }
                        waiting = true
                        Self.send(["type": "frame", "width": Int(bounds.size.width),
                                   "height": Int(bounds.size.height), "scale": scale])
                        deadline = .now + .seconds(12)
                    }
                    // Request the next paint before decoding this one off the UI thread.
                    if count > 1, let frame = UIImage(data: Data(buffer[1..<count]), scale: scale) {
                        let ready = await frame.byPreparingForDisplay()
                        guard !Task.isCancelled else { return }
                        image = ready ?? frame
                    } else {
                        try? await Task.sleep(nanoseconds: failed ? 500_000_000 : 8_000_000)
                    }
                }
            }
            .id(retry)
        }
    }
}

private struct DeckSurface: UIViewRepresentable {
    let image: UIImage
    let typing: Bool
    let showOptions: () -> Void

    func makeUIView(context: Context) -> DeckInputView {
        let view = DeckInputView(frame: .zero)
        view.showOptions = showOptions
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DeckInputView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateUIView(_ view: DeckInputView, context: Context) {
        view.image = image
        if typing && !view.isFirstResponder { view.becomeFirstResponder() }
        if !typing && view.isFirstResponder { view.resignFirstResponder() }
    }
}

private final class DeckInputView: UIImageView, UIKeyInput {
    var showOptions: (() -> Void)?
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    func insertText(_ text: String) {
        DeckMobile.send(["type": "text", "text": text])
    }
    func deleteBackward() { DeckMobile.send(["type": "backspace"]) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = true
        let menu = UITapGestureRecognizer(target: self, action: #selector(options))
        menu.numberOfTouchesRequired = 2
        addGestureRecognizer(menu)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(scroll))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func options() { showOptions?() }

    @objc private func tap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        DeckMobile.send(["type": "tap", "x": point.x, "y": point.y])
    }

    private var lastScroll: TimeInterval = 0

    @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        let now = ProcessInfo.processInfo.systemUptime
        if gesture.state == .changed && now - lastScroll < 0.025 { return }
        let delta = gesture.translation(in: self)
        guard delta != .zero else { return }
        if DeckMobile.send(["type": "scroll", "x": point.x, "y": point.y,
                            "dx": -delta.x, "dy": -delta.y]) {
            lastScroll = now
            gesture.setTranslation(.zero, in: self)
        }
    }
}
