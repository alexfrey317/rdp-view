import SwiftUI

struct DeckMobile: View {
    let showOptions: () -> Void
    let disconnect: () -> Void
    @Environment(\.displayScale) private var scale
    @Environment(\.scenePhase) private var phase
    @State private var image: UIImage?
    @State private var pinned: (CGFloat, CGFloat)?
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
                    DeckSurface(image: image, pinned: pinned, typing: typing, showOptions: showOptions)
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
                                   "height": Int(bounds.size.height), "scale": scale, "localList": true])
                        deadline = .now + .seconds(12)
                    }
                    // Request the next paint before decoding this one off the UI thread.
                    let local = count > 3 && buffer[0] == 3
                    let offset = local ? 3 : 1
                    if count > offset, let frame = UIImage(data: Data(buffer[offset..<count]), scale: scale) {
                        let ready = await frame.byPreparingForDisplay()
                        guard !Task.isCancelled else { return }
                        pinned = local ? (CGFloat(buffer[1]), CGFloat(buffer[2])) : nil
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
    let pinned: (CGFloat, CGFloat)?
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
        view.display(image, pinned: pinned)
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
        list.contentInsetAdjustmentBehavior = .never
        list.addSubview(rows)
        addSubview(list)
        addSubview(header)
        addSubview(footer)
        let pan = remotePan
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    private lazy var remotePan = UIPanGestureRecognizer(target: self, action: #selector(scroll))

    required init?(coder: NSCoder) { nil }

    @objc private func options() { showOptions?() }

    @objc private func tap(_ gesture: UITapGestureRecognizer) {
        var point = gesture.location(in: self)
        if let (top, bottom) = bands {
            if point.y >= bounds.height - bottom {
                point.y += fullHeight - bounds.height
            } else if point.y >= top {
                guard !list.isDecelerating else { return }
                point.y += list.contentOffset.y
                guard point.y >= top && point.y < fullHeight - bottom else { return }
            }
        }
        DeckMobile.send(["type": "tap", "x": point.x, "y": point.y,
                         "listHeight": bands == nil ? 0 : Int(fullHeight.rounded())])
    }

    private let list = UIScrollView()
    private let rows = UIView()
    private let header = UIView()
    private let footer = UIView()
    private var fullHeight: CGFloat = 0
    private var bands: (CGFloat, CGFloat)?

    func display(_ frame: UIImage, pinned: (CGFloat, CGFloat)?) {
        fullHeight = frame.size.height
        bands = pinned
        image = pinned == nil ? frame : nil
        for part in [header, rows, footer] {
            part.layer.contents = pinned == nil ? nil : frame.cgImage
        }
        header.isHidden = pinned == nil
        footer.isHidden = pinned == nil
        list.isHidden = pinned == nil
        remotePan.isEnabled = pinned == nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = fullHeight
        guard let (top, bottom) = bands, height > top + bottom else { return }
        let width = bounds.width
        // All three layers share a single decoded image. Only the middle one moves.
        header.frame = CGRect(x: 0, y: 0, width: width, height: top)
        footer.frame = CGRect(x: 0, y: bounds.height - bottom, width: width, height: bottom)
        list.frame = CGRect(x: 0, y: top, width: width, height: max(0, bounds.height - top - bottom))
        rows.frame = CGRect(x: 0, y: 0, width: width, height: height - top - bottom)
        for (part, y) in [(header, CGFloat.zero), (rows, top), (footer, height - bottom)] {
            part.layer.contentsRect = CGRect(x: 0, y: y / height, width: 1, height: part.bounds.height / height)
        }
        list.contentSize = rows.bounds.size
        if !list.isDragging && !list.isDecelerating {
            let bottomOffset = max(0, list.contentSize.height - list.bounds.height)
            if list.contentOffset.y > bottomOffset {
                list.contentOffset = CGPoint(x: 0, y: bottomOffset)
            }
        }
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
