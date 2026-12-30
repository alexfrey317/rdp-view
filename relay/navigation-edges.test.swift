import Foundation

@main
struct RelayNavigationEdges {
    static func main() {
        let a = URL(string: "https://example.org/a")!
        let b = URL(string: "https://example.org/b")!
        var sync = RelayNavigation()
        precondition(sync.received(a))
        precondition(sync.send(b))
        precondition(sync.send(a, history: true))
        precondition(sync.received(b), "Desktop navigation after a quick round trip must be applied")
        for fragment in ["#/callback?access_token=sample", "#login?id_token=sample", "#route?co%64e=sample"] {
            precondition(!RelayNavigation.shareable(URL(string: a.absoluteString + fragment)!))
        }
        print("Quick round trips and sign-in fragment checks passed")
    }
}
