import SwiftUI

private struct ScrollWindow {
    let top, bottom: CGFloat
    var pane: UInt32 = 0
    var above: CGFloat = 0
    var below: CGFloat = 0
}

// The renderer may reuse a byte-identical prefix of the last acknowledged PNG.
// Keep the encoded bytes only for the lifetime of this foreground viewport.
private struct DeckDecoder {
    private(set) var sequence: UInt32 = 0
    private var encoded = Data()

    mutating func decode(_ bytes: [UInt8], count: Int, scale: CGFloat) -> (UIImage, ScrollWindow?)? {
        let status = bytes[0] & 63
        var start = 1
        func word(_ i: Int) -> UInt32 {
            (UInt32(bytes[i]) << 8) | UInt32(bytes[i + 1])
        }
        func number(_ i: Int) -> UInt32 {
            (word(i) << 16) | word(i + 2)
        }
        var id: UInt32 = 0
        var prefix = 0
        if bytes[0] & 128 != 0 {
            guard count >= 13 else { return nil }
            id = number(1)
            prefix = Int(number(9))
            guard prefix <= encoded.count, prefix == 0 || number(5) == sequence else { return nil }
            start = 13
        }
        var window: ScrollWindow?
        if status == 3 {
            guard count >= start + 2 else { return nil }
            window = ScrollWindow(top: CGFloat(bytes[start]), bottom: CGFloat(bytes[start + 1]))
            start += 2
        } else if status == 4 || status == 5 {
            guard count >= start + 16 else { return nil }
            window = ScrollWindow(top: CGFloat(word(start)), bottom: CGFloat(word(start + 2)),
                                  pane: number(start + 4), above: CGFloat(number(start + 8)),
                                  below: CGFloat(number(start + 12)))
            start += 16
        }
        guard prefix + count - start <= bytes.count else { return nil }
        encoded.removeSubrange(prefix..<encoded.count)
        encoded.append(contentsOf: bytes[start..<count])
        guard let frame = UIImage(data: encoded, scale: scale) else { return nil }
        sequence = id
        return (frame, window)
    }
}

struct DeckMobile: View {
    let showOptions: () -> Void
    let disconnect: () -> Void
    @Environment(\.displayScale) private var scale
    @Environment(\.scenePhase) private var phase
    @State private var image: UIImage?
    @State private var pinned: ScrollWindow?
    @State private var canGoBack = false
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
                    DeckSurface(image: image, pinned: pinned, canGoBack: canGoBack, typing: typing, showOptions: showOptions)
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
                var decoder = DeckDecoder()
                while !Task.isCancelled {
                    let count = buffer.withUnsafeMutableBufferPointer { rdpview_deck_frame($0.baseAddress, $0.count) }
                    // Ignore a late WebKit response after switching to image view.
                    if count > 0 && (buffer[0] == 6 || buffer[0] == 7) { continue }
                    let decoded = count > 1 ? decoder.decode(buffer, count: count, scale: scale) : nil
                    if count > 1 && decoded == nil { decoder = DeckDecoder() }
                    if count > 0 {
                        waiting = false
                        deadline = .now
                        failed = buffer[0] == 2
                        let status = buffer[0] & 63
                        typing = status == 1 || status == 5
                    }
                    if ContinuousClock.now >= deadline {
                        if waiting { failed = true }
                        waiting = true
                        Self.send(["type": "frame", "width": Int(bounds.size.width),
                                   "height": Int(bounds.size.height), "scale": scale, "localList": true,
                                   "chatWindow": true, "navigation": true, "ack": decoder.sequence])
                        deadline = .now + .seconds(12)
                    }
                    // Request the next paint before decoding this one off the UI thread.
                    if let (frame, window) = decoded {
                        let ready = await frame.byPreparingForDisplay()
                        guard !Task.isCancelled else { return }
                        canGoBack = buffer[0] & 64 != 0
                        pinned = window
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
    let pinned: ScrollWindow?
    let canGoBack: Bool
    let typing: Bool
    let showOptions: () -> Void

    func makeUIView(context: Context) -> DeckContainer {
        let container = DeckContainer(frame: .zero)
        container.surface.showOptions = showOptions
        return container
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DeckContainer, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateUIView(_ container: DeckContainer, context: Context) {
        let view = container.surface
        view.display(image, pinned: pinned)
        view.backSwipe.isEnabled = canGoBack
        if typing && !view.isFirstResponder { view.becomeFirstResponder() }
        if !typing && view.isFirstResponder { view.resignFirstResponder() }
    }
}

// SwiftUI controls the outer view's geometry throughout an interactive swipe.
private final class DeckContainer: UIView {
    let surface = DeckInputView(frame: .zero)

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        surface.frame = bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(surface)
    }

    required init?(coder: NSCoder) { nil }
}

private final class DeckInputView: UIImageView, UIKeyInput, UIScrollViewDelegate {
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
        let tap = UITapGestureRecognizer(target: self, action: #selector(tap))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
        list.contentInsetAdjustmentBehavior = .never
        list.delegate = self
        list.addSubview(rows)
        addSubview(list)
        addSubview(header)
        addSubview(footer)
        jump.setImage(UIImage(systemName: "arrow.down"), for: .normal)
        jump.accessibilityLabel = "Go to the latest message"
        jump.backgroundColor = .secondarySystemBackground
        jump.layer.cornerRadius = 18
        jump.addTarget(self, action: #selector(latest), for: .touchUpInside)
        jump.isHidden = true
        addSubview(jump)
        backSwipe.edges = .left
        addGestureRecognizer(backSwipe)
        list.panGestureRecognizer.require(toFail: backSwipe)
        remotePan.require(toFail: backSwipe)
        let pan = remotePan
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    lazy var backSwipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swipeBack))

    @objc private func swipeBack(_ gesture: UIScreenEdgePanGestureRecognizer) {
        let distance = max(0, gesture.translation(in: superview).x)
        switch gesture.state {
        case .began, .changed:
            transform = CGAffineTransform(translationX: distance, y: 0)
        default:
            // Match Deck's own left-edge swipe threshold and cancellation behavior.
            let commit = gesture.state == .ended && distance > min(100, bounds.width * 0.3)
            if commit { DeckMobile.send(["type": "back"]) }
            UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.transform = .identity
            }
        }
    }

    private lazy var remotePan = UIPanGestureRecognizer(target: self, action: #selector(scroll))

    required init?(coder: NSCoder) { nil }

    @objc private func options() { showOptions?() }

    @objc private func tap(_ gesture: UITapGestureRecognizer) {
        var point = gesture.location(in: self)
        if !jump.isHidden && jump.frame.contains(point) { return }
        if let bands {
            let (top, bottom) = (bands.top, bands.bottom)
            if point.y >= bounds.height - bottom {
                point.y += fullHeight - bounds.height
            } else if point.y >= top {
                guard !list.isDecelerating else { return }
                point.y += list.contentOffset.y
                guard point.y >= top && point.y < fullHeight - bottom else { return }
            }
        }
        DeckMobile.send(["type": "tap", "x": point.x, "y": point.y,
                         "listHeight": bands == nil ? 0 : Int(fullHeight.rounded()),
                         "pane": bands?.pane ?? 0, "above": bands?.above ?? 0])
    }

    private var jumpingTo: UInt32?
    private let jump = UIButton(type: .system)
    @objc private func latest() {
        guard let window = bands, window.pane != 0 else { return }
        if window.below == 0 {
            list.setContentOffset(CGPoint(x: 0, y: max(0, list.contentSize.height - list.bounds.height)), animated: true)
        } else {
            if DeckMobile.send(["type": "shift", "pane": window.pane, "above": window.above, "latest": true]) {
                jumpingTo = window.pane
            }
        }
    }

    private func updateJump() {
        let remaining = list.contentSize.height - list.bounds.height - list.contentOffset.y
        jump.isHidden = (bands?.pane ?? 0) == 0 || (bands?.below == 0 && remaining < 60)
    }

    private let list = UIScrollView()
    private let rows = UIView()
    private let header = UIView()
    private let footer = UIView()
    private var fullHeight: CGFloat = 0
    private var bands: ScrollWindow?

    private var pendingOffset: CGFloat?
    private var lastRequest: TimeInterval = 0
    private var taskOffset: CGFloat = 0
    private var savedChat: (window: ScrollWindow, offset: CGFloat, atEnd: Bool)?

    func display(_ frame: UIImage, pinned: ScrollWindow?) {
        if let current = bands {
            if current.pane == 0 {
                taskOffset = list.contentOffset.y
            } else {
                let remaining = list.contentSize.height - list.bounds.height - list.contentOffset.y
                savedChat = (current, list.contentOffset.y, current.below == 0 && remaining < 30)
            }
        }
        pendingOffset = nil
        if let next = pinned {
            let maxY = max(0, frame.size.height - bounds.height)
            if next.pane == 0 {
                if bands?.pane != 0 { pendingOffset = taskOffset }
            } else if let savedChat, savedChat.window.pane == next.pane {
                let old = savedChat.window
                let shift = old.above - next.above
                if jumpingTo == next.pane && next.below == 0 {
                    jumpingTo = nil
                    pendingOffset = maxY
                } else if savedChat.atEnd && !list.isDragging && !list.isDecelerating && next.below == 0 {
                    pendingOffset = maxY
                } else if shift != 0 || bands == nil {
                    // History can be inserted above the reading position.
                    let prepended = old.below > 0 && next.above > old.above && next.below == old.below
                    pendingOffset = savedChat.offset + (prepended ? 0 : shift)
                }
            } else {
                pendingOffset = next.below == 0 ? maxY : maxY / 2
            }
        }
        if pinned?.pane != jumpingTo { jumpingTo = nil }
        fullHeight = frame.size.height
        bands = pinned
        image = pinned == nil ? frame : nil
        for part in [header, rows, footer] {
            part.layer.contents = pinned == nil ? nil : frame.cgImage
        }
        header.isHidden = pinned == nil
        footer.isHidden = pinned == nil
        list.isHidden = pinned == nil
        if pinned == nil { jump.isHidden = true }
        remotePan.isEnabled = pinned == nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = fullHeight
        guard let bands, height > bands.top + bands.bottom else { return }
        let (top, bottom) = (bands.top, bands.bottom)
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
        if let target = pendingOffset, bounds.height > 0 {
            pendingOffset = nil
            let limit = max(0, list.contentSize.height - list.bounds.height)
            list.contentOffset = CGPoint(x: 0, y: min(limit, max(0, target)))
        }
        if !list.isDragging && !list.isDecelerating {
            let bottomOffset = max(0, list.contentSize.height - list.bounds.height)
            if list.contentOffset.y > bottomOffset {
                list.contentOffset = CGPoint(x: 0, y: bottomOffset)
            }
        }
        jump.frame = CGRect(x: width / 2 - 18, y: list.frame.maxY - 48, width: 36, height: 36)
        updateJump()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateJump()
        guard let window = bands, window.pane != 0, pendingOffset == nil,
              list.isDragging || list.isDecelerating else { return }
        let y = list.contentOffset.y
        let range = list.contentSize.height - list.bounds.height
        let threshold = min(360, range * 0.3)
        let up = y < threshold && window.above > 0
        guard range > 0, up || (range - y < threshold && window.below > 0) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastRequest > 0.12 else { return }
        if DeckMobile.send(["type": "shift", "pane": window.pane, "above": window.above,
                            "dy": (up ? -1 : 1) * range * 0.52]) {
            lastRequest = now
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
