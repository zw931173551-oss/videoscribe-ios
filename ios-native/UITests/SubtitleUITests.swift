import XCTest

final class SubtitleUITests: XCTestCase {
    /// Install the app and stage a readable hard-subtitled subtitle-qa.mp4 in its Documents first.
    func testPreviewExportArchiveAndReopen() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "subtitle-qa.mp4"
        app.launch()
        let entry = app.buttons["tool-subtitles"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        let preview = app.buttons["生成连续预览"]
        reveal(preview,in: app)
        XCTAssertTrue(preview.isEnabled)
        preview.tap()
        let complete = app.buttons["生成完整视频"]
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready,object: complete)],timeout: 60),.completed,
                       app.staticTexts["subtitleStatus"].label)
        guard complete.isEnabled else { return }
        let replay = app.buttons["从头播放预览"]
        reveal(replay,in: app)
        replay.tap()
        reveal(complete,in: app)
        complete.tap()
        let save = app.buttons["保存到记录"]
        XCTAssertTrue(save.waitForExistence(timeout: 90),app.staticTexts["subtitleStatus"].label)
        guard save.exists else { return }
        reveal(save,in: app)
        save.tap()
        XCTAssertTrue(app.buttons["已保存到记录"].waitForExistence(timeout: 8))
        app.buttons["关闭工具"].tap()
        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        app.buttons["tab-records"].tap()
        let record = app.buttons.containing(.staticText,identifier: "去字幕视频").firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 8), app.debugDescription)
        guard record.exists else { return }
        record.tap()
        XCTAssertTrue(app.navigationBars["去字幕视频"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["导出文件"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "字幕处理记录重开"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Stage the fixed case 9 input in Documents and its two references in Files.
    func testCleanReferencePreviewRejectsWrongTimeThenExports() throws {
        guard ProcessInfo.processInfo.environment["V07_SUBTITLE_REFERENCE_FIXTURES"] == "1" else {
            throw XCTSkip("需要已准备的无字幕原片对照夹具")
        }
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "subtitle-qa.mp4"
        app.launch()
        let entry = app.buttons["tool-subtitles"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        let image = app.images["视频画面，可在下方调整选区"]
        reveal(image, in: app)
        image.coordinate(withNormalizedOffset: CGVector(dx: 0.368, dy: 0.648))
            .press(forDuration: 0.05, thenDragTo: image.coordinate(withNormalizedOffset: CGVector(dx: 0.633, dy: 0.793)))
        let start = app.sliders["开始时间"]
        reveal(start, in: app)
        start.adjust(toNormalizedSliderPosition: 1.0 / 6.0)
        let end = app.sliders["结束时间"]
        reveal(end, in: app)
        end.adjust(toNormalizedSliderPosition: 5.0 / 6.0)
        let reference = app.buttons["用无字幕原片"].firstMatch
        reveal(reference, in: app)
        reference.tap()
        let picker = app.buttons["subtitleCleanReferencePicker"]
        reveal(picker, in: app)
        picker.tap()
        selectLocalFile("V07ReferenceWrongTime", in: app)
        let preview = app.buttons["生成连续预览"]
        reveal(preview, in: app)
        preview.tap()
        let status = app.staticTexts["subtitleStatus"]
        let refused = NSPredicate(format: "exists == true AND (label CONTAINS %@ OR label CONTAINS %@)", "不匹配", "错位")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: refused, object: status)], timeout: 30),
                       .completed, status.label)
        XCTAssertFalse(app.buttons["生成完整视频"].isEnabled)
        reveal(picker, in: app)
        picker.tap()
        selectLocalFile("V07ReferenceCase9", in: app)
        reveal(preview, in: app)
        preview.tap()
        let complete = app.buttons["生成完整视频"]
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: complete)], timeout: 60),
                       .completed, status.label)
        reveal(complete, in: app)
        complete.tap()
        let save = app.buttons["保存到记录"]
        XCTAssertTrue(save.waitForExistence(timeout: 60), status.label)
        reveal(save, in: app)
        save.tap()
        XCTAssertTrue(app.buttons["已保存到记录"].waitForExistence(timeout: 8))
    }

    private func selectLocalFile(_ name: String, in app: XCUIApplication) {
        let picker = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        if !picker.waitForExistence(timeout: 3) {
            let browse = app.tabBars.buttons.matching(NSPredicate(format: "label IN %@", ["Browse", "浏览"])).firstMatch
            if browse.isHittable { browse.tap() }
            let device = app.cells["DOC.sidebar.item.我的iPhone"]
            if device.isHittable { device.tap() }
        }
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        guard picker.exists else { return }
        picker.tap()
        let open = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开"])).firstMatch
        if open.exists && open.isHittable { open.tap() }
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let safe = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.78))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.31))
        for _ in 0..<6 where !element.isHittable {
            let isAbove = element.exists && element.frame.midY < app.frame.midY
            if isAbove { upper.press(forDuration: 0.02, thenDragTo: safe) }
            else { safe.press(forDuration: 0.02, thenDragTo: upper) }
        }
        XCTAssertTrue(element.isHittable)
    }
}
