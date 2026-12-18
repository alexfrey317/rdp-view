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
        let status = bytes[0] & 127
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
                var decoder = DeckDecoder()
                while !Task.isCancelled {
                    let count = buffer.withUnsafeMutableBufferPointer { rdpview_deck_frame($0.baseAddress, $0.count) }
                    let decoded = count > 1 ? decoder.decode(buffer, count: count, scale: scale) : nil
                    if count > 1 && decoded == nil { decoder = DeckDecoder() }
                    if count > 0 {
                        waiting = false
                        deadline = .now
                        failed = buffer[0] == 2
                        let status = buffer[0] & 127
                        typing = status == 1 || status == 5
                    }
                    if ContinuousClock.now >= deadline {
                        if waiting { failed = true }
                        waiting = true
                        Self.send(["type": "frame", "width": Int(bounds.size.width),
                                   "height": Int(bounds.size.height), "scale": scale, "localList": true,
                                   "chatWindow": true, "ack": decoder.sequence])
                        deadline = .now + .seconds(12)
                    }
                    // Request the next paint before decoding this one off the UI thread.
                    if let (frame, window) = decoded {
                        let ready = await frame.byPreparingForDisplay()
                        guard !Task.isCancelled else { return }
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
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        list.contentInsetAdjustmentBehavior = .never
        list.delegate = self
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

    private let list = UIScrollView()
    private let rows = UIView()
    private let header = UIView()
    private let footer = UIView()
    private var fullHeight: CGFloat = 0
    private var bands: ScrollWindow?

    private var pendingOffset: CGFloat?
    private var lastRequest: TimeInterval = 0
    private var taskOffset: CGFloat = 0

    func display(_ frame: UIImage, pinned: ScrollWindow?) {
        if bands?.pane == 0 { taskOffset = list.contentOffset.y }
        if let next = pinned {
            let maxY = max(0, frame.size.height - bounds.height)
            if next.pane == 0 {
                if bands?.pane != 0 { pendingOffset = taskOffset }
            } else if let old = bands, old.pane == next.pane {
                let wasAtEnd = old.below == 0 && list.contentSize.height - list.bounds.height - list.contentOffset.y < 30
                let shift = old.above - next.above
                if wasAtEnd && !list.isDragging && !list.isDecelerating && next.below == 0 {
                    pendingOffset = maxY
                } else if shift != 0 {
                    // History can be inserted above the reading position.
                    let prepended = next.above > old.above && next.below == old.below
                    pendingOffset = list.contentOffset.y + (prepended ? 0 : shift)
                }
            } else {
                pendingOffset = next.below == 0 ? maxY : maxY / 2
            }
        }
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
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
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
