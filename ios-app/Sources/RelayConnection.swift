import Foundation

struct ChromeTab: Decodable, Identifiable {
    let id: Int
    let title: String
    let url: String
    let loading: Bool

    var host: String { URL(string: url)?.host ?? "New Tab" }
}

struct RelayMessage: Decodable {
    let type: String
    let id: Int?
    let tabs: [ChromeTab]?
    let data: Data?
    let seq: Int?
    let visible: Bool?
    let message: String?
}

// Chrome native messaging uses a little-endian length followed by UTF-8 JSON.
// Reads and writes run independently so a large frame can't block touch input.
final class RelayConnection {
    private let socket: FileHandle
    private let writer = DispatchQueue(label: "Relay.input", qos: .userInteractive)

    init?(descriptor: Int32) {
        guard descriptor >= 0 else { return nil }
        #if canImport(Darwin)
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        #endif
        socket = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func stop() {
        writer.async { [socket] in shutdown(socket.fileDescriptor, Int32(SHUT_RDWR)) }
    }

    func send(_ message: [String: Any]) {
        writer.async { [socket] in
            guard let body = try? JSONSerialization.data(withJSONObject: message), body.count <= 1_048_576 else { return }
            var length = UInt32(body.count).littleEndian
            var packet = Data(bytes: &length, count: 4)
            packet.append(body)
            try? socket.write(contentsOf: packet)
        }
    }

    func receive() throws -> RelayMessage {
        let length = try read(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        guard length > 0, length <= 16_777_216 else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(RelayMessage.self, from: read(Int(length)))
    }

    private func read(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try socket.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            data.append(chunk)
        }
        return data
    }
}
