import CoreGraphics
import CoreText
import Foundation
import PDFKit

@main enum OnlinePDFCheck {
    static func main() async throws {
        if CommandLine.arguments[1] == "--fixture" {
            let url = URL(fileURLWithPath: CommandLine.arguments[2])
            try fixture(url)
            let document = PDFDocument(url: url)!
            try require(document.write(to: url.deletingLastPathComponent().appending(path: "owner.pdf"), withOptions: [
                .ownerPasswordOption: "fixture-owner", .userPasswordOption: "", .accessPermissionsOption: NSNumber(value: 0)]), "Create owner-protected fixture")
            try require(document.write(to: url.deletingLastPathComponent().appending(path: "locked.pdf"), withOptions: [
                .ownerPasswordOption: "fixture-owner", .userPasswordOption: "fixture-reader"]), "Create locked fixture")
            return
        }
        if CommandLine.arguments[1] == "--fixture-large" {
            let url = URL(fileURLWithPath: CommandLine.arguments[2])
            try fixture(url, pages: 176)
            let document = PDFDocument(url: url)!
            try require(document.write(to: url, withOptions: [.ownerPasswordOption: "fixture-owner", .userPasswordOption: ""]), "Create large protected PDF")
            return
        }
        let baseline = CommandLine.arguments[1] == "--baseline-owner"
        let port = CommandLine.arguments[baseline ? 2 : 1]
        let root = URL(string: "http://127.0.0.1:\(port)/dav/")!
        let source = DAVSource(name: "Check", root: root, username: "reader")
        let client = DAVClient(source: source, password: "local-test")
        if baseline {
            let local = PDFDocument(url: URL(fileURLWithPath: CommandLine.arguments[3]))!
            try require(local.isEncrypted && !local.isLocked && local.pageCount == 24, "Protected PDF opens locally without a password")
            try require(!local.allowsCopying && !local.allowsPrinting, "Protected fixture has real permission restrictions")
            do {
                _ = try await RemotePDF(client: client, url: root.appending(path: "owner.pdf")).count()
                throw NSError(domain: "Expected old online reader to reproduce the failure", code: 1)
            } catch ComicError.invalidArchive {
                print("REPRODUCED: 0.1.4 rejects a protected PDF that opens locally without a password")
            }
            return
        }
        let pdf = RemotePDF(client: client, url: root.appending(path: "book.pdf"))
        try require(try await pdf.count() == 24, "Remote PDF page count")
        let first = try await pdf.page(0)
        #if !LEGACY_READER
        if CommandLine.arguments.contains("--cancelled-prefetch") {
            let cancelled = Task {
                do { try await Task.sleep(for: .seconds(60)) } catch is CancellationError { }
                return try await pdf.page(1)
            }
            cancelled.cancel()
            do {
                _ = try await cancelled.value
                throw NSError(domain: "Expected cancelled PDF prefetch", code: 1)
            } catch is CancellationError { }
            try require(FileManager.default.fileExists(atPath: first.path), "Queued cancellation preserves the existing page cache")
            try require(try await pdf.page(0) == first, "Warm page remains in the same online PDF session")
            print("PASS: cancelled prefetch keeps the warm PDF page cache")
            return
        }
        #endif
        try require(PDFDocument(url: first)?.pageCount == 1, "First page remains a vector PDF")
        let firstData = try Data(contentsOf: first)
        let tenth = try await pdf.page(9)
        let tenthPDF = PDFDocument(url: tenth)
        try require(tenthPDF?.string?.contains("REMOTE PDF 10") == true, "Random page, not sequential full download")
        try require(tenthPDF?.page(at: 0)?.bounds(for: .cropBox).size == CGSize(width: 860, height: 580), "PDF crop and rotation preserved")
        try require(try Data(contentsOf: await pdf.page(0)) == firstData, "Current-session page cache")
        // The server refuses all ordinary GETs for book.pdf. It also counts bytes
        // to prove the PDF reader did not just download the complete file.
        let session = client.makeSession()
        defer { session.invalidateAndCancel() }
        let (statsData, _) = try await session.data(from: root.appending(path: "stats"))
        let stats = try JSONSerialization.jsonObject(with: statsData) as! [String: Int]
        try require(stats["plain_gets"] == 0, "No complete-PDF request")
        try require(stats["bytes_sent"]! < stats["file_size"]! / 2, "Two pages transferred less than half the document")
        #if !LEGACY_READER
        // Keep nine nearby vector pages, including the first one, then prove
        // LRU eviction and memory-pressure recovery still return real content.
        for index in 1...7 { _ = try await pdf.pageData(index) }
        try require(FileManager.default.fileExists(atPath: first.path), "Nine-page nearby window retained the first page")
        let (warmData, _) = try await session.data(from: root.appending(path: "stats"))
        let warm = try JSONSerialization.jsonObject(with: warmData) as! [String: Int]
        _ = try await pdf.pageData(0)
        let (reusedData, _) = try await session.data(from: root.appending(path: "stats"))
        let reused = try JSONSerialization.jsonObject(with: reusedData) as! [String: Int]
        try require(reused["bytes_sent"] == warm["bytes_sent"], "Warm page causes no network transfer")
        for index in 10...19 { _ = try await pdf.pageData(index) }
        try require(!FileManager.default.fileExists(atPath: first.path), "Vector cache remains bounded and evicts old pages")
        await pdf.trimMemory()
        let recovered = PDFDocument(data: try await pdf.pageData(0))
        try require(recovered?.string?.contains("REMOTE PDF 1") == true, "Reopens after file eviction and memory-pressure trim")
        print("PASS: nine nearby PDF pages retained, warm revisit transfers zero bytes, LRU eviction and memory-pressure recovery")
        #endif
        for name in ["no-range.pdf", "truncated.pdf", "unauthorized.pdf", "changed.pdf"] {
            do {
                let bad = RemotePDF(client: client, url: root.appending(path: name))
                _ = try await bad.count()
                throw NSError(domain: "Invalid server accepted: " + name, code: 1)
            } catch ComicError.remote { }
        }
        let protected = RemotePDF(client: client, url: root.appending(path: "owner.pdf"))
        try require(try await protected.count() == 24, "Owner-protected PDF opens online")
        let protectedPage = PDFDocument(data: try await protected.pageData(0))
        try require(protectedPage?.string?.contains("REMOTE PDF 1") == true, "Protected online page retains real content")
        do {
            _ = try await RemotePDF(client: client, url: root.appending(path: "locked.pdf")).count()
            throw NSError(domain: "Locked PDF was incorrectly accepted", code: 1)
        } catch ComicError.lockedPDF { }
        if let flag = CommandLine.arguments.firstIndex(of: "--real") {
            let originalURL = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
            let originalBytes = try Data(contentsOf: originalURL)
            let localKit = PDFDocument(url: originalURL)!
            try require(originalBytes.count == 143189623 && localKit.pageCount == 567 && !localKit.isLocked,
                        "Exact supplied PDF opens locally")
            let provider = CGDataProvider(url: originalURL as CFURL)!
            let reference = CGPDFDocument(provider)!
            if !reference.isUnlocked { _ = "".withCString { reference.unlockWithPassword($0) } }
            let real = RemotePDF(client: client, url: root.appending(path: "real.pdf"))
            try require(try await real.count() == 567, "Exact supplied PDF opens online")
            for index in [0, 3, 119, 566] {
                let data = try await real.pageData(index)
                let pagePDF = CGPDFDocument(CGDataProvider(data: data as CFData)!)!
                let expected = raster(reference.page(at: index + 1)!)
                let actual = raster(pagePDF.page(at: 1)!)
                let difference = zip(expected, actual).reduce(0.0) { $0 + Double(abs(Int($1.0) - Int($1.1))) } / Double(expected.count)
                try require(difference < 3, "Supplied PDF page \(index + 1) matches original rendering, MAE=\(difference)")
                print("PASS: supplied PDF page \(index + 1), render MAE=\(difference)")
            }
            print("PASS: EXACT USER PDF 143189623 bytes, 567 pages, AES permission encryption, online first/page4/page120/last render match")
        }
        if CommandLine.arguments.contains("--large") {
            let large = RemotePDF(client: client, url: root.appending(path: "large.pdf"))
            try require(try await large.count() == 176, "Large PDF page count")
            let first = PDFDocument(data: try await large.pageData(0))
            try require(first?.string?.contains("REMOTE PDF 1") == true, "Large PDF first page")
            let far = PDFDocument(data: try await large.pageData(119))
            try require(far?.string?.contains("REMOTE PDF 120") == true, "Large PDF random jump")
            let (data, _) = try await session.data(from: root.appending(path: "stats-large"))
            let metrics = try JSONSerialization.jsonObject(with: data) as! [String: Int]
            try require(metrics["file_size"]! > 136_000_000 && metrics["plain_gets"] == 0,
                        "A single 136MB-class PDF, without an entire-file GET")
            print("LARGE PDF TRANSFER: file=\(metrics["file_size"]!), first+120=\(metrics["bytes_sent"]!)")
            try require(metrics["bytes_sent"]! < metrics["file_size"]!, "Large PDF opens without transferring a whole-document equivalent")
            // Exercise distant reads and vector-page eviction, then
            // revisit page 1. The document must keep working after eviction.
            for index in [15, 39, 59, 79, 99, 139, 149, 159, 169, 175, 0] {
                let document = PDFDocument(data: try await large.pageData(index))
                try require(document?.string?.contains("REMOTE PDF \(index + 1)") == true, "Page after cache eviction")
            }
            let (afterData, _) = try await session.data(from: root.appending(path: "stats-large"))
            let after = try JSONSerialization.jsonObject(with: afterData) as! [String: Int]
            try require(after["bytes_sent"]! > 32 * 1024 * 1024 && after["plain_gets"] == 0,
                        "Distant reads without a complete-file request")
            print("PASS: distant reads with 150MiB byte cache; evicted first page reopens correctly (\(after["bytes_sent"]!) bytes transferred)")
            print("PASS: single protected PDF \(metrics["file_size"]!) bytes, first + page 120 read \(metrics["bytes_sent"]!) bytes, no complete download")
        }
        print("PASS: permission-protected PDFs open, password-required PDFs have a precise error")
        print("PASS: PDF count, random vector pages, bounded ranges, cache, no full download, auth/changed/truncated/unsupported errors")
        print("Transferred \(stats["bytes_sent"]!) of \(stats["file_size"]!) bytes for first + tenth page")
    }

    static func raster(_ page: CGPDFPage) -> [UInt8] {
        var output = [UInt8](repeating: 255, count: 240 * 400 * 4)
        output.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: 240, height: 400, bitsPerComponent: 8,
                                    bytesPerRow: 240 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let box = CGRect(x: 0, y: 0, width: 240, height: 400)
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(box)
            context.concatenate(page.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
        }
        return output
    }

    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: message, code: 1) }
    }

    static func fixture(_ url: URL, pages: Int = 24) throws {
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 900)
        guard let context = CGContext(url as CFURL, mediaBox: &bounds, nil) else { throw ComicError.invalidImage }
        var seed: UInt64 = 1234567
        for number in 1...pages {
            var pixels = Data(count: 512 * 512 * 3)
            pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                for i in 0..<buffer.count {
                    seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                    buffer[i] = UInt8(truncatingIfNeeded: seed)
                }
            }
            let provider = CGDataProvider(data: pixels as CFData)!
            let image = CGImage(width: 512, height: 512, bitsPerComponent: 8, bitsPerPixel: 24,
                                bytesPerRow: 512 * 3, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: [],
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(gray: 0.96, alpha: 1)); context.fill(bounds)
            context.draw(image, in: CGRect(x: 50, y: 70, width: 500, height: 650))
            let title = NSAttributedString(string: "REMOTE PDF \(number)", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 36, nil)])
            context.textPosition = CGPoint(x: 50, y: 790)
            CTLineDraw(CTLineCreateWithAttributedString(title as CFAttributedString), context)
            context.endPDFPage()
        }
        context.closePDF()
        let document = PDFDocument(url: url)!
        document.page(at: 9)!.rotation = 90
        document.page(at: 9)!.setBounds(CGRect(x: 10, y: 20, width: 580, height: 860), for: .cropBox)
        guard document.write(to: url) else { throw ComicError.invalidImage }
        print("Generated a \(pages)-page PDF with independent image resources")
    }
}
