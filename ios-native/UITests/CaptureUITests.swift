import XCTest

final class CaptureUITests: XCTestCase {
    private func reveal(_ element: XCUIElement, app: XCUIApplication) {
        for _ in 0..<5 where !element.isHittable { app.swipeUp() }
    }
    private func openArchive(_ title: String, app: XCUIApplication) {
        app.buttons["tab-records"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@",title)).firstMatch
        reveal(row,app:app)
        XCTAssertTrue(row.exists, app.debugDescription)
        row.tap()
    }
    func testDeniedMicrophoneHasActionableError() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["tool-record"].tap()
        app.buttons["record-start"].tap()
        let note = app.staticTexts["record-status"]
        XCTAssertTrue(note.waitForExistence(timeout:10))
        XCTAssertTrue(note.label.contains("麦克风权限"), note.label)
        XCTAssertTrue(app.buttons["record-start"].isEnabled)
        XCTAssertFalse(app.buttons["record-finish"].exists)
    }
    func testRecordSaveAndReopen() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["tool-record"].tap()
        app.buttons["record-start"].tap()
        let done = app.buttons["record-finish"]
        XCTAssertTrue(done.waitForExistence(timeout:12),app.debugDescription)
        guard done.exists else { return }
        // The simulator's hardware input may be silence. This checks lifecycle, not CER.
        let stop = app.buttons["结束，仅保存录音"]
        XCTAssertTrue(stop.waitForExistence(timeout:3))
        stop.tap()
        XCTAssertTrue(app.buttons["回听录音"].waitForExistence(timeout:6),app.debugDescription)
        app.buttons["回听录音"].tap()
        app.buttons["关闭工具"].tap()
        app.terminate(); app.launch()
        openArchive("现场录音",app:app)
        XCTAssertTrue(app.buttons["用原录音重新转写"].waitForExistence(timeout:5))
    }

    func testRecordDeletionSingleBatchAndAllSurviveRelaunch() {
        let app = XCUIApplication()
        app.launch()
        let recordsTab = app.buttons["tab-records"]
        for _ in 0..<4 {
            app.buttons["tool-record"].tap()
            app.buttons["record-start"].tap()
            let stop = app.buttons["结束，仅保存录音"]
            XCTAssertTrue(stop.waitForExistence(timeout: 10))
            guard stop.exists else { return }
            stop.tap()
            XCTAssertTrue(app.buttons["回听录音"].waitForExistence(timeout: 10))
            app.buttons["关闭工具"].tap()
        }
        recordsTab.tap()
        let singleDelete = app.buttons.matching(NSPredicate(format: "label == %@", "删除现场录音")).firstMatch
        XCTAssertTrue(singleDelete.waitForExistence(timeout: 5), "现场录音缺少单条删除按钮")
        guard singleDelete.exists else { return }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "toolHistoryRecord-", "现场录音"))
        XCTAssertEqual(rows.count, 4)
        singleDelete.tap()
        app.alerts.buttons["取消"].tap()
        XCTAssertEqual(rows.count, 4)
        singleDelete.tap()
        app.alerts.buttons["确认删除"].tap()
        XCTAssertEqual(rows.count, 3)

        app.buttons["选择记录"].tap()
        let selectedRows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "selectToolRecord-", "现场录音"))
        XCTAssertEqual(selectedRows.count, 3)
        selectedRows.element(boundBy: 0).tap()
        selectedRows.element(boundBy: 1).tap()
        app.buttons["删除所选（2）"].tap()
        app.alerts.buttons["确认删除"].tap()
        XCTAssertEqual(rows.count, 1)

        app.terminate()
        app.launch()
        recordsTab.tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 1)
        app.buttons["全部删除"].tap()
        app.alerts.buttons["确认删除"].tap()
        XCTAssertTrue(app.staticTexts["暂无记录"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        recordsTab.tap()
        XCTAssertTrue(app.staticTexts["暂无记录"].waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 0)
    }

    func testMixedRecordDeletionRespectsSearch() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["tab-records"].tap()
        let field = app.textFields["搜索标题或文案"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("MENUQA")
        XCTAssertFalse(app.buttons["全部删除"].exists)
        app.buttons["选择记录"].tap()
        app.buttons["全选当前结果"].tap()
        app.buttons["删除所选（2）"].tap()
        XCTAssertTrue(app.alerts["删除 2 条记录？"].waitForExistence(timeout: 5))
        app.alerts.buttons["确认删除"].tap()
        XCTAssertTrue(app.staticTexts["没有找到匹配的记录。"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        app.buttons["tab-records"].tap()
        let tools = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "toolHistoryRecord-"))
        let transcripts = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "historyRecord-"))
        XCTAssertTrue(tools.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(transcripts.firstMatch.exists)
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(transcripts.count, 1)
        XCTAssertTrue(tools.firstMatch.label.contains("保留录音"))
        XCTAssertTrue(transcripts.firstMatch.label.contains("保留文稿"))
    }

    func testBackgroundRecordingKeepsPlayableOriginal() {
        let app = XCUIApplication()
        app.launch(); app.buttons["tool-record"].tap()
        app.buttons["record-start"].tap()
        let finish = app.buttons["record-finish"]
        XCTAssertTrue(finish.waitForExistence(timeout:12))
        guard finish.exists else { return }
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(finish.waitForExistence(timeout:12))
        let stop = app.buttons["结束，仅保存录音"]
        XCTAssertTrue(stop.waitForExistence(timeout:5))
        stop.tap()
        XCTAssertTrue(app.buttons["回听录音"].waitForExistence(timeout:12))
        XCTAssertFalse(finish.exists)
        XCTAssertTrue(app.staticTexts["record-status"].label.contains("已保存"))
    }

    func testCurrentFrameProtectsCorrectionsAndReopens() {
        let app = XCUIApplication()
        app.launchEnvironment["VIDEO_SCRIBE_UITEST_MEDIA"]="review.mp4"
        app.launch()
        let frame = app.buttons["识别视频画面文字"]
        reveal(frame,app:app)
        XCTAssertTrue(frame.isHittable,app.debugDescription)
        frame.tap()
        let editor = app.textViews["校对识别文字"]
        XCTAssertTrue(editor.waitForExistence(timeout:55),app.debugDescription)
        guard editor.exists else { return }
        XCTAssertTrue((editor.value as? String)?.contains("新媒体助手") == true)
        editor.tap(); editor.typeText(" 927")
        XCTAssertTrue((editor.value as? String)?.contains("927") == true)
        let keyboardDone = app.buttons["完成编辑"]
        XCTAssertTrue(keyboardDone.exists)
        if keyboardDone.exists { keyboardDone.tap() }
        let reload = app.buttons["重新读取当前帧"]
        if !reload.isHittable { app.swipeDown() }
        reload.tap()
        let keep = app.alerts.buttons["保留校对"]
        XCTAssertTrue(keep.waitForExistence(timeout:8))
        guard keep.exists else { return }
        keep.tap()
        XCTAssertTrue((editor.value as? String)?.contains("927") == true)
        let save = app.buttons["保存到记录"]
        reveal(save,app:app); save.tap()
        XCTAssertTrue(app.staticTexts["已保存到记录。"].waitForExistence(timeout:8))
        app.buttons["关闭工具"].tap(); app.terminate(); app.launch()
        openArchive("视频帧识字",app:app)
        let saved = app.textViews["校对已保存文字"]
        XCTAssertTrue(saved.waitForExistence(timeout:15))
        XCTAssertTrue((saved.value as? String)?.contains("927") == true)
    }

    func testInterruptedRecordingRecoversAndTranscribes() {
        let app = XCUIApplication()
        app.launch(); app.buttons["tool-record"].tap()
        let unreadable = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "录音文件未写完整")).firstMatch
        reveal(unreadable, app: app)
        XCTAssertTrue(unreadable.exists, app.debugDescription)
        let restore = app.buttons["恢复到记录"].firstMatch
        if !restore.isHittable { app.swipeDown() }
        reveal(restore,app:app)
        XCTAssertTrue(restore.exists)
        restore.tap()
        let transcribe = app.buttons["转写这段录音"]
        if !transcribe.isHittable { app.swipeDown() }
        transcribe.tap()
        XCTAssertTrue(app.staticTexts["全文 · 逐段校对"].waitForExistence(timeout:100), app.debugDescription)
        XCTAssertTrue(app.buttons["segment-0"].exists)
        app.terminate(); app.launch()
        openArchive("现场录音",app:app)
        XCTAssertTrue(app.buttons["用原录音重新转写"].waitForExistence(timeout:5))
    }

    func testPhotoPickerRecognizeArchiveAndReopen() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["tool-ocr"].tap()
        app.buttons["从相册选择图片"].tap()
        // A fresh simulator also contains Apple's sample photos. The staged
        // screenshot is the first asset in the system picker, below its privacy banner.
        let asset = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(asset.waitForExistence(timeout: 12), app.debugDescription)
        guard asset.exists else { return }
        asset.tap()
        let editor = app.textViews["校对识别文字"]
        XCTAssertTrue(editor.waitForExistence(timeout:55),app.debugDescription)
        guard editor.exists else { return }
        XCTAssertTrue((editor.value as? String)?.contains("新媒体助手") == true)
        let save = app.buttons["保存到记录"]
        reveal(save,app:app); save.tap()
        XCTAssertTrue(app.staticTexts["已保存到记录。"].waitForExistence(timeout:8))
        app.buttons["关闭工具"].tap(); app.terminate(); app.launch()
        openArchive("图片识字",app:app)
        let restored = app.textViews["校对已保存文字"]
        XCTAssertTrue(restored.waitForExistence(timeout:10))
        XCTAssertTrue((restored.value as? String)?.contains("新媒体助手") == true)
    }
    func testArchivedOCRCorrectionSurvivesExitAndRestart() {
        let app = XCUIApplication()
        app.launch()
        openArchive("校对恢复验收", app: app)
        let editor = app.textViews["校对已保存文字"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText(" ZK042")
        XCTAssertTrue((editor.value as? String)?.contains("ZK042") == true)
        if app.buttons["完成编辑"].exists { app.buttons["完成编辑"].tap() }
        app.navigationBars["识字记录"].buttons.firstMatch.tap()

        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "校对恢复验收")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertTrue((editor.value as? String)?.contains("ZK042") == true, "退出后未保存的校对稿丢失")

        app.terminate()
        app.launch()
        openArchive("校对恢复验收", app: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertTrue((editor.value as? String)?.contains("ZK042") == true, "重开应用后校对稿丢失")
    }

    func testOCRWriteFailureKeepsEditorUntilExplicitDiscard() {
        let app = XCUIApplication()
        app.launch()
        openArchive("校对写入失败验收", app: app)
        let editor = app.textViews["校对已保存文字"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        editor.typeText(" BLOCKEDWRITE")
        if app.buttons["完成编辑"].exists { app.buttons["完成编辑"].tap() }
        let status = app.staticTexts["ocrRecordStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("校对暂未写入"))
        XCTAssertFalse(app.buttons["tab-0"].isEnabled)
        app.navigationBars["识字记录"].buttons["返回"].tap()
        XCTAssertTrue(app.alerts["校对尚未写入"].waitForExistence(timeout: 6))
        app.alerts.buttons["保留校对"].tap()
        XCTAssertTrue((editor.value as? String)?.contains("BLOCKEDWRITE") == true)
        app.navigationBars["识字记录"].buttons["返回"].tap()
        app.alerts.buttons["放弃并返回"].tap()
        XCTAssertTrue(app.buttons["tab-0"].isEnabled)
    }

    func testNewOCRDraftRemainsInRecordsWithoutPressingSave() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["tool-ocr"].tap()
        app.buttons["从相册选择图片"].tap()
        let asset = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(asset.waitForExistence(timeout: 15))
        guard asset.exists else { return }
        asset.tap()
        let editor = app.textViews["校对识别文字"]
        XCTAssertTrue(editor.waitForExistence(timeout: 40))
        guard editor.exists else { return }
        XCTAssertTrue((editor.value as? String)?.contains("自媒体助手") == true)
        editor.tap()
        editor.typeText(" NEWOCR47")
        if app.buttons["完成编辑"].exists { app.buttons["完成编辑"].tap() }
        XCTAssertTrue(app.staticTexts["校对草稿已保存，可在「记录」继续。"].waitForExistence(timeout: 5))
        app.buttons["关闭工具"].tap()
        app.terminate()
        app.launch()
        openArchive("图片识字", app: app)
        let recovered = app.textViews["校对已保存文字"]
        XCTAssertTrue(recovered.waitForExistence(timeout: 8))
        XCTAssertTrue((recovered.value as? String)?.contains("NEWOCR47") == true)
        let status = app.staticTexts["ocrRecordStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 6))
        XCTAssertEqual(status.label, "已恢复未提交的校对草稿。")
    }

    func testA0ShareQueueBypassesBadHeadAndImportsTextAndMovieOnce() {
        let app = XCUIApplication()
        app.launch()
        let input = app.descendants(matching: .any).matching(identifier: "shareInput").firstMatch
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "SHARE-QUEUE-OK"), object: input)
        XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 15), .completed)
        XCTAssertTrue(app.staticTexts["skippedShares"].exists)
        let next = app.buttons["receiveNextShare"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        next.tap()
        let media = app.buttons["分享原文件"]
        reveal(media, app: app)
        XCTAssertTrue(media.exists)
        XCTAssertFalse(next.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        XCTAssertFalse((input.value as? String)?.contains("SHARE-QUEUE-OK") == true)
        XCTAssertFalse(next.exists)
        XCTAssertTrue(app.staticTexts["skippedShares"].exists)
    }

    func testBackupRestoresSyntheticZipOnCleanInstall() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["tab-records"].tap()
        XCTAssertTrue(app.staticTexts["暂无记录"].waitForExistence(timeout: 5))
        app.buttons["tab-0"].tap()
        app.buttons["tab-3"].tap()
        let entry = app.buttons["导出数据与备份"]
        reveal(entry, app: app)
        XCTAssertTrue(entry.isHittable)
        entry.tap()
        let importer = app.buttons["backup-import"]
        XCTAssertTrue(importer.waitForExistence(timeout: 10))
        importer.tap()
        chooseBackupFile(in: app)
        let preview = app.staticTexts["backup-preview"]
        reveal(preview, app: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 20))
        XCTAssertTrue(preview.label.contains("核对"))
        let confirmation = app.buttons["backup-confirm"]
        if !confirmation.isHittable { app.swipeDown() }
        XCTAssertTrue(confirmation.isHittable && confirmation.isEnabled)
        confirmation.tap()
        let apply = app.buttons["backup-apply"].firstMatch
        XCTAssertTrue(apply.waitForExistence(timeout: 6))
        apply.tap()
        let result = app.staticTexts["backup-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 30))
        XCTAssertEqual(result.label, "恢复完成。")

        let create = app.buttons["backup-create"]
        if !create.isHittable { app.swipeDown() }
        XCTAssertTrue(create.isHittable)
        create.tap()
        XCTAssertTrue(app.buttons["backup-export"].waitForExistence(timeout: 30), result.label)
        app.terminate()
        app.launch()
        app.buttons["tab-records"].tap()
        let toolRows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "toolHistoryRecord-"))
        let transcript = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "historyRecord-")).firstMatch
        XCTAssertTrue(toolRows.firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(transcript.exists)
        let reviewableOCR = toolRows.matching(NSPredicate(format: "label BEGINSWITH %@", "备份验收识字")).firstMatch
        XCTAssertTrue(reviewableOCR.exists)
        reviewableOCR.tap()
        let draftStatus = app.staticTexts["ocrRecordStatus"]
        XCTAssertTrue(draftStatus.waitForExistence(timeout: 10))
        XCTAssertEqual(draftStatus.label, "已恢复未提交的校对草稿。")
        let editor = app.textViews["校对已保存文字"]
        XCTAssertTrue((editor.value as? String)?.contains("来自备份的未保存校对") == true)
        app.navigationBars["识字记录"].buttons.firstMatch.tap()
        let recording = toolRows.matching(NSPredicate(format: "label BEGINSWITH %@", "备份验收现场录音")).firstMatch
        reveal(recording, app: app)
        XCTAssertTrue(recording.exists)
        recording.tap()
        XCTAssertTrue(app.buttons["用原录音重新转写"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["原文件无法读取。"].exists)
    }

    private func chooseBackupFile(in app: XCUIApplication) {
        func named(_ names: [String]) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", names)).firstMatch
        }
        let fixture = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "RestoreFixture")).firstMatch
        if !fixture.waitForExistence(timeout: 3) {
            let browse = named(["Browse", "浏览"])
            if browse.isHittable { browse.tap() }
            else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.715, dy: 0.943)).tap() }
            if !fixture.waitForExistence(timeout: 3) {
                let local = named(["On My iPhone", "我的 iPhone", "我的iPhone", "在我的 iPhone 上"])
                if local.waitForExistence(timeout: 5) && local.isHittable { local.tap() }
                let folder = named(["自媒体助手", "VideoScribe"])
                if !fixture.exists && folder.waitForExistence(timeout: 4) && folder.isHittable { folder.tap() }
            }
        }
        XCTAssertTrue(fixture.waitForExistence(timeout: 10), app.debugDescription)
        guard fixture.exists else { return }
        fixture.tap()
        let open = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开"])).firstMatch
        if open.isHittable { open.tap() }
    }

    func testZCorruptOCRRecordDoesNotDisplayPreviouslyOpenedText() {
        let app = XCUIApplication()
        app.launch()
        openArchive("图片识字", app: app)
        XCTAssertTrue(app.textViews["校对已保存文字"].waitForExistence(timeout:10))
        app.navigationBars["识字记录"].buttons.firstMatch.tap()
        let bad = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "损坏识字验收样本")).firstMatch
        reveal(bad,app:app)
        XCTAssertTrue(bad.exists)
        bad.tap()
        let failure = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "记录无法读取。")).firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout:6))
        XCTAssertFalse(app.textViews["校对已保存文字"].exists)
    }

}
