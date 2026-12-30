import Foundation

@main
struct RelayTests {
    static func main() throws {
        let initial = URL(string: "https://example.org/")!
        let a = initial.appendingPathComponent("one")
        let b = initial.appendingPathComponent("two")
        var sync = RelayNavigation()
        precondition(sync.received(initial))
        precondition(!sync.received(initial))
        precondition(sync.send(a))
        precondition(sync.send(b))
        precondition(!sync.received(initial))
        precondition(!sync.received(a))
        precondition(!sync.received(b))
        precondition(!sync.send(b))
        precondition(!sync.send(initial.appendingPathComponent("local"), history: true))
        precondition(sync.send(a, history: true))
        precondition(!sync.received(a))
        precondition(sync.received(initial))
        precondition(!sync.received(initial))
        precondition(RelayNavigation.address(" example.org ")?.host == "example.org")
        precondition(RelayNavigation.address("localhost:3200")?.port == 3200)
        precondition(RelayNavigation.address("C++ & Swift")?.absoluteString == "https://www.google.com/search?q=C%2B%2B%20%26%20Swift")
        for address in ["file:///tmp", "javascript:alert(1)", "chrome://settings", "https://x@example.org/",
                        "https://example.org/?code=sample", "https://example.org/#access_token=sample"] {
            precondition(RelayNavigation.address(address) == nil)
            precondition(!sync.send(URL(string: address)!))
        }
        let data = Data(#"{"type":"tabs","id":1,"tabs":[{"id":1,"key":"ABC","title":"Page","url":"https://example.org/"}]}"#.utf8)
        let message = try JSONDecoder().decode(RelayMessage.self, from: data)
        precondition(message.tabs?.first?.key == "ABC" && message.id == 1)
        print("Relay URL, history, navigation echoes and tab decoding passed")
    }
}
