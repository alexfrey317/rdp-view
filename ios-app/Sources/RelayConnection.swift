import Foundation

struct ChromeTab: Decodable, Identifiable {
    let id: Int
    let key: String
    let title: String
    let url: String
    let group: String?

    var host: String { URL(string: url)?.host ?? "New Tab" }
}

// Keep ungrouped tabs in place. With several Chrome windows, their strip
// indices can interleave, so collect each group at its first occurrence.
struct TabSection: Identifiable {
    let group: String?
    var tabs: [ChromeTab]
    var id: String { group ?? "tab-\(tabs[0].id)" }

    static func sections(_ tabs: [ChromeTab]) -> [TabSection] {
        var result = [TabSection]()
        var positions = [String: Int]()
        for tab in tabs {
            if let group = tab.group, let index = positions[group] {
                result[index].tabs.append(tab)
            } else if tab.group == nil, let last = result.indices.last, result[last].group == nil {
                result[last].tabs.append(tab)
            } else {
                if let group = tab.group { positions[group] = result.count }
                result.append(TabSection(group: tab.group, tabs: [tab]))
            }
        }
        return result
    }
}

struct RelayMessage: Decodable {
    let type: String
    let desktop: Bool?
    let document: String?
    let loader: String?
    let content: String?
    let url: String?
    let revision: Int?
    let selection: Int?
    let id: Int?
    let tabs: [ChromeTab]?
    let message: String?
}

// Chrome native messaging uses a little-endian length followed by UTF-8 JSON.
// Keep blocking pipe I/O off the UI thread.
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
