import SwiftUI

struct DeckDesktop: View {
    @State private var draft = ""
    @State private var frame: UIImage?
    @State private var oversized = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 0) {
            if oversized {
                Text("Desktop too large. Disconnect and reconnect at a smaller resolution.")
                    .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let frame {
                RemoteScreen(frame: frame)
            } else {
                ProgressView("Waiting for the Windows desktop…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Button("Switch window") { rdpview_key(0x0f, 0x38, 0) }
                        Button("Next tab") { rdpview_key(0x0f, 0x1d, 0) }
                        Button("Esc") { rdpview_key(1, 0, 0) }
                        Button("Tab") { rdpview_key(0x0f, 0, 0) }
                        Button("⌫") { rdpview_key(0x0e, 0, 0) }.accessibilityLabel("Backspace")
                        Button("←") { rdpview_key(0x4b, 0, 1) }
                        Button("↑") { rdpview_key(0x48, 0, 1) }
                        Button("↓") { rdpview_key(0x50, 0, 1) }
                        Button("→") { rdpview_key(0x4d, 0, 1) }
                    }.buttonStyle(.bordered).font(.subheadline)
                }
                HStack {
                    TextField("Type in the focused window", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .submitLabel(.send).onSubmit(send)
                    Button("Type", action: send)
                        .disabled(draft.isEmpty || draft.utf8.count > 4096)
                    Button { rdpview_key(0x1c, 0, 0) } label: {
                        Image(systemName: "return").frame(width: 42, height: 40)
                    }.accessibilityLabel("Enter")
                }
            }
            .disabled(frame == nil)
            .padding(10)
        }
        .task(id: phase) {
            guard phase == .active else { return }
            var pixels = [UInt8](repeating: 0, count: 800 * 1100 * 4)
            while !Task.isCancelled {
                let size = pixels.withUnsafeMutableBufferPointer { rdpview_frame($0.baseAddress, $0.count) }
                let width = Int(size >> 16), height = Int(size & 0xffff)
                let bytes = width * height * 4
                if bytes > 4096 * 2160 * 4 {
                    frame = nil
                    oversized = true
                    return
                }
                if bytes > pixels.count {
                    pixels = [UInt8](repeating: 0, count: bytes)
                    continue
                }
                if size != 0,
                   let source = CGDataProvider(data: Data(pixels.prefix(bytes)) as CFData),
                   let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                                       bitsPerPixel: 32, bytesPerRow: width * 4,
                                       space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                       provider: source, decode: nil, shouldInterpolate: true,
                                       intent: .defaultIntent) {
                    frame = UIImage(cgImage: image)
                }
                try? await Task.sleep(nanoseconds: 66_000_000)
            }
        }
    }

    private func send() {
        guard !draft.isEmpty, draft.utf8.count <= 4096 else { return }
        if draft.withCString({ rdpview_text($0) }) != 0 { draft = "" }
    }
}

private struct RemoteScreen: UIViewRepresentable {
    let frame: UIImage

    func makeUIView(context: Context) -> ScreenScrollView { ScreenScrollView(frame: .zero) }
    func updateUIView(_ view: ScreenScrollView, context: Context) {
        view.display(frame)
    }
}

private final class ScreenScrollView: UIScrollView, UIScrollViewDelegate {
    private let screen = UIImageView()
    private var viewport = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        backgroundColor = .black
        addSubview(screen)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
    }

    required init?(coder: NSCoder) { nil }

    func display(_ frame: UIImage) {
        if screen.image?.size != frame.size {
            zoomScale = 1
            screen.frame = CGRect(origin: .zero, size: frame.size)
            contentSize = frame.size
            viewport = .zero
            setNeedsLayout()
        }
        screen.image = frame
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let size = screen.image?.size, bounds.width > 0, bounds.height > 0,
              viewport != bounds.size else { return }
        let fit = zoomScale == minimumZoomScale || viewport == .zero
        viewport = bounds.size
        let scale = min(viewport.width / size.width, viewport.height / size.height)
        maximumZoomScale = max(3, scale * 4)
        minimumZoomScale = scale
        if fit { zoomScale = scale }
        scrollViewDidZoom(self)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { screen }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let x = max(0, (bounds.width - screen.frame.width) / 2)
        let y = max(0, (bounds.height - screen.frame.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    @objc private func tap(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: screen)
        guard screen.bounds.contains(point) else { return }
        rdpview_click(UInt16(point.x), UInt16(point.y))
    }
}
