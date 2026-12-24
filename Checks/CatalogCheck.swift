import Foundation

@main enum CatalogCheck {
    static func main() throws {
        let page = URL(string: "https://books.example.org/reader/library?size=12")!
        let origin = try CatalogAddress.origin(page)
        precondition(origin.absoluteString == "https://books.example.org/")
        for bad in ["http://example.org/opds", "https://secret:pass@books.example.org/private",
                    "file:///etc", "https://books.example.org:0"] {
            precondition((try? CatalogAddress.origin(URL(string: bad)!)) == nil)
        }
        let local = try CatalogAddress.origin(URL(string: "http://192.168.0.1:8080/opds")!)
        precondition(!CatalogAddress.permits(URL(string: "http://192.168.0.1:9000/opds")!, origin: local))
        func parse(_ items: String) throws -> CatalogPage {
            let xml = #"<feed xmlns="http://www.w3.org/2005/Atom">"# + items + "</feed>"
            return try CatalogParser(page: page, origin: origin).decode(Data(xml.utf8))
        }
        let book = """
            <entry><title><![CDATA[第 3 话 / 风暴]]></title>
            <link rel="http://opds-spec.org/acquisition" href="/reader/download?id=3" type="application/vnd.comicbook+zip"/></entry>
            """
        let document = """
            <link rel="next" href="?page=2&amp;size=12"/>
            <entry><title>北岸邮局</title><link type="application/atom+xml;profile=opds-catalog" href="series/3"/></entry>
            \(book)\(book)
            <entry><title>other</title><link type="application/atom+xml" href="https://not.example.org/books"/></entry>
            <entry><title>external</title><link rel="http://opds-spec.org/acquisition" href="//bad.example/a.pdf"/></entry>
            <entry><title>sample</title><link rel="http://opds-spec.org/acquisition/sample" href="book.cbz"/></entry>
            <entry><title>entry</title><link rel="http://opds-spec.org/acquisition/open-access" href="book.pdf"/></entry>
            """
        let result = try parse(document)
        precondition(result.items.map(\.title) == ["北岸邮局", "第 3 话 / 风暴", "entry"])
        precondition(result.items[0].url.absoluteString == "https://books.example.org/reader/series/3")
        precondition(result.items[0].fileExtension == nil && result.items[1].fileExtension == "cbz")
        precondition(result.items[2].filename == "entry.pdf")
        precondition(validFileName(result.items[1].filename))
        precondition(result.omitted == 4)
        precondition(result.next?.absoluteString == "https://books.example.org/reader/library?page=2&size=12")
        precondition((try? parse(String(repeating: book, count: CatalogParser.limit))) != nil)
        precondition((try? parse(String(repeating: book, count: CatalogParser.limit + 1))) == nil)
        precondition((try? parse("<!DOCTYPE feed>")) == nil)
        precondition((try? parse("<entry>")) == nil)
        let old = Data(#"[{"id":"old","pageKey":"001","pageNumber":0,"date":121}]"#.utf8)
        var marks = try JSONDecoder().decode([ReaderBookmark].self, from: old)
        precondition(marks.count == 1 && marks[0].note == nil && marks[0].noteCreatedAt == nil)
        marks[0].note = "山那边的灯塔"
        marks[0].noteCreatedAt = Date(timeIntervalSinceReferenceDate: 125)
        let restored = try JSONDecoder().decode([ReaderBookmark].self, from: JSONEncoder().encode(marks))
        precondition(restored == marks)
        print("PASS: OPDS page limits, origin, links, filenames, old bookmarks and new note round trip")
    }
}
