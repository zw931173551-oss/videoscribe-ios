import UIKit
import XCTest
final class UpgradeUITests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    func testRenamedHomeAndSettingsDeveloperCredit() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["自媒体助手"].firstMatch.waitForExistence(timeout: 8))
        app.buttons["tab-3"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))

        let credit = app.staticTexts["settingsDeveloperCredit"]
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.27))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.78))
        for _ in 0..<6 where !credit.isHittable {
            lower.press(forDuration: 0.05, thenDragTo: upper)
        }
        XCTAssertTrue(credit.isHittable)
        XCTAssertEqual(credit.label, "软件开发：无锋")
        XCTAssertFalse(app.buttons["商单读取规则"].exists)
        XCTAssertFalse(app.buttons["数据连接设置"].exists)
        let lastSettingsLink = app.buttons["导出数据与备份"]
        XCTAssertTrue(lastSettingsLink.exists)
        XCTAssertGreaterThan(credit.frame.minY, lastSettingsLink.frame.maxY)
        capture("developer-credit")
    }

    func testV07EntryPointsAndRecords() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["tab-records"].waitForExistence(timeout: 5))
        guard app.buttons["tab-records"].exists else { return }
        XCTAssertTrue(app.buttons["tab-0"].isHittable)
        XCTAssertTrue(app.buttons["提取文案"].isHittable)
        XCTAssertTrue(app.buttons["下载视频"].isHittable)
        for (key, title) in [("ocr","图片提文案"), ("record","现场录音"), ("subtitles","视频去字幕"), ("audio","提取视频音频")] {
            let entry = app.buttons["tool-" + key]
            XCTAssertTrue(entry.isHittable, title)
            entry.tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), title)
            app.buttons["关闭工具"].tap()
        }
        capture("v07-tools")
        app.buttons["tab-records"].tap()
        XCTAssertTrue(app.textFields["搜索标题或文案"].waitForExistence(timeout: 5))
        capture("v07-records")
    }
    func testV07OpensV06TranscriptAfterUpgrade() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["tab-records"].tap()
        let record = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "historyRecord-")).firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 6))
        guard record.exists else { return }
        record.tap()
        XCTAssertTrue(app.buttons["segment-0"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.sliders["playbackSlider"].exists)
    }

    func testV07MiddleSegmentWithKeyboardVisible() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "review.mp4"
        app.launch()
        app.buttons["提取文案"].tap()
        let timeline = app.scrollViews["timedTranscriptList"].firstMatch
        let first = app.buttons["edit-segment-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 140))
        let edit = app.buttons["edit-segment-1"]
        for _ in 0..<5 where !edit.isHittable {
            let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.44, dy: 0.83))
            let end = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.44, dy: 0.16))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        if !edit.isHittable { capture("无法滚动到第二段"); print(timeline.debugDescription) }
        XCTAssertTrue(edit.isHittable)
        edit.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 12))
        let editor = app.descendants(matching:.any).matching(identifier:"segmentEditor").firstMatch
        XCTAssertTrue(editor.isHittable)
        let neighbor = [app.buttons["segment-0"], app.buttons["segment-2"]].contains { row in
            row.exists && row.isHittable && row.frame.midY < keyboard.frame.minY
        }
        XCTAssertTrue(neighbor, "相邻片段必须可见并能点击")
        capture("v07-keyboard-and-neighbor")
    }

    func testV07SearchFindsSpokenWords() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "review.mp4"
        app.launch()
        app.buttons["提取文案"].tap()
        let first = app.buttons["segment-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 145))
        guard let word = first.label.range(of: "[A-Za-z]{2,}", options: .regularExpression) else {
            XCTFail("首段未出现样片中可搜索的 AR 等术语"); return
        }
        let needle = String(first.label[word])
        app.buttons["搜索全文"].tap()
        let input = app.textFields["搜索全文"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText(needle)
        let position = app.staticTexts["searchPosition"]
        XCTAssertTrue(position.waitForExistence(timeout: 5))
        XCTAssertTrue(position.label.hasPrefix("1/"), position.label)
        input.typeText("zzzz")
        XCTAssertEqual(position.label, "0")
        XCTAssertFalse(app.buttons["下一个匹配"].isEnabled)
        app.buttons["完成搜索"].tap()
        XCTAssertTrue(app.buttons["复制全文"].waitForExistence(timeout: 6))
    }

    func testBrandLexiconSearchKeepsTranscriptText() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "review.mp4"
        app.launch()
        app.buttons["提取文案"].tap()
        let segment = app.buttons["segment-0"]
        XCTAssertTrue(segment.waitForExistence(timeout: 145))
        let original = segment.label
        app.buttons["edit-segment-0"].tap()
        let lexicon = app.buttons["品牌词库"]
        XCTAssertTrue(lexicon.waitForExistence(timeout: 8))
        lexicon.tap()
        let query = app.textFields["brandLexiconSearch"]
        XCTAssertTrue(query.waitForExistence(timeout: 8))
        query.tap()
        query.typeText("CHAGEE")
        let brand = app.buttons["复制霸王茶姬"].firstMatch
        XCTAssertTrue(brand.waitForExistence(timeout: 8))
        brand.tap()
        XCTAssertTrue(app.buttons["已复制霸王茶姬"].firstMatch.exists)
        capture("v07-brand-lexicon")
        query.tap()
        query.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "CHAGEE".count))
        query.typeText("M Stand")
        XCTAssertTrue(app.buttons["复制M Stand"].firstMatch.waitForExistence(timeout: 8))
        query.tap()
        query.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "M Stand".count))
        query.typeText("San Disk")
        let sandisk = app.buttons["复制SanDisk"].firstMatch
        XCTAssertTrue(sandisk.waitForExistence(timeout: 8))
        let chinese = app.buttons["复制闪迪"].firstMatch
        XCTAssertTrue(chinese.waitForExistence(timeout: 8))
        sandisk.tap()
        XCTAssertTrue(app.buttons["已复制SanDisk"].firstMatch.exists)
        chinese.tap()
        XCTAssertTrue(app.buttons["已复制闪迪"].firstMatch.exists)
        app.buttons["关闭"].tap()
        app.buttons["edit-segment-0"].tap()
        XCTAssertTrue(segment.waitForExistence(timeout: 8))
        XCTAssertEqual(segment.label, original)
    }

    func testBrandLexiconPrivateReplayAppliesOnlySelectedCorrection() throws {
        guard ProcessInfo.processInfo.environment["V07_PRIVATE_RECORDING_REPLAY"] == "1" else {
            throw XCTSkip("需要已同意使用的真机朗读夹具")
        }
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "sample.wav"
        app.launch()
        app.buttons["提取文案"].tap()
        XCTAssertTrue(app.buttons["edit-segment-0"].waitForExistence(timeout: 80))
        let source = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "segment-"))
            .matching(NSPredicate(format: "label CONTAINS %@", "霸王茶几")).firstMatch
        XCTAssertTrue(source.exists)
        let edit = app.buttons[source.identifier.replacingOccurrences(of: "segment-", with: "edit-segment-")]
        for _ in 0..<3 where !edit.isHittable { app.scrollViews["timedTranscriptList"].firstMatch.swipeUp() }
        XCTAssertTrue(edit.isHittable)
        edit.tap()
        app.buttons["品牌词库"].tap()
        let candidate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "将「霸王茶几」改为「霸王茶姬」")).firstMatch
        XCTAssertTrue(candidate.waitForExistence(timeout: 8))
        candidate.tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 8))
        edit.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "segment-"))
            .matching(NSPredicate(format: "label CONTAINS %@", "霸王茶姬")).firstMatch.waitForExistence(timeout: 8))
    }
    func testAudioToolExtractsOriginalFromPhotoLibraryVideo() throws {
        let app = try openToolPhotoLibrary("audio")
        try selectVideoInPhotoLibrary(app)
        let extract = app.buttons["导出原声"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: extract)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        extract.tap()
        XCTAssertTrue(app.buttons["试听输出"].waitForExistence(timeout: 30))
    }

    func testSubtitleToolLoadsPhotoLibraryVideoForPreview() throws {
        let app = try openToolPhotoLibrary("subtitles")
        try selectVideoInPhotoLibrary(app)
        let preview = app.buttons["生成连续预览"]
        XCTAssertTrue(preview.waitForExistence(timeout: 30))
        XCTAssertTrue(preview.isEnabled)
        XCTAssertTrue(app.sliders["结束时间"].exists)
    }

    private func openToolPhotoLibrary(_ tool: String) throws -> XCUIApplication {
        guard ProcessInfo.processInfo.environment["V07_TOOL_PHOTO_VIDEO_FIXTURE"] == "1" else {
            throw XCTSkip("需要在测试模拟器相册添加短视频")
        }
        let app = XCUIApplication()
        app.launch()
        app.buttons["tool-" + tool].tap()
        let album = app.buttons["toolAlbumPicker"]
        XCTAssertTrue(album.waitForExistence(timeout: 5))
        let files = app.buttons["toolFilesPicker"]
        XCTAssertTrue(album.isHittable)
        XCTAssertTrue(files.isHittable)
        XCTAssertLessThan(album.frame.midX, files.frame.midX)
        XCTAssertEqual(album.frame.midY, files.frame.midY, accuracy: 2)
        album.tap()
        return app
    }

    private func selectVideoInPhotoLibrary(_ app: XCUIApplication) throws {
        let video = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 45), app.debugDescription)
        video.tap()
    }

    func testV07AudioSeparationAndArchive() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "review.mp4"
        app.launch()
        app.buttons["tool-audio"].tap()
        for operation in ["导出原声", "分离背景音乐", "提取人声"] {
            let button = app.buttons[operation]
            XCTAssertTrue(button.isEnabled, operation)
            guard button.isEnabled else { return }
            button.tap()
            let preview = app.buttons["试听输出"]
            XCTAssertTrue(preview.waitForExistence(timeout: 150), operation)
            guard preview.exists else { return }
            preview.tap()
            let save = app.buttons["保存到记录"]
            for _ in 0..<3 where !save.isHittable { app.swipeUp() }
            save.tap()
            XCTAssertTrue(app.buttons["已存入记录"].waitForExistence(timeout: 8))
            for _ in 0..<3 where !app.buttons["分离背景音乐"].isHittable { app.swipeDown() }
        }
        app.buttons["关闭工具"].tap()
        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        app.buttons["tab-records"].tap()
        for title in ["背景音乐", "人声"] {
            let record = app.buttons.containing(.staticText, identifier: title).firstMatch
            XCTAssertTrue(record.waitForExistence(timeout: 8), title)
            guard record.exists else { return }
            record.tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 8))
            app.navigationBars[title].buttons.element(boundBy: 0).tap()
        }
    }
    func testAudioCancelKeepsSavedOriginal() throws {
        guard ProcessInfo.processInfo.environment["V07_AUDIO_CANCEL_FIXTURE"] == "1" else {
            throw XCTSkip("需要准备长音频取消测试夹具")
        }
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "audio-cancel-qa.m4a"
        app.launch()
        app.buttons["tool-audio"].tap()
        app.buttons["导出原声"].tap()

        let save = app.buttons["保存到记录"]
        XCTAssertTrue(save.waitForExistence(timeout: 30))
        for _ in 0..<3 where !save.isHittable { app.swipeUp() }
        save.tap()
        let saved = app.buttons["已存入记录"]
        XCTAssertTrue(saved.waitForExistence(timeout: 8))

        let separate = app.buttons["分离背景音乐"]
        for _ in 0..<3 where !separate.isHittable { app.swipeDown() }
        separate.tap()
        let cancel = app.buttons["取消处理"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        if !cancel.isHittable { app.swipeUp() }
        cancel.tap()
        XCTAssertTrue(app.staticTexts["已取消处理。"].waitForExistence(timeout: 30))

        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        XCTAssertFalse(saved.isEnabled)
        XCTAssertTrue(app.buttons["导出文件"].exists)
        let preview = app.buttons["试听输出"]
        for _ in 0..<3 where !preview.isHittable { app.swipeUp() }
        preview.tap()
        XCTAssertTrue(app.sliders["音频播放进度"].waitForExistence(timeout: 8))
    }
    func testBriefReaderEntryAndValidation() throws {
        let app = appWithDeferredWorkspaces()
        app.launch()
        openHomeEntry("tab-2", app)
        let entry = app.buttons["openBrief"]
        if !entry.isHittable { app.swipeUp() }
        entry.tap()
        app.buttons["读取商单"].tap()
        XCTAssertTrue(app.staticTexts["请粘贴包含飞书文档地址的分享内容。"].exists)
        guard let link = ProcessInfo.processInfo.environment["BF_TEST_LINK"] else { return }
        let input = app.descendants(matching: .any)["briefInput"]
        input.tap()
        input.typeText(link)
        app.buttons["读取商单"].tap()
        let textButton = app.buttons["查看提取文字"]
        let ready = NSPredicate(format: "exists == true AND enabled == true")
        let wait = XCTNSPredicateExpectation(predicate: ready, object: textButton)
        XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 30), .completed, app.staticTexts["briefStatus"].label)
        guard textButton.isEnabled else { return }
        if let baseline = ProcessInfo.processInfo.environment["BF_EXPECT_COUNTS"] {
            XCTAssertTrue(app.staticTexts["briefStatus"].label.contains(baseline), app.staticTexts["briefStatus"].label)
        }
        app.buttons["拍摄清单"].tap()
        let mark = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "brief-check-")).firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        let before = mark.value as? String
        mark.tap()
        let after = mark.value as? String
        XCTAssertNotEqual(before, after)
        app.buttons["完成"].tap()
        app.buttons["拍摄清单"].tap()
        XCTAssertEqual(mark.value as? String, after)
        mark.tap()
        app.buttons["完成"].tap()
        textButton.tap()
        XCTAssertTrue(app.navigationBars["提取文字"].exists)
    }
    func testBindMySharedHomeAndReopen() {
        let app = appWithDeferredWorkspaces()
        func openMyPage() {
            app.launch()
            openHomeEntry("tab-1", app)
            app.buttons["我的账号"].firstMatch.tap()
        }
        openMyPage()
        if app.buttons["更换主页"].exists { app.buttons["更换主页"].tap() }
        let field = app.textFields["粘贴我的主页分享文字"]
        field.tap()
        field.typeText("2- 长按复制此条消息，打开抖音搜索，查看TA的更多作品。 https://v.douyin.com/TKkT6a1aD3w/ 0@5.com :8pm")
        app.buttons["绑定我的主页"].tap()
        XCTAssertTrue(app.alerts.firstMatch.staticTexts["https://v.douyin.com/TKkT6a1aD3w/"].exists)
        app.buttons["确认保存"].tap()
        XCTAssertTrue(app.links["打开我的抖音主页"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["刷新公开数据"].waitForExistence(timeout: 80))
        let report = app.buttons["查看我的作品和图表"]
        for _ in 0..<3 where !report.isHittable { app.swipeDown(velocity: .slow) }
        XCTAssertTrue(report.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(report.isHittable)
        report.tap()
        XCTAssertTrue(app.staticTexts["publicWorkCount"].waitForExistence(timeout: 5))
        app.terminate()
        openMyPage()
        XCTAssertTrue(app.links["打开我的抖音主页"].exists)
        XCTAssertTrue(app.buttons["刷新公开数据"].exists)
    }
    func testLiveSharedProfilePaste() {
        let app = appWithDeferredWorkspaces()
        app.launchArguments += ["-creator.public.v1","<7b226163636f756e7473223a5b5d7d>","-creator.service.url",""]
        app.launch(); openHomeEntry("tab-1", app)
        let f = app.textFields["粘贴抖音分享文字或链接"]
        f.tap(); f.typeText("9- 长按复制此条消息，打开抖音搜索，查看TA的更多作品。 https://v.douyin.com/GoJ_9TSCzlA/ 5@2.com :9pm")
        submitAccountQuery(app)
        XCTAssertTrue(app.navigationBars["氯化物"].waitForExistence(timeout:60))
        let count = app.staticTexts["publicWorkCount"]
        XCTAssertTrue(count.waitForExistence(timeout:5))
        XCTAssertFalse(count.label.contains(" 0 条"))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        for _ in 0..<3 {
            if app.descendants(matching: .any)["publicLikesChart"].isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(app.descendants(matching: .any)["publicLikesChart"].exists)

        capture("phone-independent-account-and-chart")
    }
    func testLiveSharedMuseAuthor() {
        let app = appWithDeferredWorkspaces()
        app.launchArguments += ["-creator.public.v1","<7b226163636f756e7473223a5b5d7d>","-creator.service.url",""]
        app.launch(); openHomeEntry("tab-1", app)
        let f = app.textFields["粘贴抖音分享文字或链接"]
        f.tap(); f.typeText("9.92 复制打开抖音，看看【氯化物的作品】Muse模型解析以及类似的各类助手全面解析 我也算... https://v.douyin.com/pgr_-IqxzSI/ 01/15 W@Z.MJ :9pm vFU:/")
        submitAccountQuery(app)
        XCTAssertTrue(app.navigationBars["氯化物"].waitForExistence(timeout:60))
        let count = app.staticTexts["publicWorkCount"]
        XCTAssertTrue(count.waitForExistence(timeout:5))
        XCTAssertFalse(count.label.contains(" 0 条"))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        for _ in 0..<3 {
            if app.descendants(matching: .any)["publicLikesChart"].isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(app.descendants(matching: .any)["publicLikesChart"].exists)

        capture("phone-independent-account-and-chart")
    }
    func testAuthorLookupWithCachedWork() throws {
        let app = appWithDeferredWorkspaces()
        let id = "1234567890123456789"
        let account: [String:Any] = ["sec_uid":"test-account", "nickname":"回归测试作者", "last_seen":1, "posts":[["aweme_id":id]], "hot":[], "terms":[], "history":[]]
        let bytes = try JSONSerialization.data(withJSONObject: ["accounts":[account]])
        app.launchArguments += ["-creator.public.v1", "<" + bytes.map {String(format:"%02x",$0)}.joined() + ">"]
        app.launch()
        openHomeEntry("tab-1", app)
        let field = app.textFields["粘贴抖音分享文字或链接"]
        field.tap(); field.typeText("https://www.douyin.com/video/" + id)
        submitAccountQuery(app)
        XCTAssertTrue(app.navigationBars["回归测试作者"].waitForExistence(timeout:5))
    }
    func testCompositionExamples() throws {
        let app = appWithDeferredWorkspaces()
        let frames = ["门头招牌", "店员对话", "双杯同框", "五杯同框", "咖啡杯身", "多人合影", "出镜口播", "未指定动作"]
        let tips = ["正对门店","两人分站","两杯左右","多杯前后","杯身正面","人物并排","人物看向","写下要拍"]
        let plans = frames.map { frame -> [String:Any] in
            ["title":frame,"id":UUID().uuidString,"guide":"","shots":[["id":UUID().uuidString,"frame":frame,"speech":"","done":false,"scale":"中景"]]]
        }
        let bytes = try JSONSerialization.data(withJSONObject: plans)
        app.launchArguments += ["-creator.shots.v1", "<" + bytes.map { String(format:"%02x",$0) }.joined() + ">"]
        app.launch()
        openHomeEntry("tab-2", app)
        app.buttons["拍摄指南与分镜"].tap()
        for (i, frame) in frames.enumerated() {
            app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@",frame)).firstMatch.tap()
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH %@",tips[i])).firstMatch.waitForExistence(timeout:3))
            capture("composition-" + String(i))
            app.buttons["取消"].tap()
        }
    }
    func testDealAndShotEntryPersistence() {
        let app = appWithDeferredWorkspaces()
        app.launch()
        openHomeEntry("tab-2", app)
        app.buttons["商单账款"].tap()
        app.buttons["新增商单"].tap()
        let title = "回归商单-" + String(UUID().uuidString.prefix(7))
        let name = app.textFields["商家或项目名称"]
        name.tap(); name.typeText(title)
        for (key, value) in [("固定费用", "100"), ("主填有效佣金", "20"), ("备用有效佣金", "35"), ("已实收","10")] {
            let field = app.textFields["deal-" + key]
            field.tap(); field.typeText(value)
        }
        app.buttons["收起键盘"].tap()
        app.switches["采用备用佣金结算"].coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        app.buttons["保存"].tap()
        let saved = app.buttons.matching(NSPredicate(format:"label CONTAINS %@ AND label CONTAINS %@",title,"125")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout:5))
        app.terminate(); app.launch(); openHomeEntry("tab-2", app); app.buttons["商单账款"].tap()
        XCTAssertTrue(saved.exists)
        app.navigationBars.buttons.element(boundBy:0).tap()
        app.buttons["拍摄指南与分镜"].tap()
        app.buttons["新建分镜"].tap()
        let project = app.textFields["拍摄项目"]; project.tap(); project.typeText(title)
        let shot = app.textFields["画面与动作"]; shot.tap(); shot.typeText("门头与店名")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format:"label CONTAINS %@",title)).firstMatch.waitForExistence(timeout:5))
    }
    func testImportCreatorMetricsThroughFiles() throws {
        guard ProcessInfo.processInfo.environment["BF_FILES_FIXTURE"] == "1" else { throw XCTSkip("需要测试文件") }
        let app = appWithDeferredWorkspaces(); app.launch()
        openHomeEntry("tab-1", app)
        app.buttons["我的账号"].firstMatch.tap()
        let importButton = app.buttons["从文件导入作品数据"]
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.74))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.48))
        for _ in 0..<6 where !importButton.isHittable {
            lower.press(forDuration: 0.05, thenDragTo: upper)
        }
        XCTAssertTrue(importButton.isHittable, app.debugDescription)
        importButton.tap()
        let browse = app.tabBars.buttons["浏览"]
        if browse.waitForExistence(timeout: 12) { browse.tap() }
        let local = app.cells["DOC.sidebar.item.我的iPhone"]
        if local.waitForExistence(timeout: 5), local.isHittable { local.tap() }
        let file = app.descendants(matching:.any).matching(NSPredicate(format:"label BEGINSWITH %@", "BF-作品数据")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout:5),app.debugDescription)
        guard file.exists else { return }
        file.tap()
        let done = app.buttons.matching(NSPredicate(format:"label IN %@", ["Open","打开"])).firstMatch
        let picked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in importButton.isHittable || done.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [picked], timeout: 10), .completed, app.debugDescription)
        if done.isHittable { done.tap() }
        let count = app.staticTexts["当前样本 1 条"]
        for _ in 0..<5 where !count.isHittable { app.swipeUp() }
        XCTAssertTrue(count.waitForExistence(timeout:8),app.debugDescription)
        XCTAssertTrue(app.staticTexts["回归素材"].exists)
    }
    func testOfflineBriefAndPublicReports() throws {
        guard ProcessInfo.processInfo.environment["BF_FILES_FIXTURE"] == "1" else { throw XCTSkip("需要测试文件") }
        let app = appWithDeferredWorkspaces(); app.launch(); openHomeEntry("tab-2", app)
        app.buttons["离线商单资料库"].tap()
        app.buttons["导入离线 BF 资料包"].tap()
        selectFixture(app, prefix:"星巴克-验证")
        let saved = app.buttons.matching(NSPredicate(format:"label CONTAINS %@", "经典咖啡十次卡")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout:20),app.debugDescription)
        guard saved.exists else { return }
        saved.tap()
        XCTAssertTrue(app.webViews.firstMatch.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "推广产品")).firstMatch.waitForExistence(timeout:15))
        app.buttons["检查离线图片和视频"].tap()
        let audit = app.staticTexts["offlineAudit"]
        let done = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label CONTAINS %@ AND label CONTAINS %@", "图片 23/23，视频 20/20", "文件读取完成"),object:audit)
        XCTAssertEqual(XCTWaiter.wait(for:[done],timeout:180),.completed,audit.label)
        app.buttons["完成"].tap()
        openHomeEntry("tab-1", app)
        app.buttons["对比与监控"].tap()
        app.buttons["导入抖析公开样本"].tap()
        selectFixture(app,prefix:"BF-公开样本")
        for title in ["对比对照1", "对比对照2"] {
            let check = app.buttons[title]
            for _ in 0..<4 where !check.isHittable { app.swipeUp() }
            XCTAssertTrue(check.isHittable, app.debugDescription)
            check.tap()
        }
        let chart = app.staticTexts["粉丝数对比"]
        for _ in 0..<4 where !chart.isHittable { app.swipeUp() }
        XCTAssertTrue(chart.exists)
    }
    private func selectFixture(_ app: XCUIApplication, prefix: String) {
        let file = app.descendants(matching:.any).matching(NSPredicate(format:"label BEGINSWITH %@",prefix)).firstMatch
        if !file.waitForExistence(timeout:2) {
            let browse = app.tabBars.buttons["浏览"]
            if browse.waitForExistence(timeout:8) { browse.tap() }
            let local = app.cells["DOC.sidebar.item.我的iPhone"]
            if local.waitForExistence(timeout:3), local.isHittable { local.tap() }
        }
        XCTAssertTrue(file.waitForExistence(timeout:5),app.debugDescription)
        guard file.exists else { return }; file.tap()
        let open = app.buttons.matching(NSPredicate(format:"label IN %@", ["Open","打开"])).firstMatch
        if open.exists && open.isHittable { open.tap() }
    }
    func testBackgroundPhotoFadeAndPersistence() {
        let app = XCUIApplication()
        app.launch()
        openHomeEntry("tab-3", app)
        let choose = app.buttons["chooseBackgroundPhoto"]
        revealBackgroundControl(choose, in: app)
        choose.tap()
        let first = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        first.tap()

        let fade = app.sliders["backgroundFade"]
        revealBackgroundControl(fade, in: app)
        fade.adjust(toNormalizedSliderPosition: 0.6)
        let customFade = fade.value as? String
        XCTAssertNotNil(customFade)
        let current = app.staticTexts["currentBackground"]
        XCTAssertEqual(current.label, "自选照片")
        capture("background-photo-faded")

        app.terminate()
        app.launch()
        openHomeEntry("tab-3", app)
        revealBackgroundControl(current, in: app)
        XCTAssertEqual(current.label, "自选照片")
        let linen = app.buttons["background-linen"]
        revealBackgroundControl(linen, in: app)
        linen.tap()
        XCTAssertEqual(linen.value as? String, "已选择")
        revealBackgroundControl(fade, in: app)
        fade.adjust(toNormalizedSliderPosition: 0.22)
        let presetFade = fade.value as? String
        XCTAssertNotEqual(presetFade, customFade)

        app.terminate()
        app.launch()
        openHomeEntry("tab-3", app)
        revealBackgroundControl(linen, in: app)
        XCTAssertEqual(linen.value as? String, "已选择")
        revealBackgroundControl(fade, in: app)
        XCTAssertEqual(fade.value as? String, presetFade)
        let useCustom = app.buttons["useCustomBackground"]
        revealBackgroundControl(useCustom, in: app)
        useCustom.tap()
        revealBackgroundControl(fade, in: app)
        XCTAssertEqual(fade.value as? String, customFade)

        let reset = app.buttons["恢复默认背景"]
        revealBackgroundControl(reset, in: app)
        reset.tap()
        revealBackgroundControl(app.buttons["background-coast"], in: app)
        XCTAssertEqual(app.buttons["background-coast"].value as? String, "已选择")
        XCTAssertFalse(useCustom.exists)
    }

    func testLegacyDefaultBackgroundMigratesToCoastAndKeepsExplicitPaper() {
        let app = XCUIApplication()
        app.launchArguments = ["-appearance.palette", "cream", "-appearance.background", ""]
        app.launch()
        openHomeEntry("tab-3", app)
        let current = app.staticTexts["currentBackground"]
        revealBackgroundControl(current, in: app)
        XCTAssertEqual(current.label, "海岸公路")

        let paper = app.buttons["background-paper"]
        revealBackgroundControl(paper, in: app)
        paper.tap()
        XCTAssertEqual(paper.value as? String, "已选择")

        app.terminate()
        app.launchArguments = ["-appearance.palette", "cream"]
        app.launch()
        openHomeEntry("tab-3", app)
        revealBackgroundControl(current, in: app)
        XCTAssertEqual(current.label, "纸纹")
    }

    func testSceneBackgroundTilesSelectTheTappedCard() {
        let app = XCUIApplication()
        app.launch()
        openHomeEntry("tab-3", app)
        let current = app.staticTexts["currentBackground"]
        let scenes = ["portrait", "desk", "coast"].map { app.buttons["background-" + $0] }
        revealBackgroundControl(scenes[0], in: app)

        // Every tap must change the selection, including taps beside the photo and on its caption.
        for offset in [CGVector(dx: 0.5, dy: 0.28), CGVector(dx: 0.035, dy: 0.36),
                       CGVector(dx: 0.96, dy: 0.36), CGVector(dx: 0.5, dy: 0.88)] {
            for tile in scenes {
                tile.coordinate(withNormalizedOffset: offset).tap()
                XCTAssertEqual(tile.value as? String, "已选择", "\(tile.label), tap \(offset)")
                XCTAssertEqual(current.label, tile.label)
            }
        }
    }

    func testAllBackgroundOptionsAndDefault() {
        let app = XCUIApplication()
        app.launch()
        openHomeEntry("tab-3", app)
        let current = app.staticTexts["currentBackground"]
        revealBackgroundControl(current, in: app)
        if ProcessInfo.processInfo.environment["V07_EXPECT_FRESH_BACKGROUND"] == "1" {
            XCTAssertEqual(current.label, "海岸公路")
        }
        let options = ["coast": "海岸公路", "portrait": "街头拍摄", "desk": "创作桌面",
                       "paper": "纸纹", "silk": "丝绸", "linen": "亚麻"]
        for id in ["coast", "portrait", "desk", "paper", "silk", "linen"] {
            let tile = app.buttons["background-" + id]
            revealBackgroundControl(tile, in: app)
            XCTAssertEqual(tile.label, options[id])
            tile.tap()
            XCTAssertEqual(tile.value as? String, "已选择")
            XCTAssertEqual(current.label, options[id])
        }
        XCTAssertTrue(app.sliders["backgroundFade"].exists)
        capture("settings-background-options")
        let reset = app.buttons["恢复默认背景"]
        revealBackgroundControl(reset, in: app)
        reset.tap()
        XCTAssertEqual(current.label, "海岸公路")
        app.buttons["tab-0"].tap()
        capture("default-coast-home")
    }

    private func revealBackgroundControl(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<5 where !element.isHittable {
            if element.exists && element.frame.midY < app.frame.midY { app.swipeDown() }
            else { app.swipeUp() }
        }
        XCTAssertTrue(element.isHittable, element.identifier)
    }

    func testChinesePastePreservesSharedContent() throws {
        guard let sample = ProcessInfo.processInfo.environment["V07_PASTE_FIXTURE"] else {
            throw XCTSkip("需要模拟器剪贴板夹具")
        }
        UIPasteboard.general.string = sample
        let app = XCUIApplication()
        app.launch()
        let paste = app.buttons["pasteShare"]
        XCTAssertTrue(paste.waitForExistence(timeout: 8))
        XCTAssertEqual(paste.label, "粘贴")
        XCTAssertTrue(paste.isEnabled)
        paste.tap()
        let field = app.descendants(matching: .any).matching(identifier: "shareInput").firstMatch
        let pasted = NSPredicate { _, _ in field.value as? String == sample }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: pasted, object: nil)], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["提取文案"].isEnabled)
        XCTAssertTrue(app.buttons["下载视频"].isEnabled)
        let clear = app.buttons["clearLinkButton"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertEqual(clear.label, "清除链接")
        XCTAssertTrue(clear.isHittable)
        capture("中文粘贴保留分享原文")
    }

    func testClearLinkVisibleAfterPasteAndClear() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_LINK"] = "douyin"
        app.launch()
        let clear = app.buttons["clearLinkButton"]
        XCTAssertTrue(clear.waitForExistence(timeout: 8))
        XCTAssertEqual(clear.label, "清除链接")
        XCTAssertTrue(clear.isHittable)
        XCTAssertTrue(app.buttons["提取文案"].isEnabled)
        XCTAssertTrue(app.buttons["下载视频"].isEnabled)
        capture("home-clear-link-visible")
        clear.tap()
        XCTAssertFalse(clear.waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["提取文案"].isEnabled)
        XCTAssertFalse(app.buttons["下载视频"].isEnabled)
        capture("home-clear-link-cleared")
    }

    func testKeyboardKeepsOnlyOneNavigationBar() {
        let app = XCUIApplication(); app.launch()
        let field = app.descendants(matching: .any).matching(identifier: "shareInput").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap(); field.typeText("https://v.douyin.com/2DjnuTxID58/")
        XCTAssertEqual(app.tabBars.count, 0)
        XCTAssertEqual(app.buttons.matching(identifier: "tab-0").count, 1)
        capture("17-keyboard-no-duplicate-navigation")
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["tab-0"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["提取文案"].isEnabled)
    }
    func testPatchVersionMatchesHomeAndSettings() {
        let app = XCUIApplication()
        app.launch()
        let homeVersion = app.staticTexts["appVersion"]
        XCTAssertTrue(homeVersion.waitForExistence(timeout: 15))
        let homeLabel = homeVersion.label
        XCTAssertNotNil(homeLabel.range(of: #"^版本 V[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression))
        if let expected = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_EXPECTED_VERSION"] {
            XCTAssertEqual(homeLabel, "版本 V" + expected)
        }

        app.buttons["tab-3"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        let settingsVersion = app.staticTexts["settingsAppVersion"]
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.27))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.78))
        for _ in 0..<6 where !settingsVersion.isHittable {
            lower.press(forDuration: 0.05, thenDragTo: upper)
        }
        XCTAssertTrue(settingsVersion.isHittable)
        XCTAssertEqual(settingsVersion.label, homeLabel)
    }

    func testNavigationAndNoFabricatedResults() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["自媒体助手"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons["pasteShare"].label, "粘贴")
        XCTAssertTrue(app.buttons["下载视频"].exists)
        XCTAssertFalse(app.buttons["下载视频"].isEnabled)
        XCTAssertFalse(app.buttons["提取文案"].isEnabled)
        XCTAssertFalse(app.buttons["tab-1"].exists)
        XCTAssertFalse(app.buttons["tab-2"].exists)
        XCTAssertFalse(app.staticTexts["更多工具"].exists)
        capture("home-deferred-sections-hidden")
        if !app.buttons["打开全文校对"].isHittable { app.swipeUp() }
        XCTAssertTrue(app.buttons["打开全文校对"].exists)
        XCTAssertFalse(app.buttons["打开全文校对"].isEnabled)
        openHomeEntry("tab-3", app)
        XCTAssertTrue(app.switches["renewalNotificationToggle"].exists)
        capture("04-reminder")
    }
    func testReleaseVideoAndHistoryReopen() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "review.mp4"
        app.launch()
        app.buttons["提取文案"].tap()
        XCTAssertTrue(app.buttons["segment-0"].waitForExistence(timeout: 150))
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "VIDEO_SCRIBE_UITEST_MEDIA")
        app.launch()
        let history = app.buttons["tab-records"]
        for _ in 0..<5 where !history.isHittable { app.swipeUp() }
        history.tap()
        let record = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "historyRecord-")).firstMatch
        for _ in 0..<5 where !record.isHittable { app.swipeUp() }
        record.tap()
        XCTAssertTrue(app.buttons["segment-0"].waitForExistence(timeout: 10))
    }
    func testShortOfflineDictationReplay() throws {
        guard ProcessInfo.processInfo.environment["V07_PRIVATE_RECORDING_REPLAY"] == "1" else {
            throw XCTSkip("需要已同意使用的真机朗读夹具")
        }
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "sample.wav"
        app.launch()
        app.buttons["提取文案"].tap()
        let title = app.staticTexts["音频文案"]
        XCTAssertTrue(title.waitForExistence(timeout: 55))
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "segment-"))
        let cleanPrice = rows.matching(NSPredicate(format: "label CONTAINS %@", "29.9元")).firstMatch
        let contextualAmount = rows.matching(NSPredicate(format: "label CONTAINS %@", "内饰清洁88元")).firstMatch
        XCTAssertTrue(cleanPrice.exists)
        XCTAssertFalse(cleanPrice.label.contains("元角"))
        XCTAssertTrue(contextualAmount.exists)
        let length = app.staticTexts["playbackDuration"]
        XCTAssertTrue(length.exists)
        XCTAssertEqual(length.label, "00:33")
    }

    func testRealLocalTranscriptionAndHistory() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "sample.wav"
        app.launch()
        let extract = app.buttons["提取文案"]
        XCTAssertTrue(extract.waitForExistence(timeout: 15))
        guard extract.isEnabled else { XCTFail("本地测试样本未加载"); return }
        extract.tap()
        XCTAssertTrue(app.staticTexts["全文 · 逐段校对"].waitForExistence(timeout: 90))
        XCTAssertTrue(app.buttons["segment-0"].exists)
        XCTAssertTrue(app.staticTexts["transcriptCharacterCount"].exists)
        capture("05-real-transcript")
        app.buttons["tab-0"].tap()
        let historyButton = app.buttons["tab-records"]
        if !historyButton.isHittable { app.swipeUp() }
        historyButton.tap()
        app.buttons["重点"].tap()
        XCTAssertTrue(app.buttons["复制重点"].exists)
        capture("06-real-history")
        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        if !historyButton.isHittable { app.swipeUp() }
        historyButton.tap()
        XCTAssertTrue(app.textFields["搜索标题或文案"].exists)
        XCTAssertTrue(app.buttons["删除历史记录"].firstMatch.exists)
    }
    func testReminderScheduling() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_NOTIFY"] = "1"
        app.launch()
        openHomeEntry("tab-3", app)
        let toggle = app.switches["renewalNotificationToggle"]
        if toggle.value as? String == "1" { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 3) {
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap() }
            else if alert.buttons["允许"].exists { alert.buttons["允许"].tap() }
        }
        XCTAssertTrue(app.staticTexts["提醒已设置，系统通知不保证准时送达。"].waitForExistence(timeout: 10))
        app.switches["renewalNotificationToggle"].coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        capture("reminder-after-disable")
        XCTAssertTrue(app.staticTexts["提醒已关闭。"].waitForExistence(timeout: 5))
    }

    func testAutomaticReminderStopsAndRearmsAfterNewExpiration() {
        let app = XCUIApplication()
        let expiration = Date().addingTimeInterval(47 * 3_600).timeIntervalSince1970
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_EXPIRATION"] = String(expiration)
        app.launch()
        openHomeEntry("tab-3", app)

        let signature = app.staticTexts["renewalSignatureExpiration"]
        XCTAssertTrue(signature.waitForExistence(timeout: 6))
        XCTAssertTrue(signature.label.contains("当前签名有效至"))
        XCTAssertFalse(app.datePickers["renewalManualDate"].exists)
        let toggle = app.switches["renewalNotificationToggle"]
        enableAutomaticReminder(toggle)
        assertRenewalStatus(in: app, startsWith: "已设置 2 档提醒")

        let stop = app.buttons["renewalAcknowledgeSettings"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        assertRenewalStatus(in: app, startsWith: "本轮提醒已停止")
        app.terminate()
        app.launch()
        openHomeEntry("tab-3", app)
        assertRenewalStatus(in: app, startsWith: "本轮提醒已停止")
        XCTAssertEqual(toggle.value as? String, "1")

        app.terminate()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_EXPIRATION"] = String(expiration + 7 * 86_400)
        app.launch()
        openHomeEntry("tab-3", app)
        assertRenewalStatus(in: app, startsWith: "已设置 3 档提醒")
        XCTAssertEqual(toggle.value as? String, "1")
        tapAutomaticRenewalSwitch(toggle)
        XCTAssertEqual(toggle.value as? String, "0")
    }

    func testUrgentRenewalBannerCanStopCurrentCycle() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_EXPIRATION"] = String(Date().addingTimeInterval(20 * 3_600).timeIntervalSince1970)
        app.launch()
        openHomeEntry("tab-3", app)
        let toggle = app.switches["renewalNotificationToggle"]
        enableAutomaticReminder(toggle)
        assertRenewalStatus(in: app, startsWith: "已设置 1 档提醒")
        app.buttons["tab-0"].tap()

        let stop = app.buttons["renewalAcknowledgeBanner"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                                     object: stop)], timeout: 5), .completed)
        openHomeEntry("tab-3", app)
        assertRenewalStatus(in: app, startsWith: "本轮提醒已停止")
        tapAutomaticRenewalSwitch(toggle)
        XCTAssertEqual(toggle.value as? String, "0")
    }

    private func enableAutomaticReminder(_ toggle: XCUIElement) {
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        if toggle.value as? String != "1" {
            tapAutomaticRenewalSwitch(toggle)
        }
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 4) {
            let allow = alert.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "允许"])).firstMatch
            if allow.exists { allow.tap() }
        }
        XCTAssertEqual(toggle.value as? String, "1", "自动续签开关未开启")
    }

    private func tapAutomaticRenewalSwitch(_ toggle: XCUIElement) {
        // SwiftUI exposes the whole labeled row. Tap the middle of the switch at its trailing end.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            .withOffset(CGVector(dx: -30, dy: 0)).tap()
    }

    private func assertRenewalStatus(in app: XCUIApplication, startsWith text: String) {
        let status = app.staticTexts["renewalStatus"]
        let expected = NSPredicate(format: "exists == true AND label BEGINSWITH %@", text)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: expected, object: status)], timeout: 10), .completed)
    }

    func testSystemShareExtension() {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        if #available(iOS 16.4, *) { safari.open(URL(string: "https://example.com")!) } else { safari.activate() }
        if !safari.cells["自媒体助手"].exists {
            let share = safari.buttons["ShareButton"]
            let more = safari.buttons["MoreMenuButton"]
            let toolbar = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                share.isHittable || more.isHittable
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [toolbar], timeout: 15), .completed, safari.debugDescription)
            if !share.isHittable { more.tap() }
            XCTAssertTrue(share.waitForExistence(timeout: 8), safari.debugDescription)
            share.tap()
        }
        let target = safari.cells["自媒体助手"]
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        target.tap()
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in safari.buttons["MoreMenuButton"].isHittable && !safari.cells["自媒体助手"].exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 15), .completed)
        let app = XCUIApplication()
        app.activate()
        let field = app.descendants(matching: .any).matching(identifier: "shareInput").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue((field.value as? String ?? "").contains("example.com"))
        capture("07-received-real-safari-share")
    }
    func testKuaishouLinkToFullTranscript() { checkLiveLink("kuaishou", minimumCharacters: 400) }
    func testDouyinLinkToFullTranscript() { checkLiveLink("douyin", minimumCharacters: 200) }
    func testXiaohongshuLinkToFullTranscript() { checkLiveLink("xhs", minimumCharacters: 100) }
    func testDownloadedVideoSavesToPhotos() {
        checkLiveLink("douyin", minimumCharacters: 200)
        checkCurrentVideoSavedToPhotos()
    }
    func testKuaishouVideoSavesToPhotos() {
        checkLiveLink("kuaishou", minimumCharacters: 400)
        checkCurrentVideoSavedToPhotos()
    }
    func testDirectAlbumDownloadForThreePlatforms() {
        for platform in ["douyin", "xhs", "kuaishou"] {
            let app = XCUIApplication()
            app.launchEnvironment["VIDEO_SCRIBE_UITEST_LINK"] = platform
            app.launch()
            app.buttons["下载视频"].tap()
            let saved = app.staticTexts["视频已保存到相册。"]
            let alert = app.alerts.firstMatch
            let outcome = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in saved.exists || alert.exists }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [outcome], timeout: 100), .completed, platform)
            XCTAssertTrue(saved.exists, platform + (alert.exists ? alert.debugDescription : ""))
            capture(platform + "-direct-download")
            app.terminate()
        }
    }
    private func checkCurrentVideoSavedToPhotos() {
        let app = XCUIApplication()
        app.buttons["tab-0"].tap()
        let save = app.buttons["保存当前视频到相册"]
        if !save.isHittable { app.swipeUp() }
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 3) {
            let allow = alert.buttons.allElementsBoundByIndex.first { button in
                let label = button.label.lowercased()
                return (label.contains("允许") && !label.contains("不允许")) || (label.contains("allow") && !label.contains("don't") && !label.contains("don’t"))
            }
            XCTAssertNotNil(allow)
            allow?.tap()
        }
        XCTAssertTrue(app.staticTexts["视频已保存到相册。"].waitForExistence(timeout: 15))
        capture("08-real-video-saved-to-photos")
    }
    private func checkLiveLink(_ platform: String, minimumCharacters: Int) {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_LINK"] = platform
        app.launch()
        let extract = app.buttons["提取文案"]
        XCTAssertTrue(extract.waitForExistence(timeout: 10))
        guard extract.isEnabled else { XCTFail("测试分享链接没有加载"); return }
        extract.tap()
        let done = app.staticTexts["全文 · 逐段校对"]
        let outcome = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in done.exists || app.alerts.firstMatch.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [outcome], timeout: 180), .completed)
        guard done.exists else { capture(platform + "-failure"); XCTFail("真实链接处理未成功：" + app.alerts.firstMatch.debugDescription); return }
        let count = Int(app.staticTexts["transcriptCharacterCount"].label.filter(\.isNumber)) ?? 0
        XCTAssertGreaterThanOrEqual(count, minimumCharacters)
        capture(platform + "-real-transcript")
    }
    func testReminderActuallyAppearsInBackground() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_NOTIFY"] = "1"
        app.launch()
        openHomeEntry("tab-3", app)
        let toggle = app.switches["renewalNotificationToggle"]
        if toggle.value as? String == "1" { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap() }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 4) {
            let allow = alert.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "允许"])).firstMatch
            if allow.exists { allow.tap() }
        }
        XCTAssertTrue(app.staticTexts["提醒已设置，系统通知不保证准时送达。"].waitForExistence(timeout: 10))
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let notification = springboard.staticTexts["自媒体助手续签提醒"].firstMatch
        XCTAssertTrue(notification.waitForExistence(timeout: 90))
        let attachment = XCTAttachment(screenshot: springboard.screenshot())
        attachment.name = "09-local-reminder-delivered"; attachment.lifetime = .keepAlways; add(attachment)
        app.activate()
        let status = app.staticTexts["续签提醒"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 6))
        let toggleReset = NSPredicate(format: "value == %@", "0")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: toggleReset, object: toggle)],
                                      timeout: 8), .completed)
        capture("renewal-background-delivered-and-switch-reset")
    }

    func testReminderActuallyAppearsInForeground() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_NOTIFY"] = "1"
        app.launch()
        openHomeEntry("tab-3", app)
        let toggle = app.switches["renewalNotificationToggle"]
        if toggle.value as? String == "1" {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 4) {
            let allow = alert.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "允许"])).firstMatch
            if allow.exists { allow.tap() }
        }
        XCTAssertTrue(app.staticTexts["提醒已设置，系统通知不保证准时送达。"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["本次提醒已送达，可以设置下一次。"].waitForExistence(timeout: 90))
        XCTAssertEqual(toggle.value as? String, "0")
        capture("renewal-foreground-delivered-and-switch-reset")
    }

    func testExpiredReminderDoesNotLookEnabled() {
        let app = XCUIApplication()
        app.launchArguments += ["-renewalReminderDate", String(Date().addingTimeInterval(-120).timeIntervalSince1970),
                                "-renewalReminderRequestID", "videoscribe.renewal.expired-fixture"]
        app.launch()
        openHomeEntry("tab-3", app)
        XCTAssertTrue(app.staticTexts["上次提醒时间已过，可以设置下一次。"].waitForExistence(timeout: 6))
        XCTAssertEqual(app.switches["renewalNotificationToggle"].value as? String, "0")
    }

    func testPlaybackTextScrubEditingAndHistoryMedia() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "review.mp4"
        app.launch()
        let extract = app.buttons["提取文案"]
        XCTAssertTrue(extract.waitForExistence(timeout: 10))
        guard extract.isEnabled else { XCTFail("实际视频样本没有加载"); return }
        extract.tap()
        XCTAssertTrue(app.staticTexts["全文 · 逐段校对"].waitForExistence(timeout: 90))
        XCTAssertTrue(app.buttons["复制全文"].isHittable)
        XCTAssertTrue(app.buttons["exportMenu"].isHittable)
        app.buttons["全屏播放"].tap()
        XCTAssertTrue(app.buttons["完成"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        let row = app.buttons["segment-1"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in row.value as? String == "当前片段" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        let playTime = app.staticTexts["playbackTime"]
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in playTime.label != "00:00" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        if app.buttons["暂停"].exists { app.buttons["暂停"].tap() }
        capture("10-text-tap-seeks-video")
        app.sliders["playbackSlider"].adjust(toNormalizedSliderPosition: 0)
        let first = app.buttons["segment-0"]
        let rewound = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in playTime.label == "00:00" && first.value as? String == "当前片段" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rewound], timeout: 5), .completed)
        capture("11-video-scrub-selects-text")
        app.buttons["edit-segment-0"].tap()
        let editor = app.descendants(matching: .any).matching(identifier: "segmentEditor").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        capture("18-inline-editor-no-sheet")
        editor.tap(); editor.typeText("校对联动测试")
        XCTAssertFalse(app.sliders["playbackSlider"].exists)
        XCTAssertFalse(app.navigationBars["编辑片段"].exists)
        app.buttons["edit-segment-0"].tap()
        XCTAssertTrue(first.label.contains("校对联动测试"))
        app.buttons["exportMenu"].tap()
        XCTAssertTrue(app.buttons["导出带时间字幕"].isEnabled)
        app.tap()
        capture("12-segment-edit-keeps-timeline")
        app.buttons["tab-0"].tap(); capture("14-upgraded-home")
        app.buttons["tab-records"].tap(); capture("15-upgraded-highlights-history")
        openHomeEntry("tab-3", app); capture("16-upgraded-share-renewal")
        app.terminate(); app.launchEnvironment = [:]; app.launch()
        app.buttons["tab-records"].tap()
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "historyRecord-")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5)); saved.tap()
        XCTAssertTrue(app.sliders["playbackSlider"].waitForExistence(timeout: 10))
        capture("13-history-restores-video-and-timeline")
    }

    func testV07DraftSurvivesTerminationAndSegmentRetryCanBeDeclined() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"] = "sample.wav"
        app.launch()
        let extract = app.buttons["提取文案"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in extract.exists && extract.isEnabled }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        extract.tap()
        let edit = app.buttons["edit-segment-0"]
        XCTAssertTrue(edit.waitForExistence(timeout: 90))
        edit.tap()
        let editor = app.descendants(matching: .any).matching(identifier: "segmentEditor").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let marker = "draft" + String(UUID().uuidString.prefix(8)).lowercased()
        editor.tap()
        editor.typeText(marker)
        XCTAssertTrue((editor.value as? String)?.contains(marker) == true)
        app.terminate()
        app.launchEnvironment = [:]
        app.launch()
        app.buttons["tab-records"].tap()
        let search = app.textFields["搜索标题或文案"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText(marker)
        let record = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "historyRecord-")).firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        record.tap()
        let first = app.buttons["segment-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains(marker))
        XCTAssertTrue(app.staticTexts["reviewDraftStatus"].exists)
        capture("draft-reopened-after-termination")

        app.buttons["重试此片段"].tap()
        let decline = app.buttons["discardSegmentRetry"]
        XCTAssertTrue(decline.waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["adoptSegmentRetry"].isEnabled)
        capture("segment-retry-candidate")
        decline.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains(marker))
        app.buttons["保存文稿"].tap()
        XCTAssertFalse(app.staticTexts["reviewDraftStatus"].exists)
    }

    func testTeleprompterFullScreenDisplaysAndScrollsMultiParagraphScript() {
        let app = XCUIApplication()
        let sampleScript = """
        先把重点说在前面：就是为什么要中控台
        因为中控台里面运行的速度一定大于你在你的 codedes 的运行的速度
        为什么呢？因为当你在中控台开启多线程并行执行的时候，所有的推理、检索和打包流程都会走同一套缓存好的通道，不用来回切窗口。
        而且今天这套实测稿件专门用来验证全屏提词器：多段落自动换行、无省略号截断、按 1.6x 速度平滑滚动，以及暂停后继续不会发生进度瞬移跳飞。
        最后这一段确认末尾句子能够顺畅滚到阅读引导线下方停住，并且点击重播和退出都能正常响应。
        """
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_TAB"] = "teleprompter-runner"
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_TELEPROMPTER_SCRIPT"] = sampleScript
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_TELEPROMPTER_SPEED"] = "1.6"
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_TELEPROMPTER_FONT"] = "30"
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_TELEPROMPTER_COUNTDOWN"] = "0"
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_TELEPROMPTER_THEME"] = "dark"
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_TELEPROMPTER_MIRROR"] = "0"
        app.launch()

        let exitButton = app.buttons["teleprompterExitButton"]
        XCTAssertTrue(exitButton.waitForExistence(timeout: 8))

        let scriptContent = app.descendants(matching: .any)["teleprompterScriptContent"]
        XCTAssertTrue(scriptContent.waitForExistence(timeout: 5))

        let lines = scriptContent.staticTexts.allElementsBoundByIndex
        XCTAssertGreaterThanOrEqual(lines.count, 5, "Expected all 5 paragraphs rendered individually")
        let totalSpan = lines.last!.frame.maxY - lines.first!.frame.minY
        XCTAssertGreaterThan(totalSpan, 400, "Multi-paragraph 30pt script must wrap across full vertical height instead of truncating to 1 line")
        XCTAssertTrue(lines.contains(where: { $0.label.contains("先把重点说在前面：就是为什么要中控台") }))
        XCTAssertTrue(lines.contains(where: { $0.label.contains("为什么呢？因为当你在中控台开启多线程并行执行的时候") }))
        XCTAssertTrue(lines.contains(where: { $0.label.contains("最后这一段确认末尾句子能够顺畅滚到阅读引导线下方停住") }))

        let firstLine = lines[0]
        let initialY = firstLine.frame.minY
        Thread.sleep(forTimeInterval: 1.5)
        let scrolledY = firstLine.frame.minY
        XCTAssertLessThan(scrolledY, initialY - 20, "Script must auto-scroll upward smoothly")

        let badge = app.staticTexts["teleprompterSpeedBadge"]
        XCTAssertTrue(badge.exists)
        XCTAssertEqual(badge.label, "1.6x · 30pt")

        // Verify pause -> wait -> tap resume does NOT jump via stale TimelineView context.date
        app.buttons["teleprompterPlayPauseButton"].tap()
        XCTAssertEqual(badge.label, "已暂停 · 1.6x")
        let pausedY = firstLine.frame.minY
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(firstLine.frame.minY, pausedY, accuracy: 2.0)

        app.buttons["teleprompterPlayPauseButton"].tap()
        XCTAssertEqual(badge.label, "1.6x · 30pt")
        Thread.sleep(forTimeInterval: 0.4)
        let resumedY = firstLine.frame.minY
        XCTAssertGreaterThan(pausedY - resumedY, 5, "Resumed scrolling should continue advancing")
        XCTAssertLessThan(pausedY - resumedY, 90, "Resuming after pause must not leap ahead by paused duration")

        // Verify speed adjustment, reset, and exit
        app.buttons["teleprompterSlowButton"].tap()
        XCTAssertEqual(badge.label, "1.4x · 30pt")
        app.buttons["teleprompterFastButton"].tap()
        XCTAssertEqual(badge.label, "1.6x · 30pt")

        app.buttons["teleprompterResetButton"].tap()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertGreaterThan(firstLine.frame.minY, scrolledY, "Reset should return near top")

        exitButton.tap()
        XCTAssertTrue(app.buttons["launchTeleprompter"].waitForExistence(timeout: 5))
    }

    private func appWithDeferredWorkspaces() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_WORKSPACES"] = "1"
        return app
    }

    private func submitAccountQuery(_ app: XCUIApplication) {
        let keyboardAction = app.buttons["查询账号"]
        if keyboardAction.isHittable { keyboardAction.tap() }
        else { app.buttons["查看账号数据"].tap() }
    }
    private func openHomeEntry(_ id: String, _ app: XCUIApplication) {
        app.buttons["tab-0"].tap()
        let entry = app.buttons[id]
        for _ in 0..<5 where !entry.isHittable { if id == "tab-3" { app.swipeDown() } else { app.swipeUp() } }
        XCTAssertTrue(entry.isHittable, id)
        if entry.isHittable { entry.tap() }
    }
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIApplication().screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
