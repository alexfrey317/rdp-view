import Foundation

@main
struct RelayGroups {
    static func main() throws {
        let data = Data(#"""
        {"type":"tabs","selection":7,"tabs":[
            {"id":1,"key":"a","title":"","url":"https://one.test/"},
            {"id":2,"key":"b","title":"","url":"https://two.test/","group":"work"},
            {"id":3,"key":"c","title":"","url":"https://three.test/","group":"personal"},
            {"id":4,"key":"d","title":"","url":"https://four.test/","group":"work"},
            {"id":5,"key":"e","title":"","url":"https://five.test/"},
            {"id":6,"key":"f","title":"","url":"https://six.test/"}
        ]}
        """#.utf8)
        let message = try JSONDecoder().decode(RelayMessage.self, from: data)
        precondition(message.selection == 7)
        let sections = TabSection.sections(message.tabs!)
        precondition(sections.map(\.group) == [nil, "work", "personal", nil])
        precondition(sections.map { $0.tabs.map(\.id) } == [[1], [2, 4], [3], [5, 6]])
        print("Chrome tab groups and selection acknowledgments passed")
    }
}
