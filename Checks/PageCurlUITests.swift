import CoreGraphics
import XCTest

final class PageCurlUITests: XCTestCase {
    let app = XCUIApplication()
    var counter: XCUIElement { app.staticTexts["reader.pageCounter"] }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
    }

    func launchFullscreen(readerTimeout: TimeInterval = 15) {
        app.launch()
        revealReader(timeout: readerTimeout)
    }

    func revealReader(timeout readerTimeout: TimeInterval = 15) {
        let reader = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@", ["reader.book", "reader.stripViewport"])).firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: readerTimeout), "Wait for the reader to be presented before tapping")
        XCTAssertFalse(app.buttons["关闭阅读器"].exists, "Reader should open without chrome")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap()
    }

    func tapShelfControl(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let labels = ["shelf.manage": "管理我的漫画", "shelf.history": "历史记录",
                      "shelf.settings": "设置", "shelf.directory": "目录"]
        let trigger = app.buttons[labels[identifier] == nil ? identifier : "shelf.more"]
        XCTAssertTrue(trigger.waitForExistence(timeout: 10), file: file, line: line)
        XCTAssertTrue(app.buttons["关闭阅读器"].waitForNonExistence(timeout: 5), file: file, line: line)
        trigger.tap()
        if let label = labels[identifier] {
            // UIKit can expose a SwiftUI Menu action by title instead of identifier.
            let item = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", identifier, label)).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 5), file: file, line: line)
            item.tap()
        }
    }

    func expect(_ page: Int, count: Int = 8, file: StaticString = #filePath, line: UInt = #line) {
        let target = "\(page) / \(count)"
        XCTAssertTrue(counter.waitForExistence(timeout: 15), file: file, line: line)
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", target), object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 12), .completed,
                       "Expected \(target), got \(counter.label)", file: file, line: line)
        Thread.sleep(forTimeInterval: 0.8) // wait for UIKit's page-curl completion
    }

    func drag(right: Bool, partial: Bool = false) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.15 : 0.85, dy: 0.48))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: partial ? (right ? 0.20 : 0.80) : (right ? 0.88 : 0.12), dy: 0.48))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.5)
    }

    func mode(_ label: String) {
        let options = app.buttons["reader.options"]
        XCTAssertTrue(options.waitForExistence(timeout: 4))
        options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        if !app.buttons[label].exists && app.buttons["阅读方式"].exists { app.buttons["阅读方式"].tap() }
        XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 4))
        app.buttons[label].tap()
        Thread.sleep(forTimeInterval: 0.8)
    }

    func nextPage() {
        app.buttons["reader.toolbar.进度"].tap()
        XCTAssertTrue(app.navigationBars["阅读进度"].waitForExistence(timeout: 5))
        app.buttons["下一页"].tap()
        app.buttons["完成"].tap()
    }

    func previousPage() {
        app.buttons["reader.toolbar.进度"].tap()
        XCTAssertTrue(app.navigationBars["阅读进度"].waitForExistence(timeout: 5))
        app.buttons["上一页"].tap()
        app.buttons["完成"].tap()
    }

    func setProgress(_ value: CGFloat) {
        app.buttons["reader.toolbar.进度"].tap()
        XCTAssertTrue(app.navigationBars["阅读进度"].waitForExistence(timeout: 5))
        app.sliders["页码"].adjust(toNormalizedSliderPosition: value)
        app.buttons["完成"].tap()
    }

    func snapshot(_ name: String) {
        let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        item.name = name; item.lifetime = .keepAlways; add(item)
    }

    private func chooseComicImport(_ action: String) {
        tapShelfControl("shelf.directory")
        let menu = app.buttons["comic-import-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        let item = app.buttons[action]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    func testLocalPickerPDF() { importPickerPDF(batch: false) }
    func testLocalBatchPickerPDF() { importPickerPDF(batch: true) }

    private func importPickerPDF(batch: Bool) {
        // Only seed the source file. The system picker must return the URL to the app.
        let title = "PickerPDF-" + String(UUID().uuidString.prefix(8))
        app.launchEnvironment["MANGA_CHECK_PICKER_PDF"] = title + ".pdf"
        app.launch()

        func fail(_ reason: String) {
            snapshot("local-picker-failure")
            XCTFail("\(reason) [\(title)]\n\(app.debugDescription.prefix(6500))")
        }
        chooseComicImport(batch ? "批量导入文件" : "选择 PDF / CBZ / ZIP")

        // Files may show a list cell or a grid item, with the extension hidden
        // and a localized size/date appended to the accessibility label.
        let file = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS[c] %@ OR identifier CONTAINS[c] %@", title, title)).firstMatch
        if !file.waitForExistence(timeout: 8) {
            // Some simulator runtimes restore Recents instead of directoryURL.
            let browse = app.buttons.matching(NSPredicate(
                format: "label IN %@", ["Browse", "浏览", "瀏覽"])).firstMatch
            let device = app.descendants(matching: .any).matching(NSPredicate(
                format: "label IN %@", ["On My iPhone", "我的 iPhone", "我的iPhone", "在我的 iPhone 上"])).firstMatch
            let documents = app.descendants(matching: .any).matching(NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@", "漫画书库", "漫画书库,")).firstMatch
            if !device.exists && !documents.exists && browse.exists && browse.isHittable { browse.tap() }
            if !file.exists && !documents.exists && device.waitForExistence(timeout: 4) && device.isHittable {
                device.tap()
            }
            if !file.exists && documents.waitForExistence(timeout: 5) && documents.isHittable { documents.tap() }
        }
        guard file.waitForExistence(timeout: 8), file.isEnabled, file.isHittable else {
            return fail("The PDF is not selectable in Files")
        }
        snapshot("local-picker-document")
        file.tap()
        let result = app.staticTexts["comic-import-result"]
        let confirm = app.buttons.matching(NSPredicate(
            format: "label IN %@", ["Open", "打开", "打開", "Done", "完成", "Add", "添加", "加入"])).firstMatch
        if batch {
            guard confirm.waitForExistence(timeout: 5), confirm.isEnabled, confirm.isHittable else {
                return fail("Cannot confirm the selected PDF")
            }
            snapshot("local-picker-confirmation")
            confirm.tap()
        } else if !result.exists && confirm.waitForExistence(timeout: 3) && confirm.isEnabled && confirm.isHittable {
            confirm.tap()
        }
        guard result.waitForExistence(timeout: 20), result.label == "已导入 1 项" else {
            return fail("The picker must import exactly one PDF")
        }
        snapshot("local-picker-imported")
        let read = app.buttons["阅读"]
        guard read.waitForExistence(timeout: 5), read.isHittable else { return fail("Missing read action") }
        read.tap()
        let reader = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@", ["reader.book", "reader.stripViewport"])).firstMatch
        guard reader.waitForExistence(timeout: 20) else { return fail("The imported PDF did not open") }
        snapshot("local-picker-reading")
    }

    func testViewPDFImportedFromLocalInbox() {
        let title = "000-本机导入-\(UUID().uuidString)"
        app.launchEnvironment["MANGA_CHECK_INBOX_PDF"] = title + ".pdf"
        app.launch()
        chooseComicImport("导入本机接收文件")
        let result = app.staticTexts["comic-import-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        XCTAssertEqual(result.label, "已导入 1 项")
        app.buttons["阅读"].tap()
        let reader = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@", ["reader.book", "reader.stripViewport"])).firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 20))
    }

    func testRealPageCurlAndReadingState() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset"]
        launchFullscreen()
        expect(1)
        drag(right: false); expect(2)
        snapshot("default-left-to-right-page-2")
        let centerOfPage = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48))
        let settings = app.buttons["reader.toolbar.设置"]
        centerOfPage.tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 4), "Tapping the artwork should hide the floating controls")
        snapshot("reader-page-with-controls-hidden")
        centerOfPage.tap()
        expect(2)
        XCTAssertTrue(settings.isHittable, "Floating controls should remain interactive after being shown again")
        drag(right: false, partial: true); expect(2)
        app.buttons["添加书签"].tap()
        XCTAssertTrue(app.buttons["移除书签"].waitForExistence(timeout: 3))
        app.buttons["关闭阅读器"].tap()
        app.terminate()
        app.launchArguments = ["--page-curl-check"]
        launchFullscreen(); expect(2)
        XCTAssertTrue(app.buttons["移除书签"].waitForExistence(timeout: 3))
        nextPage(); expect(3)
        mode("从右向左")
        drag(right: true); expect(4)
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        center.doubleTap(); Thread.sleep(forTimeInterval: 0.7)
        drag(right: true); expect(4) // pan the enlarged image, do not turn it
        center.doubleTap(); Thread.sleep(forTimeInterval: 0.7)
        drag(right: true); expect(5)
        mode("横屏对页")
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1)
        setProgress(0)
        expect(1)
        nextPage(); expect(2)
        nextPage(); expect(4)
        snapshot("landscape-spread")
        XCUIDevice.shared.orientation = .portrait
        expect(4)
        setProgress(1)
        expect(8)
        drag(right: false); expect(8) // end boundary
        snapshot("last-page-boundary")
        app.terminate()
    }

    func testAutomaticPageTurning() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset"]
        launchFullscreen(); expect(1)
        mode("自动翻页与速度")
        app.buttons["每页 5 秒"].tap()
        app.buttons["开始自动翻页"].tap()
        Thread.sleep(forTimeInterval: 8)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap()
        XCTAssertTrue(counter.waitForExistence(timeout: 5))
        XCTAssertNotEqual(counter.label, "1 / 8", "Timer must turn a real page")
        let paused = counter.label
        Thread.sleep(forTimeInterval: 6)
        XCTAssertEqual(counter.label, paused, "Showing controls pauses the timer")
        snapshot("automatic-page-turn-paused")
        app.buttons["继续"].tap()
        XCUIDevice.shared.press(.home)
        app.activate()
        Thread.sleep(forTimeInterval: 1)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap()
        XCTAssertTrue(counter.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["停止"].exists, "Backgrounding stops automatic turning")
        mode("自动翻页与速度")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "5 秒/页")).firstMatch.exists)
        app.buttons["完成"].tap()
        setProgress(0.86)
        expect(7)
        mode("自动翻页与速度")
        app.buttons["每页 2 秒"].tap()
        app.buttons["开始自动翻页"].tap()
        XCTAssertTrue(counter.waitForExistence(timeout: 12)) // last page stops and reveals controls
        expect(8)
        XCTAssertTrue(app.staticTexts["已到最后一页，自动翻页已停止。"].exists)
        app.terminate()
    }

    func testNativeStrip() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--default-strip-check", "--native-check"]
        app.launch()
        defer { app.terminate() }
        let page = app.descendants(matching: .any).matching(identifier: "reader.stripPage.001.jpg").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 30))
        let value = page.value as? String ?? ""
        XCTAssertTrue(value.hasPrefix("native 6400x10160 at "), value)
        let width = Int(value.split(separator: " ").last ?? "") ?? 0
        XCTAssertTrue((1..<6400).contains(width))
        XCTAssertEqual(page.frame.height / page.frame.width, 10160.0 / 6400, accuracy: 0.02)
        snapshot("native-fit")
        page.pinch(withScale: 5, velocity: 3)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "native detail"), object: page)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
        snapshot("native-zoom")
        page.pinch(withScale: 0.1, velocity: -3)
        let back = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: page)
        XCTAssertEqual(XCTWaiter.wait(for: [back], timeout: 15), .completed)
        let start = page.frame.minY
        app.scrollViews["reader.stripViewport"].swipeUp(velocity: .slow)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !page.exists || page.frame.minY < start - 30
        }, object: page)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 8), .completed)
    }

    func testStripOpenMiddle() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--default-strip-check", "--reverse-strip-check"]
        app.launch()
        defer { app.terminate() }
        let viewport = app.scrollViews["reader.stripViewport"]
        func page(_ number: Int) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: "reader.stripPage.\(number).png").firstMatch
        }
        let menu = app.buttons["reader.toolbar.目录"]
        func pick(_ label: String) {
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                       "reader.contents.chapter.", label)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 8))
            row.tap()
        }
        XCTAssertTrue(viewport.waitForExistence(timeout: 15))
        XCTAssertTrue(page(101).waitForExistence(timeout: 12))
        let openingY = page(101).frame.minY
        tapPaper(0.5)
        XCTAssertTrue(menu.waitForExistence(timeout: 6))
        menu.tap()
        let volumes = app.buttons["reader.contents.volumes"]
        XCTAssertTrue(volumes.waitForExistence(timeout: 6))
        volumes.tap()
        pick("第 198–200 话")
        pick("第 198 话")
        let previous = page(197), current = page(198), next = page(199)
        XCTAssertTrue(current.waitForExistence(timeout: 12))
        XCTAssertTrue(current.isHittable)
        XCTAssertEqual(current.frame.minY, openingY, accuracy: 3)
        tapPaper(0.8)
        XCTAssertEqual(current.frame.minY, openingY, accuracy: 3)
        snapshot("strip-direct-198")
        func drag(_ delta: CGFloat) {
            let start = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: delta > 0 ? 0.2 : 0.8))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta * viewport.frame.height)),
                        withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        func joined(_ older: XCUIElement, _ newer: XCUIElement, line: UInt = #line) {
            XCTAssertTrue(older.waitForExistence(timeout: 8), line: line)
            XCTAssertTrue(newer.waitForExistence(timeout: 8), line: line)
            XCTAssertGreaterThan(older.frame.maxY, viewport.frame.minY + 20, line: line)
            XCTAssertLessThan(newer.frame.minY, viewport.frame.maxY - 20, line: line)
            XCTAssertEqual(older.frame.maxY, newer.frame.minY, accuracy: 2, line: line)
        }
        drag(0.35)
        snapshot("strip-back-197")
        joined(previous, current)
        drag(0.31)
        joined(previous, current)
        tapPaper(0.5)
        XCTAssertTrue(menu.waitForExistence(timeout: 6))
        // Only chapter 197 has nine pages. We must reach its tail, not its saved first page.
        expect(9, count: 9)
        tapPaper(0.5)
        drag(-0.48)
        joined(previous, current)
        drag(-0.50)
        joined(current, next)
        snapshot("strip-forward-199")
    }

    func testStripContinuation() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--default-strip-check", "--strip-chapters-check"]
        app.launch()
        let viewport = app.scrollViews["reader.stripViewport"]
        func page(_ number: Int) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: "reader.stripPage.\(number).png").firstMatch
        }
        let first = page(73), second = page(74), third = page(75)
        XCTAssertTrue(viewport.waitForExistence(timeout: 15))
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let height = viewport.frame.height
        let top = first.frame.minY
        func move(_ delta: CGFloat) {
            let start = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: delta > 0 ? 0.22 : 0.78))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: delta * height)),
                        withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        func joined(_ a: XCUIElement, _ b: XCUIElement, line: UInt = #line) {
            XCTAssertTrue(a.waitForExistence(timeout: 8), line: line)
            XCTAssertTrue(b.waitForExistence(timeout: 8), line: line)
            XCTAssertGreaterThan(a.frame.maxY, viewport.frame.minY + 20, line: line)
            XCTAssertLessThan(b.frame.minY, viewport.frame.maxY - 20, line: line)
            XCTAssertEqual(a.frame.maxY, b.frame.minY, accuracy: 2, line: line)
            XCTAssertFalse(app.buttons["reader.nextChapter"].exists, line: line)
            XCTAssertFalse(app.staticTexts["正在打开漫画…"].exists, line: line)
        }
        tapPaper(0.8)
        XCTAssertEqual(first.frame.minY, top, accuracy: 2)
        move(-0.30)
        joined(first, second)
        snapshot("strip-volume-boundary")
        let seam = second.frame.minY
        tapPaper(0.2)
        XCTAssertEqual(second.frame.minY, seam, accuracy: 2)
        move(-0.34)
        joined(first, second)
        XCTAssertLessThan(second.frame.minY, seam - height * 0.15)
        tapPaper(0.5)
        let menu = app.buttons["reader.toolbar.目录"]
        XCTAssertTrue(menu.waitForExistence(timeout: 6))
        menu.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "reader.contents.chapter."))
        let current = rows.matching(NSPredicate(format: "label CONTAINS %@", "第 74 话")).firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 8))
        XCTAssertTrue(current.isSelected)
        XCTAssertTrue(current.label.contains("归港"))
        snapshot("strip-current-volume")
        app.buttons["reader.contents.volumes"].tap()
        let folder = rows.matching(NSPredicate(format: "label CONTAINS %@", "第 1–73 话")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 6))
        snapshot("strip-volume-picker")
        folder.tap()
        XCTAssertTrue(rows.matching(NSPredicate(format: "label CONTAINS %@", "第 73 话")).firstMatch.waitForExistence(timeout: 6))
        app.buttons["reader.contents.locate"].tap()
        XCTAssertTrue(current.waitForExistence(timeout: 6))
        current.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 6))
        tapPaper(0.5)
        move(0.34)
        joined(first, second)
        XCTAssertEqual(second.frame.minY, seam, accuracy: 35)
        snapshot("strip-volume-reverse")
        move(-0.49)
        move(-0.45)
        joined(second, third)
        snapshot("strip-second-boundary")
        viewport.swipeUp()
        XCTAssertTrue(third.waitForExistence(timeout: 6))
        viewport.swipeUp(velocity: .slow)
        XCTAssertTrue(app.staticTexts["已经看完了"].waitForExistence(timeout: 3))
        XCTAssertTrue(third.exists)
        app.terminate()
    }

    func testShelfDownloadMenu() {
        app.launch()
        XCTAssertTrue(app.buttons["library.import"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["library.search"].exists)
        app.buttons["library.import"].tap()
        XCTAssertTrue(app.buttons["iCloud 导入"].waitForExistence(timeout: 5))
        for label in ["WiFi 传书", "我的下载", "新建分组", "分组管理"] {
            XCTAssertTrue(app.buttons[label].exists)
        }
        snapshot("shelf-add-menu")
        app.buttons["我的下载"].tap()
        let options = app.buttons["downloads.options"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["downloads.selectAll"].exists)
        options.tap()
        let select = app.buttons["downloads.select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        for label in ["下载顺序", "名称", "种类", "大小"] {
            XCTAssertTrue(app.buttons["downloads.sort." + label].exists)
        }
        for label in ["全部", "已导入", "未导入"] {
            XCTAssertTrue(app.buttons["downloads.filter." + label].exists)
        }
        snapshot("downloads-options")
        select.tap()
        XCTAssertTrue(app.buttons["downloads.selectAll"].waitForExistence(timeout: 5))
        for action in ["pause", "start", "import", "share", "delete"] {
            XCTAssertTrue(app.buttons["downloads." + action].exists)
        }
        snapshot("shelf-downloads")
        app.buttons["downloads.done"].tap()
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        app.buttons["关闭我的下载"].tap()
        XCTAssertTrue(app.buttons["library.import"].waitForExistence(timeout: 5))
        app.tabBars.firstMatch.buttons["连接"].tap()
        XCTAssertTrue(app.buttons["添加 WebDAV"].waitForExistence(timeout: 5))
        for label in ["SMB", "OPDS", "百度网盘", "阿里云盘", "文件夹导入"] {
            XCTAssertFalse(app.buttons[label].exists)
        }
        snapshot("connections")
        app.terminate()
    }

    func testWebDAVMusicGroup() {
        app.launchArguments = ["--dav-download-check", "http://127.0.0.1:19187/audio/stream.wav"]
        app.launch()
        func tap(_ button: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(button.waitForExistence(timeout: 12), file: file, line: line)
            button.tap()
        }
        tap(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "下载检查")).firstMatch)
        tap(app.buttons["dav.file.02 归港.wav"])
        tap(app.buttons["dav.download"])
        tap(app.buttons["dav.downloads"])
        let downloaded = app.buttons.matching(identifier: "downloads.item.02 归港.wav").firstMatch
        tap(downloaded)
        tap(app.buttons["downloads.import"])
        tap(app.buttons["downloads.target"])
        XCTAssertTrue(app.buttons["downloads.target.音乐"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["downloads.target.听书"].exists)
        XCTAssertFalse(app.buttons["downloads.target.漫画"].exists)
        XCTAssertFalse(app.buttons["downloads.target.书库"].exists)
        snapshot("downloads-audio-target")
        tap(app.buttons["downloads.target.音乐"])
        tap(app.buttons["downloads.newGroup"])
        let field = app.textFields["group.name"]
        let name = "Audio-" + String(UUID().uuidString.prefix(6))
        tap(field)
        field.typeText(name)
        tap(app.buttons["group.changeTarget"])
        let switchTarget = app.buttons["听书"]
        XCTAssertTrue(switchTarget.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["漫画"].exists)
        XCTAssertFalse(app.buttons["书库"].exists)
        snapshot("downloads-switch-group")
        switchTarget.tap()
        XCTAssertEqual(field.value as? String, name)
        tap(app.buttons["确定"])
        let group = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertTrue(group.isSelected)
        snapshot("downloads-audiobook-group")
        tap(app.buttons["downloads.confirm"])
        let result = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已导入听书 1 项")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 20))
        app.terminate()

        app.launchArguments = []
        app.launch()
        tap(app.segmentedControls["library.sections"].buttons["听书"])
        tap(app.buttons["audio.playlists"])
        tap(app.buttons["audio.playlist.open." + name])
        XCTAssertTrue(app.buttons["audio.playlist.track.02 归港"].waitForExistence(timeout: 8))
        snapshot("downloads-audiobook-saved")
        app.terminate()
    }

    func testWebDAVDownloadThenImport() {
        app.launchArguments = ["--dav-download-check", "http://127.0.0.1:19187/downloads/book.pdf"]
        app.launch()
        let source = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "下载检查")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 12))
        source.tap()
        let file = app.buttons["dav.file.book.pdf"]
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["在线阅读"].exists)
        XCTAssertNotEqual(file.value as? String, "已下载")
        let missing = app.buttons["dav.file.unavailable.pdf"]
        XCTAssertTrue(missing.waitForExistence(timeout: 6))
        let davSearch = app.searchFields.firstMatch
        davSearch.tap()
        davSearch.typeText("BOOK\n")
        XCTAssertTrue(missing.waitForNonExistence(timeout: 5))
        XCTAssertTrue(file.exists)
        davSearch.tap()
        davSearch.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "\n")
        XCTAssertTrue(missing.waitForExistence(timeout: 6))
        file.tap()
        XCTAssertFalse(app.buttons["关闭阅读器"].exists)
        XCTAssertTrue(app.buttons["dav.download"].waitForExistence(timeout: 5))
        snapshot("dav-directory-selected")
        app.buttons["dav.download"].tap()
        app.buttons["dav.downloads"].tap()
        let download = app.buttons.matching(identifier: "downloads.item.book.pdf").firstMatch
        XCTAssertTrue(download.waitForExistence(timeout: 30))
        XCTAssertTrue(download.isEnabled)
        snapshot("downloads-list")
        func option(_ id: String) {
            let menu = app.buttons["downloads.options"]
            XCTAssertTrue(menu.waitForExistence(timeout: 6))
            menu.tap()
            let button = app.buttons["downloads." + id]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            button.tap()
        }
        for sort in ["名称", "名称", "种类", "大小", "下载顺序"] {
            option("sort." + sort)
            XCTAssertTrue(download.waitForExistence(timeout: 5))
        }
        option("filter.未导入")
        XCTAssertTrue(download.waitForExistence(timeout: 5))
        option("select")
        app.buttons["downloads.selectAll"].tap()
        XCTAssertTrue(download.isSelected)
        snapshot("downloads-selection")
        app.buttons["downloads.done"].tap()
        XCTAssertTrue(app.buttons["downloads.options"].waitForExistence(timeout: 5))
        XCTAssertFalse(download.isSelected)
        download.tap()
        app.buttons["downloads.import"].tap()
        let target = app.buttons["downloads.target"]
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        target.tap()
        XCTAssertTrue(app.buttons["downloads.target.漫画"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["downloads.target.音乐"].exists)
        XCTAssertFalse(app.buttons["downloads.target.听书"].exists)
        snapshot("downloads-target")
        app.buttons["downloads.target.漫画"].tap()
        app.buttons["downloads.newGroup"].tap()
        let name = app.textFields["group.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        snapshot("dav-new-group")
        let group = "Test-" + String(UUID().uuidString.prefix(8))
        name.tap()
        name.typeText(group)
        app.buttons["确定"].tap()
        let selectedGroup = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", group)).firstMatch
        XCTAssertTrue(selectedGroup.waitForExistence(timeout: 5))
        XCTAssertTrue(selectedGroup.isSelected)
        snapshot("dav-comic-group")
        target.tap()
        app.buttons["downloads.target.书库"].tap()
        app.buttons["downloads.confirm"].tap()
        let result = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已导入书库 1 项")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["关闭阅读器"].exists)
        XCTAssertTrue(download.waitForNonExistence(timeout: 5))
        option("filter.已导入")
        XCTAssertTrue(download.waitForExistence(timeout: 5))
        snapshot("dav-download-import")
        download.tap()
        app.buttons["downloads.import"].tap()
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        target.tap()
        app.buttons["downloads.target.漫画"].tap()
        XCTAssertTrue(selectedGroup.waitForExistence(timeout: 5))
        selectedGroup.tap()
        app.buttons["downloads.confirm"].tap()
        let comicResult = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已导入漫画 1 项")).firstMatch
        XCTAssertTrue(comicResult.waitForExistence(timeout: 30))
        snapshot("dav-download-comic-group")
        let close = app.buttons["关闭我的下载"]
        close.tap()
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        let marked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "已下载"), object: file)
        XCTAssertEqual(XCTWaiter.wait(for: [marked], timeout: 6), .completed)
        snapshot("dav-downloaded")
        func tap(_ button: XCUIElement, line: UInt = #line) {
            XCTAssertTrue(button.waitForExistence(timeout: 5), line: line)
            button.tap()
        }
        let options = app.buttons["dav.options"]
        tap(options)
        tap(app.buttons["dav.filter.已下载"])
        XCTAssertTrue(missing.waitForNonExistence(timeout: 4))
        XCTAssertTrue(file.exists)
        tap(options)
        tap(app.buttons["dav.filter.未下载"])
        XCTAssertTrue(file.waitForNonExistence(timeout: 4))
        XCTAssertTrue(missing.waitForExistence(timeout: 4))
        tap(options)
        tap(app.buttons["dav.select"])
        tap(app.buttons["dav.selectAll"])
        XCTAssertTrue(app.buttons["dav.download"].waitForExistence(timeout: 4))
        tap(app.buttons["dav.done"])
        tap(options)
        tap(app.buttons["dav.filter.全部"])
        tap(options)
        tap(app.buttons["dav.selectMissing"])
        XCTAssertTrue(missing.isSelected)
        XCTAssertFalse(file.isSelected)
        tap(app.buttons["dav.done"])
        app.buttons["dav.downloads"].tap()
        XCTAssertTrue(download.waitForExistence(timeout: 6))
        download.tap()
        app.buttons["downloads.delete"].tap()
        app.alerts.firstMatch.buttons["移除"].tap()
        XCTAssertTrue(download.waitForNonExistence(timeout: 6))
        if app.buttons["downloads.done"].exists { app.buttons["downloads.done"].tap() }
        close.tap()
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", "已下载"), object: file)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 6), .completed)
        snapshot("dav-download-removed")
        missing.tap()
        app.buttons["dav.download"].tap()
        app.buttons["dav.downloads"].tap()
        let failed = app.buttons["downloads.task.unavailable.pdf"]
        XCTAssertTrue(failed.waitForExistence(timeout: 8))
        let status = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "失败"), object: failed)
        XCTAssertEqual(XCTWaiter.wait(for: [status], timeout: 15), .completed)
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("none\n")
        XCTAssertTrue(failed.waitForNonExistence(timeout: 6))
        search.tap()
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "UNAV\n")
        XCTAssertTrue(failed.waitForExistence(timeout: 6))
        failed.swipeLeft()
        app.buttons["downloads.swipeDelete"].tap()
        app.alerts.firstMatch.buttons["移除"].tap()
        XCTAssertTrue(failed.waitForNonExistence(timeout: 6))
        app.terminate()
    }

    @MainActor func testSupplied567PagePDF() async throws {
        let root = URL(string: "http://127.0.0.1:19187/dav/")!
        let (available, _) = try await URLSession.shared.data(from: root.appending(path: "has-real"))
        guard String(decoding: available, as: UTF8.self) == "yes" else { throw XCTSkip("No supplied PDF fixture in this run") }
        app.launchArguments = ["--local-pdf-check", "http://127.0.0.1:19187/downloads/real.pdf"]
        launchFullscreen(); expect(1, count: 567)
        mode("从左向右")
        drag(right: false); expect(2, count: 567)
        nextPage(); expect(3, count: 567)
        nextPage(); expect(4, count: 567)
        app.buttons["添加书签"].tap()
        mode("隐藏工具栏")
        snapshot("supplied-pdf-page-4-fullscreen")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap()
        app.buttons["关闭阅读器"].tap()
        app.terminate()
        launchFullscreen(); expect(4, count: 567)
        XCTAssertTrue(app.buttons["移除书签"].waitForExistence(timeout: 3))
        app.buttons["reader.toolbar.设置"].tap()
        app.buttons["卷轴模式"].tap()
        app.buttons["完成"].tap()
        let stripPage = app.descendants(matching: .any).matching(identifier: "reader.stripPage.3").firstMatch
        XCTAssertTrue(stripPage.waitForExistence(timeout: 15))
        expect(4, count: 567)
        XCTAssertEqual(stripPage.frame.width, app.scrollViews["reader.stripViewport"].frame.width, accuracy: 2)
        snapshot("supplied-pdf-strip-screen-width")
        app.scrollViews["reader.stripViewport"].swipeUp()
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", "4 / 567"), object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 10), .completed)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertNotEqual(counter.label, "4 / 567", "Manual scrolling releases the restored position")
        let resumedPage = Int(counter.label.components(separatedBy: " / ")[0])!
        app.terminate()
        launchFullscreen(); expect(resumedPage, count: 567)
        snapshot("supplied-pdf-strip-resumed")
        app.terminate()
    }

    private func verifyFullPageBounds(file: StaticString = #filePath, line: UInt = #line) {
        let paper = app.descendants(matching: .any).matching(identifier: "reader.book").firstMatch
        XCTAssertTrue(paper.waitForExistence(timeout: 12), file: file, line: line)
        let frame = paper.frame
        let screen = app.frame
        XCTAssertEqual(frame.width, screen.width, accuracy: 2, file: file, line: line)
        XCTAssertEqual(frame.height, screen.height, accuracy: 2, file: file, line: line)
    }

    private func tapPaper(_ x: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.48)).tap()
    }

    private func importDanmakuJSON() {
        app.launchArguments = ["--page-curl-check", "--default-strip-check", "--dav-download-check", "http://127.0.0.1:19187/comments/sample.json"]
        app.launch()
        let source = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "下载检查")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.tap()
        let comments = app.buttons["dav.file.sample.json"]
        XCTAssertTrue(comments.waitForExistence(timeout: 10))
        snapshot("tablet-dav")
        comments.tap()
        app.buttons["dav.download"].tap()
        app.buttons["dav.downloads"].tap()
        let copy = app.buttons["downloads.item.sample.json"]
        XCTAssertTrue(copy.waitForExistence(timeout: 20))
        copy.tap()
        app.buttons["downloads.import"].tap()
        let work = app.buttons["danmaku.target.默认卷轴检查"]
        XCTAssertTrue(work.waitForExistence(timeout: 10))
        let confirm = app.buttons["danmaku.confirm"]
        XCTAssertFalse(confirm.isEnabled)
        work.tap()
        XCTAssertTrue(confirm.isEnabled)
        snapshot("tablet-danmaku-target")
        confirm.tap()
        let result = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "已载入 1 话弹幕")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 12))
        snapshot("tablet-downloads")
        app.terminate()

    }

    // The sample page is stationary with a pale background. Compare the
    // actual pixels below the status bar, independently of the toolbar state.
    private func danmakuFrame(_ name: String) throws -> [UInt8] {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let image = try XCTUnwrap(shot.image.cgImage)
        let width = Int(app.frame.width)
        let height = Int(app.frame.height)
        let gray = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(image, in: CGRect(origin: .zero, size: app.frame.size))
        let pixels = try XCTUnwrap(gray.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: pixels + 60 * width, count: 150 * width))
    }

    func testDanmakuBinding() throws {
        importDanmakuJSON()
        for other in [false, true] {
            app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--default-strip-check"]
            if other { app.launchArguments.append("--resolution-second-title") }
            app.launch()
            XCTAssertTrue(app.scrollViews["reader.stripViewport"].waitForExistence(timeout: 15))
            if !other {
                Thread.sleep(forTimeInterval: 1.8)
                let first = try danmakuFrame("danmaku-motion-a")
                Thread.sleep(forTimeInterval: 0.7)
                let second = try danmakuFrame("danmaku-motion-b")
                let changed = zip(first, second).filter { abs(Int($0.0) - Int($0.1)) > 32 }
                XCTAssertGreaterThan(changed.count, 100, "No visible moving comments on the bound page")
            }
            tapPaper(0.5)
            let toggle = app.buttons["reader.danmaku"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 8))
            XCTAssertEqual(toggle.label, other ? "打开弹幕" : "关闭弹幕")
            app.terminate()
        }
    }

    func testTabletReading() {
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        importDanmakuJSON()
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--default-strip-check"]
        app.launch()
        let strip = app.scrollViews["reader.stripViewport"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15))
        let image = app.descendants(matching: .any).matching(identifier: "reader.stripPage.001.png").firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        XCTAssertEqual(image.frame.width, strip.frame.width, accuracy: 3)
        Thread.sleep(forTimeInterval: 2)
        snapshot("tablet-danmaku")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap()
        let toggle = app.buttons["reader.danmaku"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 6))
        XCTAssertEqual(toggle.label, "关闭弹幕")
        app.buttons["reader.toolbar.设置"].tap()
        let settings = app.buttons["reader.danmakuSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        if !settings.isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        XCTAssertEqual(app.switches["reader.showDanmaku"].value as? String, "1")
        settings.tap()
        let opacity = app.sliders["danmaku.opacity"]
        XCTAssertTrue(opacity.waitForExistence(timeout: 8))
        for id in ["size", "rows", "speed"] { XCTAssertTrue(app.sliders["danmaku." + id].exists) }
        opacity.adjust(toNormalizedSliderPosition: 0.62)
        let saved = opacity.value as? String
        XCTAssertNotNil(saved)
        XCTAssertNotEqual(saved, "100%")
        snapshot("tablet-danmaku-settings")
        app.buttons["完成"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 6))
        app.buttons["reader.toolbar.设置"].tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        if !settings.isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        settings.tap()
        XCTAssertTrue(opacity.waitForExistence(timeout: 8))
        XCTAssertEqual(opacity.value as? String, saved)
        app.buttons["完成"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 6))
        toggle.tap()
        XCTAssertEqual(toggle.label, "打开弹幕")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(strip.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        snapshot("tablet-strip-landscape")
        app.terminate()

        app.launchArguments = ["--ebook-check"]
        app.launch()
        let sections = app.segmentedControls["library.sections"]
        XCTAssertTrue(sections.waitForExistence(timeout: 15))
        sections.buttons["书库"].tap()
        let text = app.buttons["ebook.open.txt"]
        XCTAssertTrue(text.waitForExistence(timeout: 15))
        snapshot("tablet-library")
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        let footer = app.staticTexts["ebook.fullscreen.page"]
        XCTAssertTrue(footer.waitForExistence(timeout: 15))
        snapshot("tablet-book-landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(footer.waitForExistence(timeout: 12))
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        snapshot("tablet-book-portrait")
    }

    func testDefaultVerticalReading() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--default-strip-check"]
        app.launch()
        let strip = app.scrollViews["reader.stripViewport"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "New comic must default to vertical scrolling")
        // A later cell alone must never satisfy the first-screen assertion.
        let image = app.descendants(matching: .any).matching(identifier: "reader.stripPage.001.png").firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 12), "First strip page missing. " + String(app.debugDescription.prefix(4500)))
        XCTAssertTrue(strip.frame.contains(CGPoint(x: image.frame.midX, y: image.frame.midY)))
        XCTAssertEqual(image.frame.width, strip.frame.width, accuracy: 2)
        XCTAssertEqual(image.frame.height, image.frame.width * 1.5, accuracy: 3)
        XCTAssertEqual(strip.frame.minY, app.frame.minY, accuracy: 2, "The strip must reach the top edge")
        XCTAssertEqual(strip.frame.maxY, app.frame.maxY, accuracy: 2, "The strip must reach the bottom edge")
        snapshot("comic-strip-fullscreen")
        let viewport = strip.frame
        func assertStationary(_ page: XCUIElement, at y: CGFloat, line: UInt = #line) {
            let frame = strip.frame
            XCTAssertEqual(frame.minY, viewport.minY, accuracy: 1, line: line)
            XCTAssertEqual(frame.maxY, viewport.maxY, accuracy: 1, line: line)
            XCTAssertEqual(page.frame.minY, y, accuracy: 1, "Tap moved the artwork", line: line)
        }
        let top = image.frame.minY
        for side: CGFloat in [0.33, 0.67] {
            tapPaper(side)
            XCTAssertFalse(counter.exists)
            assertStationary(image, at: top)
        }
        revealReader()
        expect(1)
        assertStationary(image, at: top)
        for side: CGFloat in [0.67, 0.33] {
            tapPaper(side)
            expect(1)
            assertStationary(image, at: top)
        }
        strip.swipeUp()
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", "1 / 8"), object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 10), .completed)
        let resumed = Int(counter.label.components(separatedBy: " / ")[0])!
        let current = app.descendants(matching: .any).matching(
            identifier: String(format: "reader.stripPage.%03d.png", resumed)).firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 8))
        let scrolledY = current.frame.minY
        tapPaper(0.5)
        XCTAssertTrue(counter.waitForNonExistence(timeout: 5))
        assertStationary(current, at: scrolledY)
        tapPaper(0.15)
        XCTAssertFalse(counter.exists)
        assertStationary(current, at: scrolledY)
        tapPaper(0.5)
        expect(resumed)
        assertStationary(current, at: scrolledY)
        snapshot("default-vertical-reading")
        app.buttons["关闭阅读器"].tap()
        app.terminate()
        // Only the first launch seeds the default. Reusing --page-curl-reset
        // overwrites the explicit reading style before the restore assertion.
        app.launchArguments = ["--page-curl-check", "--default-strip-check"]
        launchFullscreen(); expect(resumed)
        XCTAssertTrue(strip.exists, "Vertical mode and reading position must resume")
        mode("从左向右")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "reader.book").firstMatch.waitForExistence(timeout: 5))
        verifyFullPageBounds()
        // A swipe may resume on the last page. Pick an available neighbour
        // and return to the same page in both reading directions.
        let adjacent = resumed < 8 ? resumed + 1 : resumed - 1
        let outward: CGFloat = adjacent > resumed ? 0.67 : 0.33
        tapPaper(0.5)
        XCTAssertTrue(counter.waitForNonExistence(timeout: 5))
        verifyFullPageBounds()
        tapPaper(outward)
        XCTAssertFalse(counter.exists, "A side tap should leave the tools hidden")
        tapPaper(0.5)
        expect(adjacent)
        tapPaper(1 - outward)
        expect(resumed)
        mode("从右向左")
        tapPaper(1 - outward)
        expect(adjacent)
        tapPaper(outward)
        expect(resumed)
        mode("从左向右")
        app.buttons["关闭阅读器"].tap()
        app.terminate()
        launchFullscreen(); expect(resumed)
        XCTAssertFalse(strip.exists, "An explicit saved mode must remain usable")
        app.terminate()
    }

    func testBasicReaderSettings() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset"]
        launchFullscreen(); expect(1)
        for title in ["目录", "进度", "夜间", "设置"] {
            XCTAssertTrue(app.buttons["reader.toolbar." + title].exists)
        }
        app.buttons["reader.toolbar.设置"].tap()
        for title in ["普通模式", "日漫模式", "卷轴模式", "竖屏", "横屏", "开启自动阅读"] {
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: title).firstMatch.exists)
        }
        XCTAssertFalse(app.buttons["流畅"].exists)
        XCTAssertFalse(app.buttons["清晰"].exists)
        snapshot("tencent-style-reading-settings")
        let brightness = app.sliders["阅读亮度"]
        let old = brightness.value as? String
        brightness.adjust(toNormalizedSliderPosition: 0.35)
        XCTAssertNotEqual(brightness.value as? String, old)
        app.buttons["日漫模式"].tap()
        app.buttons["完成"].tap()
        drag(right: true); expect(2)
        app.buttons["reader.toolbar.夜间"].tap()
        XCTAssertTrue(app.buttons["reader.toolbar.日间"].waitForExistence(timeout: 3))
        snapshot("reader-night-mode")
        app.buttons["reader.toolbar.日间"].tap()
        app.buttons["reader.toolbar.设置"].tap()
        app.buttons["横屏"].tap()
        app.buttons["完成"].tap()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertGreaterThan(app.frame.width, app.frame.height, "Landscape control rotates the reader")
        app.buttons["reader.toolbar.设置"].tap()
        if !app.buttons["竖屏"].isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        app.buttons["竖屏"].tap()
        app.buttons["完成"].tap()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        app.terminate()
    }

    func testLargePDFStripRendersAtDisplayResolution() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--strip-pdf-budget-check"]
        launchFullscreen(); expect(1, count: 3)
        let viewport = app.scrollViews["reader.stripViewport"]
        let page = app.descendants(matching: .any).matching(identifier: "reader.stripPage.0").firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 15))
        let dimensions = (page.value as? String)?.split(separator: "x").compactMap { Int($0) } ?? []
        guard dimensions.count == 2, dimensions[0] > 0 else { return XCTFail("Missing raster pixel dimensions") }
        let screenPixels = XCUIScreen.main.screenshot().image.cgImage?.width ?? 3000
        XCTAssertGreaterThan(dimensions[0], min(screenPixels, 2200) * 8 / 10)
        XCTAssertLessThanOrEqual(dimensions[0], min(screenPixels, 3000))
        XCTAssertLessThanOrEqual(dimensions[0] * dimensions[1], 8_000_000)
        XCTAssertEqual(Double(dimensions[1]) / Double(dimensions[0]), 5080.0 / 3200.0, accuracy: 0.01)
        XCTAssertEqual(page.frame.width, viewport.frame.width, accuracy: 2)
        snapshot("large-pdf-screen-sized-strip")
        setProgress(1)
        expect(3, count: 3)
        app.terminate()
    }

    func testSharedComicResolution() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--resolution-check"]
        launchFullscreen(); expect(1)
        let settings = app.buttons["reader.toolbar.设置"]
        let picker = app.segmentedControls["reader.decodeWidth"]
        let page = app.descendants(matching: .any).matching(identifier: "reader.stripPage.001.png").firstMatch
        func checkRaster() {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1080x1620"), object: page)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed)
        }
        settings.tap()
        app.buttons["卷轴模式"].tap()
        app.buttons["竖屏"].tap()
        let quality = app.segmentedControls["reader.quality"]
        if !quality.isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        XCTAssertTrue(quality.buttons["自动"].isSelected)
        quality.buttons["清晰"].tap()
        quality.buttons["原画"].tap()
        quality.buttons["自定义"].tap()
        picker.buttons["1080"].tap()
        app.buttons["完成"].tap()
        checkRaster()
        app.terminate()

        // Reopen a different title, without reseeding shared preferences.
        app.launchArguments = ["--page-curl-check", "--resolution-second-title", "--resolution-check"]
        launchFullscreen()
        checkRaster()
        settings.tap()
        XCTAssertTrue(app.buttons["卷轴模式"].isSelected)
        XCTAssertTrue(app.buttons["竖屏"].isSelected)
        if !picker.isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        XCTAssertTrue(picker.buttons["1080"].isSelected)
        quality.buttons["自动"].tap()
        app.buttons["完成"].tap()
        app.terminate()
    }

    func testBasicStripScreenWidth() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset"]
        launchFullscreen(); expect(1)
        app.buttons["reader.toolbar.设置"].tap()
        app.buttons["卷轴模式"].tap()
        app.buttons["完成"].tap()
        let viewport = app.scrollViews["reader.stripViewport"]
        let page = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "reader.stripPage.")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        let portraitWidth = viewport.frame.width
        XCTAssertEqual(page.frame.width, portraitWidth, accuracy: 2)
        snapshot("strip-screen-width-portrait")
        viewport.swipeUp()
        Thread.sleep(forTimeInterval: 1)
        let beforeRotation = Int(counter.label.components(separatedBy: " / ")[0])!
        XCTAssertGreaterThan(beforeRotation, 1)
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertGreaterThan(viewport.frame.width, portraitWidth)
        // The native scroll view may extend behind the system safe areas.
        // The page expands with the usable width and stays centered inside it.
        XCTAssertGreaterThan(page.frame.width, portraitWidth)
        XCTAssertGreaterThanOrEqual(page.frame.minX, viewport.frame.minX - 2)
        XCTAssertLessThanOrEqual(page.frame.maxX, viewport.frame.maxX + 2)
        XCTAssertEqual(page.frame.midX, viewport.frame.midX, accuracy: 2)
        expect(beforeRotation)
        snapshot("strip-screen-width-landscape")
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
    }

    func testContinuousStripAutomaticReading() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset"]
        launchFullscreen(); expect(1)
        app.buttons["reader.toolbar.设置"].tap()
        app.buttons["卷轴模式"].tap()
        if !app.switches["开启自动阅读"].isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        app.switches["开启自动阅读"].tap()
        if !app.buttons["每页 2 秒"].isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        app.buttons["每页 2 秒"].tap()
        app.buttons["完成"].tap()
        Thread.sleep(forTimeInterval: 6)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        XCTAssertTrue(counter.waitForExistence(timeout: 5))
        snapshot("vertical-scroll-original-art")
        XCTAssertNotEqual(counter.label, "1 / 8", "Strip must scroll to later pages automatically")
        let paused = counter.label
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(counter.label, paused, "Controls pause continuous scrolling")
        app.buttons["停止"].tap()
        setProgress(1)
        app.buttons["reader.toolbar.设置"].tap()
        if !app.switches["开启自动阅读"].isHittable { app.scrollViews["reader.settingsScroll"].swipeUp() }
        app.switches["开启自动阅读"].tap()
        app.buttons["完成"].tap()
        XCTAssertTrue(app.staticTexts["已到最后一页，自动翻页已停止。"].waitForExistence(timeout: 12))
        app.terminate()
    }

    func enhancementControls(pdf: Bool) {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--enhancement-check", "--enhancement-reset"] + (pdf ? ["--page-curl-pdf"] : [])
        launchFullscreen(); expect(1, count: pdf ? 3 : 8)
        app.buttons["reader.toolbar.设置"].tap()
        let scroll = app.scrollViews["reader.settingsScroll"]
        if !app.buttons["4×"].isHittable { scroll.swipeUp() }
        app.buttons["4×"].tap()
        let button = app.buttons["reader.enhance"]
        if !button.isHittable { scroll.swipeUp() }
        button.tap()
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "恢复原画"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 120), .completed, "Actual 4× model must complete")
        XCTAssertEqual(app.staticTexts["reader.enhancementStatus"].label, "4× 增强")
        snapshot(pdf ? "pdf-enhancement-4x-settings" : "rounded-enhancement-4x-settings")
        app.buttons["完成"].tap()
        Thread.sleep(forTimeInterval: 1)
        snapshot(pdf ? "pdf-enhanced-page" : "image-enhanced-page")
        app.buttons["reader.toolbar.设置"].tap()
        if !button.isHittable { scroll.swipeUp() }
        button.tap()
        XCTAssertEqual(app.staticTexts["reader.enhancementStatus"].label, "原画")
        app.buttons["完成"].tap()
        app.terminate()
        app.launchArguments = ["--page-curl-check", "--enhancement-check"] + (pdf ? ["--page-curl-pdf"] : [])
        launchFullscreen(); expect(1, count: pdf ? 3 : 8)
        app.buttons["reader.toolbar.设置"].tap()
        if !app.buttons["4×"].isHittable { scroll.swipeUp() }
        XCTAssertTrue(app.buttons["4×"].isSelected, "Multiplier must persist after relaunch")
        app.buttons["2×"].tap()
        if !button.isHittable { scroll.swipeUp() }
        button.tap()
        let two = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "恢复原画"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [two], timeout: 90), .completed)
        XCTAssertEqual(app.staticTexts["reader.enhancementStatus"].label, "2× 增强")
        app.buttons["完成"].tap()
        snapshot(pdf ? "pdf-enhanced-2x-page" : "image-enhanced-2x-page")

        app.buttons["reader.toolbar.设置"].tap()
        let off = app.buttons["reader.enhancementOff"]
        if !off.isHittable { scroll.swipeUp() }
        off.tap()
        XCTAssertTrue(off.isSelected)
        XCTAssertFalse(button.exists)
        XCTAssertEqual(app.staticTexts["reader.enhancementStatus"].label, "已关闭")
        snapshot(pdf ? "pdf-enhancement-off" : "image-enhancement-off")
        app.buttons["完成"].tap()
        if pdf {
            let vector = app.descendants(matching: .any).matching(identifier: "reader.vectorPDF").firstMatch
            XCTAssertTrue(vector.waitForExistence(timeout: 10), "Turning off enhancement restores vector PDF rendering")
        }

        app.buttons["reader.toolbar.设置"].tap()
        if !off.isHittable { scroll.swipeUp() }
        app.buttons["2×"].tap()
        XCTAssertEqual(button.label, "增强当前页", "A previous enhancement must not reappear")
        off.tap()
        app.buttons["完成"].tap()
        app.terminate()

        launchFullscreen(); expect(1, count: pdf ? 3 : 8)
        app.buttons["reader.toolbar.设置"].tap()
        if !off.isHittable { scroll.swipeUp() }
        XCTAssertTrue(off.isSelected, "Off must persist after relaunch")
        XCTAssertFalse(button.exists)
        app.terminate()
    }

    func testEnhancementImageControls() { enhancementControls(pdf: false) }
    func testEnhancementPDFControls() { enhancementControls(pdf: true) }

    // A correct page counter can still accompany a clipped UITextView.
    // This fixture uses dark body text on light paper. Ignore the toolbar
    // and footer, and check the rendered middle half at screen resolution.
    private func checkBookPage(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let image = shot.image.cgImage,
              let gray = CGContext(data: nil, width: image.width, height: image.height,
                                   bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return XCTFail("Could not read book page screenshot", file: file, line: line) }
        gray.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard let data = gray.data else { return XCTFail("Missing screenshot pixels", file: file, line: line) }
        let margin = image.width / 40
        var upper = 0, lower = 0, clipped = 0
        for y in (image.height / 4)..<(3 * image.height / 4) {
            let pixels = data.advanced(by: y * gray.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<image.width where pixels[x] < 150 {
                if x < margin || x >= image.width - margin { clipped += 1 }
                else if y < image.height / 2 { upper += 1 }
                else { lower += 1 }
            }
        }
        XCTAssertGreaterThan(min(upper, lower), image.width, "Missing novel text", file: file, line: line)
        XCTAssertEqual(clipped, 0, "Text reached the outside of the reading column", file: file, line: line)
    }

    func testEbookLibrary() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Ebook fixtures are only generated inside the simulator.")
        #else
        func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons.matching(identifier: id).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing \(id)", file: file, line: line)
            XCTAssertTrue(button.isEnabled, "Disabled \(id)", file: file, line: line)
            guard id.hasPrefix("ebook.open.") else { button.tap(); return }
            // A disappearing fullScreenCover can already expose the shelf to
            // accessibility before allowing touches. Target the actual cover.
            let available = XCTNSPredicateExpectation(predicate: NSPredicate { candidate, _ in
                guard let tile = candidate as? XCUIElement else { return false }
                return tile.exists && tile.isHittable && tile.frame.width > 40 && tile.frame.height > 60
            }, object: button)
            XCTAssertEqual(XCTWaiter.wait(for: [available], timeout: 10), .completed, file: file, line: line)
            button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        }
        func expectUnit(_ number: Int, file: StaticString = #filePath, line: UInt = #line) {
            // Only the reader's counter can satisfy this check. A PDF may contain similar text.
            let current = app.staticTexts["ebook.reader.current"]
            XCTAssertTrue(current.waitForExistence(timeout: 10), file: file, line: line)
            let check = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", String(number)), object: current)
            XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 6), .completed,
                           "Expected reader position \(number)", file: file, line: line)
            // The counter changes before UIKit completes a programmatic curl.
            Thread.sleep(forTimeInterval: 0.8)
        }
        func expectTextPage(_ page: Int, file: StaticString = #filePath, line: UInt = #line) {
            expectUnit(2, file: file, line: line)
            let counter = app.staticTexts["ebook.pageCounter"]
            let check = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label CONTAINS %@", "· \(page) / "), object: counter)
            XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 6), .completed,
                           "Wrong page in the second chapter: \(counter.label)", file: file, line: line)
        }
        func expectPublisherLayout(_ expected: String, file: StaticString = #filePath, line: UInt = #line) {
            let probe = app.descendants(matching: .any).matching(identifier: "ebook.epub.layout").firstMatch
            XCTAssertTrue(probe.waitForExistence(timeout: 15), "Missing EPUB layout probe", file: file, line: line)
            let check = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", expected), object: probe)
            XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 12), .completed,
                           "Expected \(expected) layout, got \(probe.label)", file: file, line: line)
        }
        func expectCurls(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
            let probe = app.descendants(matching: .any).matching(identifier: "ebook.epub.layout").firstMatch
            let check = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", String(count)), object: probe)
            XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 6), .completed,
                           "Expected \(count) completed native EPUB curls", file: file, line: line)
        }
        var footer: XCUIElement { app.staticTexts["ebook.fullscreen.page"] }
        var pageCounter: XCUIElement { app.staticTexts["ebook.pageCounter"] }
        func tapCenter() {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap()
        }
        func expectPage(_ counter: XCUIElement, _ expected: String,
                        file: StaticString = #filePath, line: UInt = #line) {
            let match = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@", expected), object: counter)
            let result = XCTWaiter.wait(for: [match], timeout: 15)
            if result != .completed { snapshot("unexpected-book-position") }
            XCTAssertEqual(result, .completed,
                           "The reader should stay at \(expected), got \(counter.label)", file: file, line: line)
        }
        func expectFullscreen(_ expected: String? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(footer.waitForExistence(timeout: 15), file: file, line: line)
            if let expected { expectPage(footer, expected, file: file, line: line) }
            verifyFullPageBounds(file: file, line: line)
            XCTAssertFalse(app.buttons["ebook.close"].exists, "Unexpected top bar", file: file, line: line)
            XCTAssertFalse(app.buttons["ebook.toc"].exists, "Unexpected bottom bar", file: file, line: line)
            XCTAssertFalse(pageCounter.exists, "Unexpected paging controls", file: file, line: line)
        }
        func revealTools(file: StaticString = #filePath, line: UInt = #line) {
            let page = footer.label
            tapCenter()
            XCTAssertTrue(pageCounter.waitForExistence(timeout: 15), file: file, line: line)
            expectPage(pageCounter, page, file: file, line: line)
            verifyFullPageBounds(file: file, line: line)
            XCTAssertFalse(footer.exists, file: file, line: line)
            XCTAssertTrue(app.buttons["ebook.close"].exists, file: file, line: line)
            XCTAssertTrue(app.buttons["ebook.toc"].exists, file: file, line: line)
        }
        func closeReader() {
            tap("ebook.close")
            XCTAssertTrue(app.buttons["ebook.close"].waitForNonExistence(timeout: 8))
            XCTAssertTrue(app.segmentedControls["library.sections"].waitForExistence(timeout: 10))
        }
        func showBooks() {
            let tabs = app.tabBars.firstMatch
            XCTAssertTrue(tabs.waitForExistence(timeout: 15))
            for name in ["书库", "连接", "统计", "我的"] {
                XCTAssertTrue(tabs.buttons[name].exists)
            }
            let sections = app.segmentedControls["library.sections"]
            XCTAssertTrue(sections.waitForExistence(timeout: 10))
            sections.buttons["书库"].tap()
            XCTAssertTrue(app.buttons["ebook.open.txt"].waitForExistence(timeout: 15))
            XCTAssertFalse(app.buttons["shelf.more"].exists)
        }

        // The preceding test deliberately persists horizontal reading.
        // The PDF comic-mode side-tap assertion requires a vertical strip.
        // Override only the test process, including its layout-check relaunch.
        let stripPreference = ["-comic.readingStyle", "vertical"]
        app.launchArguments = ["--ebook-check"] + stripPreference
        app.launch()
        showBooks()
        for id in ["ebook.open.epub", "ebook.open.pdf"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 10))
        }
        snapshot("ebook-library")
        app.buttons["ebook.open.txt"].press(forDuration: 1)
        let pin = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "shelf.action.pin", "置顶")).firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 6))
        snapshot("ebook-actions")
        pin.tap()
        XCTAssertTrue(pin.waitForNonExistence(timeout: 6))
        tap("ebook.open.txt")
        expectFullscreen()
        revealTools()
        expectUnit(1)
        tap("ebook.more")
        tap("ebook.toggleMode")
        expectUnit(1)
        tap("ebook.more")
        tap("ebook.toggleMode")
        expectUnit(1)
        tap("ebook.statistics")
        tap("reading.favorite")
        XCTAssertEqual(app.buttons["reading.favorite"].label, "取消收藏")
        tap("reading.rating.4")
        snapshot("ebook-single-book")
        tap("reading.favorite")
        tap("ebook.done")
        tap("ebook.auto")
        XCTAssertTrue(app.buttons["ebook.auto.start"].waitForExistence(timeout: 5))
        tap("ebook.done")
        tap("ebook.listen")
        XCTAssertTrue(app.buttons["ebook.speak"].waitForExistence(timeout: 5))
        tap("ebook.done")
        tap("ebook.appearance")
        XCTAssertTrue(app.sliders.firstMatch.waitForExistence(timeout: 5))
        snapshot("ebook-appearance")
        tap("ebook.done")
        tap("ebook.next")
        expectTextPage(1)
        // The first chapter fits on a screen. The second must turn within
        // the chapter, and a cancelled curl must not change the saved page.
        let firstPage = pageCounter.label
        tapCenter()
        expectFullscreen(firstPage)
        // Two independent taps without an intervening animation wait must
        // move exactly two pages, including inside the old centre region.
        let thirdPage = firstPage.replacingOccurrences(of: "· 1 / ", with: "· 3 / ")
        XCTAssertNotEqual(firstPage, thirdPage)
        tapPaper(0.67)
        tapPaper(0.67)
        expectFullscreen(thirdPage)
        tapPaper(0.33)
        tapPaper(0.33)
        expectFullscreen(firstPage)
        drag(right: false)
        let turned = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "· 2 / "), object: footer)
        XCTAssertEqual(XCTWaiter.wait(for: [turned], timeout: 15), .completed)
        expectFullscreen()
        checkBookPage("ebook-fullscreen")
        revealTools()
        expectTextPage(2)
        checkBookPage("ebook-page-turn")
        drag(right: false, partial: true)
        expectTextPage(2)
        tap("ebook.previous")
        expectTextPage(1)
        tap("ebook.next")
        expectTextPage(2)
        let bookmarkedPage = pageCounter.label
        tap("ebook.bookmark")
        XCTAssertEqual(app.buttons["ebook.bookmark"].label, "移除书签")
        tap("ebook.note")
        let note = app.textViews["ebook.noteText"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        let sample = "68202612"
        note.typeText(sample)
        tap("ebook.saveNote")
        XCTAssertTrue(note.waitForNonExistence(timeout: 5))
        closeReader()

        // Relaunch without seeding, then verify both the persisted chapter and the saved note.
        app.terminate()
        app.launchArguments = ["--ebook-layout-check"] + stripPreference
        app.launch()
        showBooks()
        tap("ebook.open.txt")
        expectFullscreen(bookmarkedPage)
        revealTools()
        expectTextPage(2)
        XCTAssertEqual(app.buttons["ebook.bookmark"].label, "移除书签")
        checkBookPage("ebook-resume")
        tap("ebook.note")
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertEqual(note.value as? String, sample)
        tap("ebook.done")
        closeReader()

        tap("ebook.open.epub")
        expectPublisherLayout("vertical")
        expectFullscreen()
        snapshot("ebook-volume")
        revealTools()
        expectUnit(1)
        tapPaper(0.67)
        expectUnit(2)
        expectPublisherLayout("illustrated")
        expectCurls(1)
        tapPaper(0.33)
        expectUnit(1)
        expectPublisherLayout("vertical")
        expectCurls(2)
        tap("ebook.toc")
        XCTAssertTrue(app.buttons["ebook.chapter.1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["ebook.chapter.0"].label.contains("灯塔"))
        XCTAssertTrue(app.buttons["ebook.chapter.1"].label.contains("归航"))
        tap("ebook.chapter.1")
        expectTextPage(1)
        expectPublisherLayout("illustrated")
        snapshot("ebook-epub")
        tapCenter()
        expectFullscreen()
        snapshot("ebook-inline-illustration")
        revealTools()
        drag(right: false, partial: true)
        expectTextPage(1)
        expectCurls(2)
        drag(right: false)
        expectTextPage(2)
        expectCurls(3)
        drag(right: true)
        expectTextPage(1)
        expectCurls(4)
        tap("ebook.next")
        expectTextPage(2)
        expectCurls(5)
        let epubPosition = pageCounter.label
        tap("ebook.bookmark")
        XCTAssertEqual(app.buttons["ebook.bookmark"].label, "移除书签")
        closeReader()

        // Reopening in the same process must use the detached navigator
        // and preserve the actual page, contents and bookmark.
        tap("ebook.open.epub")
        expectPublisherLayout("illustrated")
        XCTAssertTrue(app.descendants(matching: .any)["ebook.epub.reused"].firstMatch.waitForExistence(timeout: 5))
        expectFullscreen(epubPosition)
        revealTools()
        expectTextPage(2)
        XCTAssertEqual(app.buttons["ebook.bookmark"].label, "移除书签")
        tap("ebook.previous")
        expectTextPage(1)
        tap("ebook.next")
        expectTextPage(2)
        closeReader()

        // Reopen from disk to verify the saved page within the chapter.
        app.terminate()
        app.launch()
        showBooks()
        tap("ebook.open.epub")
        expectPublisherLayout("illustrated")
        expectFullscreen(epubPosition)
        snapshot("ebook-epub-resume")
        revealTools()
        expectTextPage(2)
        XCTAssertEqual(app.buttons["ebook.bookmark"].label, "移除书签")
        closeReader()

        snapshot("ebook-after-epub")
        tap("ebook.open.pdf")
        expectFullscreen()
        let firstPDF = footer.label
        revealTools()
        expectUnit(1)
        tap("ebook.next")
        expectUnit(2)
        let secondPDF = pageCounter.label
        tapCenter()
        expectFullscreen(secondPDF)
        drag(right: true)
        expectFullscreen(firstPDF)
        tapPaper(0.9)
        expectFullscreen(secondPDF)
        tapPaper(0.1)
        expectFullscreen(firstPDF)
        snapshot("ebook-pdf-fullscreen")
        revealTools()
        expectUnit(1)
        drag(right: false)
        expectUnit(2)
        snapshot("ebook-pdf")
        tap("ebook.more")
        tap("ebook.toggleMode")
        expectUnit(2)
        snapshot("ebook-pdf-comic")
        tapPaper(0.15)
        expectUnit(2)
        tap("ebook.more")
        tap("ebook.toggleMode")
        expectUnit(2)
        closeReader()

        // A plain novel must use the native text renderer automatically,
        // including after a process restart without reimporting the file.
        app.terminate()
        app.launchArguments = ["--novel-check"]
        app.launch()
        showBooks()
        func openNovel() {
            let cover = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                          "ebook.open.epub", "原生小说验收")).firstMatch
            XCTAssertTrue(cover.waitForExistence(timeout: 15))
            cover.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
            XCTAssertTrue(app.descendants(matching: .any)["ebook.text"].firstMatch.waitForExistence(timeout: 10))
        }
        openNovel()
        expectFullscreen()
        revealTools()
        expectUnit(1)
        tap("ebook.next")
        expectTextPage(1)
        tap("ebook.next")
        expectTextPage(2)
        let nativePosition = pageCounter.label
        tap("ebook.bookmark")
        closeReader()
        openNovel()
        expectFullscreen(nativePosition)
        revealTools()
        expectTextPage(2)
        XCTAssertEqual(app.buttons["ebook.bookmark"].label, "移除书签")
        closeReader()
        app.terminate()
        app.launchArguments = []
        app.launch()
        showBooks()
        openNovel()
        expectFullscreen(nativePosition)
        checkBookPage("ebook-native-resume")
        revealTools()
        expectTextPage(2)
        XCTAssertEqual(app.buttons["ebook.bookmark"].label, "移除书签")
        tap("ebook.previous")
        expectTextPage(1)
        tap("ebook.previous")
        expectUnit(1)
        closeReader()

        app.segmentedControls["library.sections"].buttons["漫画"].tap()
        XCTAssertTrue(app.buttons["shelf.more"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["ebook.open.txt"].exists)
        app.terminate()
        #endif
    }

    func testAudioShelves() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic audio is generated only in the simulator.")
        #else
        let sections = app.segmentedControls["library.sections"]
        let elapsed = app.staticTexts["audio.elapsed"]
        let title = app.staticTexts["audio.title"]
        let toggle = app.buttons["audio.toggle"]
        func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = app.buttons[id]
            XCTAssertTrue(button.waitForExistence(timeout: 12), "Missing \(id). " + String(app.debugDescription.prefix(6500)), file: file, line: line)
            XCTAssertTrue(button.isEnabled, "Disabled \(id)", file: file, line: line)
            button.tap()
        }
        func expectLabel(_ element: XCUIElement, _ label: String,
                         file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(element.waitForExistence(timeout: 10), file: file, line: line)
            let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 6), .completed,
                           "Expected \(label), got \(element.label)", file: file, line: line)
        }
        func position() throws -> Int {
            let text = try XCTUnwrap(elapsed.value as? String)
            return try XCTUnwrap(Int(text))
        }
        func waitForProgress(_ minimum: Int, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(elapsed.waitForExistence(timeout: 8), file: file, line: line)
            let reached = NSPredicate { item, _ in
                guard let value = (item as? XCUIElement)?.value as? String, let seconds = Int(value) else { return false }
                return seconds >= minimum
            }
            let check = XCTNSPredicateExpectation(predicate: reached, object: elapsed)
            XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: 8), .completed,
                           "Playback did not reach \(minimum) s", file: file, line: line)
        }
        func closePlayer() {
            tap("audio.close")
            XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        }

        let audioRun = UUID().uuidString
        func launchShelf(seed: Bool) {
            app.launchEnvironment["MANGAREADER_AUDIO_FIXTURE"] = audioRun
            app.launchArguments = seed ? ["--audio-check"] : []
            app.launch()
            XCTAssertTrue(sections.waitForExistence(timeout: 12))
        }
        func backToShelf(_ album: String) {
            app.navigationBars[album].buttons.element(boundBy: 0).tap()
            XCTAssertTrue(sections.waitForExistence(timeout: 8))
        }
        func answerDeletion(confirm: Bool, file: StaticString = #filePath, line: UInt = #line) {
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 6), file: file, line: line)
            XCTAssertTrue(alert.buttons["取消"].exists, file: file, line: line)
            XCTAssertTrue(alert.buttons["确认删除"].exists, file: file, line: line)
            alert.buttons[confirm ? "确认删除" : "取消"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 6), file: file, line: line)
        }
        func expectEmpty(_ kind: String, album: String, file: StaticString = #filePath, line: UInt = #line) {
            let empty = app.staticTexts[kind == "音乐" ? "还没有音乐" : "还没有有声书"]
            XCTAssertTrue(empty.waitForExistence(timeout: 8), file: file, line: line)
            for id in ["audio.album." + album, "audio.album.more." + album, "audio.resume", "audio.mini.open"] {
                XCTAssertTrue(app.buttons[id].waitForNonExistence(timeout: 5),
                              "Unexpected \(id) after removing \(album)", file: file, line: line)
            }
        }

        launchShelf(seed: true)
        for label in ["书库", "漫画", "音乐", "听书"] { XCTAssertTrue(sections.buttons[label].exists) }
        XCTAssertTrue(app.buttons["shelf.more"].waitForExistence(timeout: 6))
        let samples = [("音乐", "海岸留声", "01 晨风", "02 暮潮"), ("听书", "灯塔来信", "01 启航", "02 归港")]
        var saved = [String: Int]()
        for (kind, album, first, second) in samples {
            sections.buttons[kind].tap()
            tap("audio.album." + album)
            XCTAssertTrue(app.buttons["audio.track." + second].waitForExistence(timeout: 10))
            tap("audio.track." + first)
            expectLabel(title, first)
            expectLabel(toggle, "暂停")
            // XCTest may wait over a minute for the system menu to settle.
            // Freeze the 60-second sample so automatic advance cannot race the manual skip.
            tap("audio.toggle")
            expectLabel(toggle, "播放")
            let selected = kind == "音乐" ? "单曲循环" : "列表循环"
            tap("audio.mode")
            let choice = app.buttons[kind == "音乐" ? "audio.mode.option.repeatOne" : "audio.mode.option.repeatAll"]
            if choice.waitForExistence(timeout: 2) { choice.tap() } else { tap(selected) }
            expectLabel(app.buttons["audio.mode"], selected)
            expectLabel(toggle, "播放")
            tap("audio.toggle")
            expectLabel(toggle, "暂停")
            expectLabel(title, first)
            // A manual skip must leave a repeating track.
            tap("audio.next")
            expectLabel(title, second)
            expectLabel(toggle, "暂停")
            waitForProgress(2)
            if kind == "听书" {
                let before = try position()
                tap("audio.forward")
                waitForProgress(before + 15)
            }
            snapshot(kind == "音乐" ? "audio-music" : "audio-book")
            tap("audio.toggle")
            expectLabel(toggle, "播放")
            saved[kind] = try position()
            closePlayer()
            backToShelf(album)
            XCTAssertTrue(app.buttons["audio.resume"].waitForExistence(timeout: 8))
        }
        snapshot("audio-shelf")

        // Switch away from the active book, then re-seed after relaunch.
        // Each card must restore its own track and offset from the catalog.
        for (kind, album, first, second) in samples {
            if kind == "听书" {
                app.terminate()
                launchShelf(seed: true)
            }
            sections.buttons[kind].tap()
            tap("audio.resume")
            expectLabel(title, second)
            expectLabel(toggle, "暂停")
            tap("audio.toggle")
            expectLabel(toggle, "播放")
            expectLabel(app.buttons["audio.mode"], kind == "音乐" ? "单曲循环" : "列表循环")
            let previous = try XCTUnwrap(saved[kind])
            let restored = try position()
            XCTAssertGreaterThanOrEqual(restored, previous - 1, "Lost \(kind) progress")
            XCTAssertLessThan(restored, previous + 15, "Restored the wrong \(kind) position")
            closePlayer()
            if kind == "听书" {
                tap("audio.album." + album)
                for name in [first, second] {
                    let matches = app.buttons.matching(identifier: "audio.track." + name)
                    XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 6))
                    XCTAssertEqual(matches.count, 1, "Importing an existing chapter should not duplicate it")
                }
                backToShelf(album)
            }
        }

        // Build and reorder a playlist without ever reimporting audio.
        sections.buttons["音乐"].tap()
        tap("audio.playlists")
        tap("audio.playlist.new")
        let name = app.textFields["audio.playlist.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.tap()
        name.typeText("202612")
        tap("audio.playlist.save")
        tap("audio.playlist.open.202612")
        tap("audio.playlist.insert")
        tap("audio.playlist.insert.01 晨风")
        tap("audio.playlist.insert.02 暮潮")
        tap("audio.playlist.insert.done")
        tap("audio.playlist.item.more.02 暮潮")
        tap("上移")
        let first = app.buttons["audio.playlist.track.01 晨风"]
        let second = app.buttons["audio.playlist.track.02 暮潮"]
        XCTAssertTrue(first.waitForExistence(timeout: 6) && second.exists)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            second.frame.midY < first.frame.midY
        }, object: second)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 6), .completed)
        snapshot("audio-custom-list")
        tap("audio.playlist.track.02 暮潮")
        expectLabel(title, "02 暮潮")
        tap("audio.next")
        expectLabel(title, "01 晨风")
        tap("audio.queue")
        snapshot("audio-custom-queue")
        tap("audio.queue.track.02 暮潮")
        expectLabel(title, "02 暮潮")
        expectLabel(toggle, "暂停")
        tap("audio.toggle")
        closePlayer()
        tap("audio.playlist.more")
        tap("删除歌单")
        answerDeletion(confirm: true)
        XCTAssertTrue(app.navigationBars["我的歌单"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["audio.playlist.open.202612"].waitForNonExistence(timeout: 8))
        app.navigationBars["我的歌单"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(sections.waitForExistence(timeout: 8))

        // Delete the first item while the saved playback position belongs to the second.
        for (kind, album, first, second) in samples {
            sections.buttons[kind].tap()
            tap("audio.album." + album)
            let remove = "audio.track.delete." + first
            tap(remove)
            answerDeletion(confirm: false)
            XCTAssertTrue(app.buttons["audio.track." + first].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["audio.track." + second].exists)
            tap(remove)
            answerDeletion(confirm: true)
            XCTAssertTrue(app.buttons["audio.track." + first].waitForNonExistence(timeout: 6))
            XCTAssertTrue(app.buttons["audio.track." + second].waitForExistence(timeout: 6))
            snapshot(kind == "音乐" ? "audio-song-removed" : "audio-chapter-removed")
            backToShelf(album)
        }

        app.terminate()
        launchShelf(seed: false)
        for (kind, album, first, second) in samples {
            sections.buttons[kind].tap()
            tap("audio.album." + album)
            XCTAssertTrue(app.buttons["audio.track." + second].waitForExistence(timeout: 6))
            XCTAssertFalse(app.buttons["audio.track." + first].exists)
            backToShelf(album)
            XCTAssertTrue(app.buttons["audio.resume"].waitForExistence(timeout: 6))
        }

        // Re-import the missing items to exercise removing a multi-track collection.
        app.terminate()
        launchShelf(seed: true)
        for (kind, album, first, second) in samples {
            sections.buttons[kind].tap()
            tap("audio.album." + album)
            for name in [first, second] {
                XCTAssertTrue(app.buttons["audio.track." + name].waitForExistence(timeout: 10))
            }
            backToShelf(album)
            tap("audio.resume")
            expectLabel(title, second)
            expectLabel(toggle, "暂停")
            XCTAssertGreaterThanOrEqual(try position(), try XCTUnwrap(saved[kind]) - 1)
            closePlayer()
            let more = "audio.album.more." + album
            let action = kind == "音乐" ? "删除专辑" : "删除有声书"
            tap(more)
            tap(action)
            answerDeletion(confirm: false)
            XCTAssertTrue(app.buttons["audio.album." + album].waitForExistence(timeout: 6))
            XCTAssertTrue(app.buttons["audio.mini.open"].exists)
            tap(more)
            tap(action)
            answerDeletion(confirm: true)
            expectEmpty(kind, album: album)
        }

        app.terminate()
        launchShelf(seed: false)
        for (kind, album, _, _) in samples {
            sections.buttons[kind].tap()
            expectEmpty(kind, album: album)
        }
        app.terminate()
        #endif
    }

    func testReaderRedesign() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The isolated eight-page reader fixture is only available in the simulator.")
        #else
        app.launchArguments = ["--page-curl-check", "--page-curl-reset"]
        launchFullscreen()
        expect(1)
        nextPage(); expect(2)
        nextPage(); expect(3)
        nextPage(); expect(4)
        for item in ["目录", "进度", "设置"] {
            XCTAssertTrue(app.buttons["reader.toolbar." + item].isHittable)
        }
        snapshot("redesign-reader")
        if app.buttons["移除书签"].exists {
            app.buttons["移除书签"].tap()
            if app.buttons["移除书签和笔记"].waitForExistence(timeout: 1) { app.buttons["移除书签和笔记"].tap() }
        }
        let add = app.buttons["添加书签"]
        XCTAssertTrue(add.waitForExistence(timeout: 4))
        add.tap()
        XCTAssertTrue(app.buttons["移除书签"].waitForExistence(timeout: 4))
        mode("写笔记")
        let text = app.textViews["reader.noteText"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.tap()
        let sample = "81212026"
        text.typeText(sample)
        let save = app.buttons["reader.saveNote"]
        XCTAssertTrue(save.isEnabled)
        snapshot("redesign-bookmark-note")
        save.tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
        app.buttons["关闭阅读器"].tap()
        XCTAssertTrue(app.buttons["shelf.more"].waitForExistence(timeout: 5))
        app.terminate()

        // Relaunch without the automatic fixture presentation. Verify that a real
        // shelf tile, detail page, and bookmark all restore the persisted position.
        app.launchArguments = []
        app.launch()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 12))
        for label in ["书库", "连接", "统计", "我的"] { XCTAssertTrue(tabs.buttons[label].exists) }
        XCTAssertFalse(tabs.buttons["目录"].exists)
        let resume = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "shelf.resume.", "卷页检查")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 8))
        snapshot("redesign-shelf")
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["shelf.directory"].exists)
        XCTAssertFalse(app.buttons["shelf.search"].exists)
        app.swipeDown()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "Pulling down the shelf should reveal system search")
        search.tap()
        search.typeText("notabook9971")
        XCTAssertTrue(resume.waitForNonExistence(timeout: 5))
        let cancelSearch = app.buttons.matching(NSPredicate(format: "label IN %@",
            ["取消", "Cancel", "取消搜索", "Cancel Search", "关闭", "Close", "关闭搜索", "Close Search"])).firstMatch
        XCTAssertTrue(cancelSearch.waitForExistence(timeout: 5))
        cancelSearch.tap()
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        let sort = app.buttons["shelf.sort"]
        let initialOrder = sort.label
        sort.tap()
        XCTAssertNotEqual(initialOrder, sort.label)
        sort.tap()
        let book = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "shelf.book.", "卷页检查")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        if !book.isHittable { app.swipeUp() }
        book.tap()
        XCTAssertTrue(app.navigationBars["作品详情"].waitForExistence(timeout: 6))
        let read = app.buttons["series.read"]
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        XCTAssertTrue(read.label.contains("第 4 页"), "Detail must restore the last page")
        XCTAssertTrue(app.buttons["series.range.0"].exists)
        app.buttons["series.sort"].tap()
        app.buttons["series.locate"].tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "series.chapter.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        XCTAssertTrue(row.isSelected)
        snapshot("redesign-series")
        read.tap()
        revealReader()
        expect(4)
        XCTAssertTrue(app.buttons["移除书签"].exists)
        mode("编辑笔记")
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertEqual(text.value as? String, sample)
        app.buttons["取消"].tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
        app.buttons["关闭阅读器"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        revealReader()
        expect(4)
        app.buttons["关闭阅读器"].tap()
        XCTAssertTrue(app.navigationBars["作品详情"].waitForExistence(timeout: 6))
        app.navigationBars["作品详情"].buttons.element(boundBy: 0).tap()

        XCTAssertTrue(tabs.buttons["连接"].waitForExistence(timeout: 6))
        tabs.buttons["连接"].tap()
        XCTAssertTrue(app.navigationBars["网盘和连接"].waitForExistence(timeout: 6))
        let wifi = app.buttons["sources.wifi"]
        let downloads = app.buttons["sources.downloads"]
        let webDAV = app.buttons["添加 WebDAV"]
        XCTAssertTrue(wifi.exists && downloads.exists && webDAV.exists)
        XCTAssertLessThan(wifi.frame.minY, downloads.frame.minY)
        XCTAssertLessThan(downloads.frame.minY, webDAV.frame.minY)
        XCTAssertFalse(app.segmentedControls["import.type"].exists)
        XCTAssertFalse(app.buttons["import.inbox"].exists)
        for label in ["SMB", "OPDS", "百度网盘", "阿里云盘", "iCloud 云盘及其他位置"] {
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch.exists)
        }
        snapshot("redesign-connections")
        webDAV.tap()
        XCTAssertTrue(app.buttons["连接并保存"].waitForExistence(timeout: 5))
        app.buttons["取消"].tap()
        XCTAssertTrue(app.buttons["连接并保存"].waitForNonExistence(timeout: 5))

        tabs.buttons["统计"].tap()
        let period = app.segmentedControls["statistics.period"]
        XCTAssertTrue(period.waitForExistence(timeout: 6))
        let notes = app.staticTexts["statistics.notes"]
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(Int(notes.label) ?? 0, 0, "New note must be counted")
        // This fixture has already read several pages and reopened the same title.
        // The headline may still round down to 0 minutes, so check the stored milliseconds.
        let elapsed = app.descendants(matching: .any).matching(identifier: "statistics.minutes").firstMatch
        func elapsedMilliseconds() throws -> Int {
            XCTAssertTrue(elapsed.waitForExistence(timeout: 5))
            if let number = elapsed.value as? NSNumber { return number.intValue }
            let raw = try XCTUnwrap(elapsed.value as? String, "Missing duration in milliseconds")
            return try XCTUnwrap(Int(raw.filter(\.isNumber)), "Unreadable duration: \(raw)")
        }
        func count(_ identifier: String) throws -> Int {
            let metric = app.staticTexts["statistics." + identifier]
            XCTAssertTrue(metric.waitForExistence(timeout: 5))
            return try XCTUnwrap(Int(metric.label.filter(\.isNumber)), "Unreadable \(identifier): \(metric.label)")
        }
        func showStatistic(_ button: XCUIElement) {
            for _ in 0..<4 {
                if button.exists && button.isHittable { return }
                app.swipeUp()
            }
            XCTAssertTrue(button.isHittable, "Cannot reach \(button)")
        }
        let date = app.staticTexts["statistics.date"]
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        let today = date.label
        let todayMS = try elapsedMilliseconds()
        XCTAssertGreaterThan(todayMS, 0, "Visible reading time must survive closing the reader and relaunching")
        XCTAssertGreaterThan(try count("visits"), 0)
        let active = try count("active")
        let finished = try count("finished")
        XCTAssertGreaterThan(active + finished, 0, "The fixture must count as a read title")
        snapshot("redesign-statistics")

        for label in ["周", "月", "日", "年", "总", "日"] {
            period.buttons[label].tap()
            XCTAssertTrue(period.buttons[label].isSelected)
            if label == "日" {
                XCTAssertEqual(date.label, today, "Returning to this month must restore today, not the first day")
                XCTAssertEqual(try elapsedMilliseconds(), todayMS)
                continue
            }
            XCTAssertGreaterThan(try count("days"), 0, "\(label) must include the day just read")
            let totalMS = try elapsedMilliseconds()
            XCTAssertGreaterThanOrEqual(totalMS, todayMS, "\(label) must include today's reading")
            if label == "月" {
                let currentMonth = date.label
                app.buttons["上一时段"].tap()
                XCTAssertNotEqual(date.label, currentMonth)
                app.buttons["下一时段"].tap()
                XCTAssertEqual(date.label, currentMonth)
                XCTAssertEqual(try elapsedMilliseconds(), totalMS)
                snapshot("redesign-statistics-month")
            } else if label == "总" {
                snapshot("redesign-statistics-total")
            }
        }

        app.buttons["statistics.calendar"].tap()
        let calendar = app.navigationBars["阅读日历"]
        XCTAssertTrue(calendar.waitForExistence(timeout: 5))
        let calendarMode = app.segmentedControls["statistics.calendarMode"]
        XCTAssertTrue(calendarMode.waitForExistence(timeout: 5))
        XCTAssertTrue(calendarMode.buttons["月"].isSelected)
        snapshot("redesign-statistics-calendar-month")
        calendarMode.buttons["年"].tap()
        XCTAssertTrue(calendarMode.buttons["年"].isSelected)
        snapshot("redesign-statistics-calendar-year")
        calendarMode.buttons["月"].tap()
        XCTAssertTrue(calendarMode.buttons["月"].isSelected)
        calendar.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(period.waitForExistence(timeout: 5))

        let goal = app.buttons["statistics.goal"]
        showStatistic(goal)
        goal.tap()
        let goalAlert = app.alerts["调整目标"]
        XCTAssertTrue(goalAlert.waitForExistence(timeout: 5))
        XCTAssertTrue(goalAlert.textFields.firstMatch.exists)
        XCTAssertTrue(goalAlert.buttons["确定"].exists)
        snapshot("redesign-statistics-goal")
        goalAlert.buttons["取消"].tap()
        XCTAssertTrue(goalAlert.waitForNonExistence(timeout: 5))

        let more = app.buttons["statistics.moreRanks"]
        showStatistic(more)
        more.tap()
        let ranks = app.navigationBars["阅读时长排行"]
        XCTAssertTrue(ranks.waitForExistence(timeout: 5))
        snapshot("redesign-statistics-ranks")
        ranks.buttons["选择"].tap()
        let cancelSelection = app.buttons["取消"].firstMatch
        XCTAssertTrue(cancelSelection.waitForExistence(timeout: 5))
        cancelSelection.tap()
        XCTAssertTrue(ranks.buttons["选择"].waitForExistence(timeout: 5))
        ranks.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(period.waitForExistence(timeout: 5))

        tabs.buttons["我的"].tap()
        XCTAssertTrue(app.buttons["阅读历史"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["设置"].exists)
        XCTAssertTrue(app.buttons["外观"].exists)
        snapshot("redesign-profile")
        app.buttons["设置"].tap()
        let haptic = app.switches["settings.haptics"].firstMatch
        XCTAssertTrue(haptic.waitForExistence(timeout: 6))
        let original = try XCTUnwrap(haptic.value as? String)
        func toggleFeedback() {
            haptic.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        toggleFeedback()
        XCTAssertNotEqual(haptic.value as? String, original)
        toggleFeedback()
        XCTAssertEqual(haptic.value as? String, original)
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(haptic.waitForNonExistence(timeout: 6))
        app.buttons["阅读历史"].tap()
        XCTAssertTrue(app.navigationBars["阅读历史"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history.open.")).firstMatch.exists)
        app.buttons["关闭"].tap()
        tabs.buttons["书库"].tap()
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.tap()
        revealReader()
        expect(4)
        app.buttons["移除书签"].tap()
        XCTAssertTrue(app.buttons["移除书签和笔记"].waitForExistence(timeout: 5))
        app.buttons["移除书签和笔记"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 4))
        app.terminate()
        #endif
    }

    func testVolumeContents() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The volume fixture is only available in the simulator.")
        #else
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--volume-contents-check"]
        launchFullscreen()
        expect(1, count: 2)
        if app.buttons["reader.toolbar.日间"].exists { app.buttons["reader.toolbar.日间"].tap() }
        let add = app.buttons["添加书签"]
        if add.exists { add.tap() }
        XCTAssertTrue(app.buttons["移除书签"].waitForExistence(timeout: 4))
        nextPage()
        expect(2, count: 2)

        let contents = app.buttons["reader.toolbar.目录"]
        let rows = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "reader.contents.chapter."))
        let previous = app.buttons["reader.contents.previous"]
        let next = app.buttons["reader.contents.next"]
        let order = app.buttons["reader.contents.sort"]
        let locate = app.buttons["reader.contents.locate"]
        func checkFirst(_ start: String, _ end: String, selected: Bool,
                        file: StaticString = #filePath, line: UInt = #line) {
            let row = rows.firstMatch
            // Changing appearance recreates the sheet. Wait for its content
            // before checking the first accessible row on a busy simulator.
            XCTAssertTrue(row.waitForExistence(timeout: 15), file: file, line: line)
            let predicate = NSPredicate(format: "label CONTAINS %@", "第 \(start)–\(end) 话")
            let visible = XCTNSPredicateExpectation(predicate: predicate, object: row)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 15), .completed, file: file, line: line)
            XCTAssertEqual(row.isSelected, selected, file: file, line: line)
        }

        contents.tap()
        checkFirst("1", "50", selected: true)
        XCTAssertTrue(rows.firstMatch.label.contains("正在阅读"))
        XCTAssertTrue(rows.firstMatch.label.contains("第 2 页"))
        let currentID = rows.firstMatch.identifier
        snapshot("reader-contents-light")
        XCTAssertTrue(previous.waitForExistence(timeout: 4))
        XCTAssertFalse(previous.isEnabled)
        XCTAssertTrue(next.isEnabled)
        next.tap()
        checkFirst("601", "650", selected: false)
        XCTAssertFalse(next.isEnabled)
        locate.tap()
        checkFirst("1", "50", selected: true)
        XCTAssertEqual(rows.firstMatch.identifier, currentID)
        order.tap()
        XCTAssertTrue(previous.isEnabled)
        XCTAssertFalse(next.isEnabled)
        previous.tap()
        checkFirst("751", "800", selected: false)
        order.tap()
        checkFirst("1", "50", selected: true)
        XCTAssertEqual(rows.firstMatch.identifier, currentID)

        app.buttons["reader.contents.bookmarks"].tap()
        let bookmark = app.buttons["reader.bookmark.page.1"]
        XCTAssertTrue(app.navigationBars["书签与笔记"].waitForExistence(timeout: 6))
        snapshot("reader-contents-bookmarks")
        XCTAssertTrue(bookmark.waitForExistence(timeout: 6))
        bookmark.tap()
        expect(1, count: 2)
        app.buttons["移除书签"].tap()
        app.buttons["reader.toolbar.夜间"].tap()
        XCTAssertTrue(app.buttons["reader.toolbar.日间"].waitForExistence(timeout: 15))
        XCTAssertTrue(contents.waitForExistence(timeout: 15))
        contents.tap()
        checkFirst("1", "50", selected: true)
        XCTAssertEqual(rows.firstMatch.identifier, currentID)
        XCTAssertTrue(rows.firstMatch.label.contains("第 1 页"))
        snapshot("reader-contents-dark")
        rows.firstMatch.tap()
        XCTAssertTrue(order.waitForNonExistence(timeout: 15))
        app.buttons["reader.toolbar.日间"].tap()
        app.terminate()
        #endif
    }

    func testLibraryManagement() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--management-check"]
        launchFullscreen(); expect(1)
        nextPage(); expect(2)
        app.buttons["添加书签"].tap()
        app.buttons["关闭阅读器"].tap()
        XCTAssertTrue(app.buttons["shelf.more"].waitForExistence(timeout: 5))
        snapshot("bookshelf-with-resume-card")
        tapShelfControl("shelf.manage")
        let removeFromShelf = app.buttons["移出书架：管理检查"]
        XCTAssertTrue(removeFromShelf.waitForExistence(timeout: 10))
        removeFromShelf.tap()
        XCTAssertTrue(app.buttons["加入书架：管理检查"].waitForExistence(timeout: 5))
        snapshot("shelf-remove-and-restore")
        app.buttons["完成"].tap()
        app.terminate()
        app.launchArguments = []
        app.launch()
        tapShelfControl("shelf.manage")
        XCTAssertTrue(app.buttons["加入书架：管理检查"].waitForExistence(timeout: 5), "Removal must survive restart")
        app.buttons["加入书架：管理检查"].tap()
        app.buttons["完成"].tap()
        tapShelfControl("shelf.history")
        let remove = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history.remove.")).firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(app.staticTexts["暂无阅读历史"].waitForExistence(timeout: 5))
        snapshot("history-cleared")
        app.buttons["关闭"].tap()
        app.terminate()
        // Relaunch without any fixture flags. Reopen the restored title via
        // the same production shelf and detail route a reader uses.
        app.launchArguments = []
        app.launch()
        let restoredBook = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "shelf.book.", "管理检查")).firstMatch
        XCTAssertTrue(restoredBook.waitForExistence(timeout: 12))
        if !restoredBook.isHittable { app.swipeUp() }
        restoredBook.tap()
        let details = app.navigationBars["作品详情"]
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        let read = app.buttons["series.read"]
        XCTAssertTrue(read.waitForExistence(timeout: 8))
        read.tap()
        revealReader()
        expect(1)
        nextPage(); expect(2)
        XCTAssertTrue(app.buttons["移除书签"].exists, "Clearing history preserves the bookmark on page 2")
        for page in 3...5 { nextPage(); expect(page) }
        snapshot("history-page-five-before-clear")
        app.buttons["关闭阅读器"].tap()
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        details.buttons.element(boundBy: 0).tap()
        tapShelfControl("shelf.history")
        app.buttons["清空历史"].tap()
        app.buttons["确认清空"].tap()
        XCTAssertTrue(app.staticTexts["暂无阅读历史"].waitForExistence(timeout: 5))
        app.buttons["关闭"].tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(restoredBook.waitForExistence(timeout: 12))
        if !restoredBook.isHittable { app.swipeUp() }
        restoredBook.tap()
        XCTAssertTrue(read.waitForExistence(timeout: 8))
        read.tap()
        revealReader()
        expect(1)
        snapshot("history-page-one-after-clear")
        app.buttons["关闭阅读器"].tap()
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        details.buttons.element(boundBy: 0).tap()
        tapShelfControl("shelf.directory")
        XCTAssertTrue(app.navigationBars["目录"].waitForExistence(timeout: 5))
        let folder = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
            "directory.item.", "管理检查")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        let folderID = folder.identifier
        folder.press(forDuration: 1)
        app.buttons["删除"].tap()
        XCTAssertTrue(app.buttons["确认删除"].waitForExistence(timeout: 5))
        snapshot("directory-delete-confirmation")
        app.buttons["取消"].tap()
        XCTAssertTrue(app.buttons["确认删除"].waitForNonExistence(timeout: 6))
        let preserved = app.buttons[folderID]
        XCTAssertTrue(preserved.waitForExistence(timeout: 8), "Cancelling must keep the folder and its files")
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { element, _ in
            (element as? XCUIElement)?.isHittable == true
        }, object: preserved)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        preserved.tap()
        // Wait for the child route. The previous directory can still be
        // exposed by accessibility while the navigation push is animating.
        let selectedID = String(folderID.dropFirst("directory.item.".count))
        let series = app.buttons["directory.series." + selectedID]
        XCTAssertTrue(series.waitForExistence(timeout: 8), "Must enter the selected folder after cancelling deletion")
        snapshot("directory-open-after-cancel")
        let childBar = app.navigationBars.firstMatch
        let images = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier != %@",
                                                       "directory.item.", folderID)).firstMatch
        XCTAssertTrue(images.waitForExistence(timeout: 5), "Cancelling must preserve the readable image chapter")
        let back = childBar.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.navigationBars["目录"].waitForExistence(timeout: 8))
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        XCTAssertEqual(folder.identifier, folderID)
        folder.press(forDuration: 1)
        app.buttons["删除"].tap()
        app.buttons["确认删除"].tap()
        let deleted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: folder)
        XCTAssertEqual(XCTWaiter.wait(for: [deleted], timeout: 10), .completed)
        snapshot("directory-folder-deleted")
        app.terminate()
        app.launchArguments = []
        app.launch()
        tapShelfControl("shelf.directory")
        XCTAssertTrue(app.navigationBars["目录"].waitForExistence(timeout: 5))
        XCTAssertFalse(folder.exists, "Deleted local files must remain absent after restart")
        app.terminate()
    }

    func waitForStorageSizes() {
        let calculated = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            app.staticTexts.matching(NSPredicate(format: "label == %@", "计算中…")).count == 0
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [calculated], timeout: 15), .completed, "File sizes must finish, including after deletion")
    }

    func testStorageManagement() {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--storage-check"]
        launchFullscreen(); expect(1)
        app.buttons["添加书签"].tap()
        app.buttons["关闭阅读器"].tap()
        tapShelfControl("shelf.settings")
        app.buttons["settings.storage"].tap()
        let total = app.staticTexts["storage.total"]
        XCTAssertTrue(total.waitForExistence(timeout: 15))
        let counted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "B"), object: total)
        XCTAssertEqual(XCTWaiter.wait(for: [counted], timeout: 15), .completed, "Protected SystemData must not prevent app-only accounting")
        XCTAssertFalse(app.alerts["存储空间"].exists)
        snapshot("app-storage-management")
        let formats = app.buttons["storage.books"]
        XCTAssertTrue(formats.waitForExistence(timeout: 5))
        formats.tap()
        for name in ["EPUB", "TXT", "PDF"] {
            XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 3))
        }
        snapshot("storage-ebook-breakdown")
        formats.tap()
        let clear = app.buttons["storage.clearCache"]
        for _ in 0..<4 where !clear.isHittable { app.swipeUp() }
        XCTAssertTrue(clear.isHittable)
        XCTAssertTrue(clear.isEnabled)
        snapshot("storage-cache-selection")
        clear.tap()
        app.buttons["确认清理缓存"].tap()
        XCTAssertTrue(app.alerts["存储空间"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.alerts.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "清理完成")).firstMatch.exists)
        app.buttons["好"].tap()
        app.terminate()
        app.launchArguments = ["--page-curl-check", "--storage-check"]
        launchFullscreen(); expect(1)
        XCTAssertTrue(app.buttons["移除书签"].exists, "Cache cleanup preserves comic, progress and bookmark")
        app.buttons["关闭阅读器"].tap()
        tapShelfControl("shelf.settings")
        app.buttons["settings.storage"].tap()
        let manage = app.buttons["storage.manageLocal"]
        XCTAssertTrue(manage.waitForExistence(timeout: 10))
        if !manage.isHittable { app.swipeUp(velocity: .slow) }
        manage.tap()
        let select = app.buttons["选择：存储管理检查"]
        XCTAssertTrue(select.waitForExistence(timeout: 10))
        waitForStorageSizes()
        select.tap()
        app.buttons["storage.deleteFiles"].tap()
        app.buttons["确认删除本机文件"].tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: select)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 15), .completed)
        waitForStorageSizes()
        snapshot("storage-selected-files-deleted")
        app.terminate()
    }

    func smoothingControls(pdf: Bool) {
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--smoothing-check"] + (pdf ? ["--page-curl-pdf"] : [])
        launchFullscreen(); expect(1, count: pdf ? 3 : 8)
        app.buttons["reader.toolbar.设置"].tap()
        let control = app.segmentedControls["reader.smoothing"]
        let scroll = app.scrollViews["reader.settingsScroll"]
        if !control.isHittable { scroll.swipeUp() }
        XCTAssertTrue(control.buttons["轻柔"].isSelected, "New installs default to gentle smoothing")
        let textProtection = app.switches["reader.protectText"]
        XCTAssertEqual(textProtection.value as? String, "1")
        control.buttons["标准"].tap()
        if !app.buttons["卷轴模式"].isHittable { scroll.swipeDown() }
        app.buttons["卷轴模式"].tap()
        snapshot(pdf ? "pdf-smoothing-settings" : "image-smoothing-settings")
        app.buttons["完成"].tap()
        let first = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "reader.stripPage.")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertEqual(first.value as? String, "平滑：标准")
        app.scrollViews["reader.stripViewport"].swipeUp()
        let advance = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", pdf ? "1 / 3" : "1 / 8"), object: counter)
        XCTAssertEqual(XCTWaiter.wait(for: [advance], timeout: 10), .completed)
        app.buttons["关闭阅读器"].tap()
        app.terminate()
        app.launchArguments = ["--page-curl-check", "--smoothing-check"] + (pdf ? ["--page-curl-pdf"] : [])
        launchFullscreen()
        app.buttons["reader.toolbar.设置"].tap()
        if !control.isHittable { scroll.swipeUp() }
        XCTAssertTrue(control.buttons["标准"].isSelected, "Smoothing level must persist")
        XCTAssertEqual(textProtection.value as? String, "1")
        control.buttons["关闭"].tap()
        if !app.buttons["普通模式"].isHittable { scroll.swipeDown() }
        app.buttons["普通模式"].tap()
        app.buttons["完成"].tap()
        if pdf {
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "reader.vectorPDF").firstMatch.waitForExistence(timeout: 10), "Off restores native vector PDF rendering")
        }
        snapshot(pdf ? "smoothing-off-original-pdf" : "smoothing-off-original-image")
        app.terminate()
    }
    func testSmoothingImages() { smoothingControls(pdf: false) }
    func testSmoothingPDF() { smoothingControls(pdf: true) }

    func testPDFVectorPageCurl() {
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["--page-curl-check", "--page-curl-reset", "--page-curl-pdf"]
        launchFullscreen(); expect(1, count: 3)
        drag(right: false); expect(2, count: 3)
        snapshot("pdf-page-2")
        app.terminate()
    }
}
