import CoreGraphics
import Foundation
import ImageIO
import KondoCore
import Testing
import UniformTypeIdentifiers

// MARK: - Helpers

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("kondo-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private struct MockDecisionEngine: DecisionEngine {
    let handler: @Sendable (String, [String: SystemOneQuestion], [String]) -> SystemOneResponse

    func decide(
        state: String,
        questions: [String: SystemOneQuestion],
        images: [String]
    ) async throws -> SystemOneResponse {
        handler(state, questions, images)
    }
}

private func createSamplePDF(at url: URL) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 300, height: 200)
    guard let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    ctx.beginPDFPage(nil)
    ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1))
    ctx.fill(mediaBox)
    ctx.endPDFPage()
    ctx.closePDF()
}

private func createSampleJPEGWithEXIF(at url: URL) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: 64,
        height: 48,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw CocoaError(.fileWriteUnknown)
    }
    ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
    guard let cgImage = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let props: [CFString: Any] = [
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFMake: "Apple",
            kCGImagePropertyTIFFModel: "iPhone 16 Pro",
        ],
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2026:03:15 10:20:30",
        ],
    ]
    CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw CocoaError(.fileWriteUnknown)
    }
}

// MARK: - Config Tests

@Test func configDefaultsAndJSONRoundTrip() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let configURL = dir.appendingPathComponent("config.json")
    let store = ConfigStore(fileURL: configURL)

    var cfg = store.load()
    #expect(cfg.mode == .tags)
    #expect(cfg.onboardingCompleted == false)
    #expect(cfg.showMenuBarIcon == true)
    #expect(cfg.uploadHelperEnabled == true)
    #expect(cfg.categories.count == 16)

    cfg.mode = .both
    cfg.showMenuBarIcon = false
    cfg.uploadHelperEnabled = false
    cfg.onboardingCompleted = true
    cfg.tagThreshold = 0.62
    try store.save(cfg)

    let reloaded = store.load()
    #expect(reloaded == cfg)
    #expect(reloaded.mode == .both)
    #expect(reloaded.onboardingCompleted == true)
}

@Test func uploadFilteringRequiresBothPreferences() {
    #expect(KondoConfig().uploadFilteringEnabled)
    #expect(!KondoConfig(uploadHelperEnabled: false).uploadFilteringEnabled)
    #expect(!KondoConfig(autoFilterOpenPanel: false).uploadFilteringEnabled)
}

@Test func setupRequiresTextModelAndDefersVisionAdapter() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let manager = ModelManager(modelsDirectory: dir)
    #expect(!manager.isModelReady())
    #expect(!manager.isVisionReady())

    let url = dir.appendingPathComponent(ModelSpec.modelFile.fileName)
    try Data("incomplete".utf8).write(to: url)
    #expect(!manager.isModelReady())
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(ModelSpec.modelFile.expectedBytes))
    try handle.close()

    #expect(manager.isModelReady())
    #expect(!manager.isVisionReady())
    let embeddingURL = dir.appendingPathComponent(ModelSpec.embeddingFile.fileName)
    try Data("incomplete".utf8).write(to: embeddingURL)
    let embeddingHandle = try FileHandle(forWritingTo: embeddingURL)
    try embeddingHandle.truncate(atOffset: UInt64(ModelSpec.embeddingFile.expectedBytes))
    try embeddingHandle.close()
    try await manager.downloadModels { progress in
        #expect(progress.totalBytes == ModelSpec.modelFile.expectedBytes + ModelSpec.embeddingFile.expectedBytes)
    }

    let visionURL = dir.appendingPathComponent(ModelSpec.mmprojFile.fileName)
    try Data("incomplete".utf8).write(to: visionURL)
    let visionHandle = try FileHandle(forWritingTo: visionURL)
    try visionHandle.truncate(atOffset: UInt64(ModelSpec.mmprojFile.expectedBytes))
    try visionHandle.close()
    #expect(manager.isVisionReady())
    try await manager.downloadVisionModel { progress in
        #expect(progress.totalBytes == ModelSpec.mmprojFile.expectedBytes)
    }
}

// MARK: - Finder Tags & Smart Folders Tests

@Test func finderTagsApplyMergeAndRestore() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileURL = dir.appendingPathComponent("resume.pdf")
    try Data("hello".utf8).write(to: fileURL)

    try FinderTags.applyTags(["Work"], to: fileURL, colors: ["Work": .green], merge: false)
    let before = FinderTags.readRawEntries(at: fileURL)
    #expect(before == ["Work\n2"])

    try FinderTags.applyTags(
        ["Resumes", "Sensitive"],
        to: fileURL,
        colors: ["Resumes": .blue, "Sensitive": .red],
        merge: true
    )
    let names = FinderTags.readTagNames(at: fileURL)
    #expect(names == ["Work", "Resumes", "Sensitive"])
    let raw = FinderTags.readRawEntries(at: fileURL)
    #expect(raw.contains("Resumes\n4"))
    #expect(raw.contains("Sensitive\n6"))

    try FinderTags.restoreRawEntries(before, to: fileURL)
    #expect(FinderTags.readRawEntries(at: fileURL) == ["Work\n2"])
}

@Test func smartFoldersSavedSearchCreation() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let scope = dir.appendingPathComponent("Downloads", isDirectory: true)
    let dest = dir.appendingPathComponent("SmartFolders", isDirectory: true)
    let created = try FinderTags.createSmartFolders(for: ["Resumes", "Receipts & Bills"], scopeURL: scope, destinationURL: dest)
    #expect(created.count == 2)

    let data = try Data(contentsOf: try #require(created.first))
    let plist = try #require(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
    let rawQuery = try #require(plist["RawQuery"] as? String)
    #expect(rawQuery.contains("Resumes"))
}

// MARK: - FileExtractor Tests

@Test func fileExtractorHandlesPDFImagePlistProvisionAndText() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1. PDF
    let pdfURL = dir.appendingPathComponent("blank.pdf")
    try createSamplePDF(at: pdfURL)
    let pdfEvidence = FileExtractor.extract(from: pdfURL)
    #expect(pdfEvidence.mimeType == "application/pdf")
    #expect(pdfEvidence.notes.contains("PDF pages: 1"))
    #expect(pdfEvidence.imageDataURL?.hasPrefix("data:image/jpeg;base64,") == true)

    // 2. JPEG with EXIF
    let jpgURL = dir.appendingPathComponent("IMG_4821.jpg")
    try createSampleJPEGWithEXIF(at: jpgURL)
    let jpgEvidence = FileExtractor.extract(from: jpgURL)
    #expect(jpgEvidence.mimeType == "image/jpeg")
    #expect(jpgEvidence.exifSummary["camera_model"] == "iPhone 16 Pro")
    #expect(jpgEvidence.exifSummary["date_taken"] == "2026:03:15 10:20:30")
    #expect(jpgEvidence.imageDataURL?.hasPrefix("data:image/jpeg;base64,") == true)

    // 3. Binary & XML Plist
    let plistURL = dir.appendingPathComponent("client_config.plist")
    let plistDict: [String: Any] = ["CLIENT_ID": "abc-123", "BUNDLE_ID": "com.kondo.app"]
    let binData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .binary, options: 0)
    try binData.write(to: plistURL)
    let plistEvidence = FileExtractor.extract(from: plistURL)
    #expect(plistEvidence.mimeType == "application/x-bplist")
    #expect(plistEvidence.textPreview.contains("CLIENT_ID: abc-123"))

    // 4. CMS Provisioning Profile
    let provURL = dir.appendingPathComponent("Doe.provisionprofile")
    let xmlPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>AppIDName</key><string>Kondo Dev</string></dict></plist>
    """
    var cmsData = Data([0x30, 0x82, 0x01, 0x00])
    cmsData.append(Data(xmlPlist.utf8))
    cmsData.append(Data([0x00, 0x01, 0x02]))
    try cmsData.write(to: provURL)
    let provEvidence = FileExtractor.extract(from: provURL)
    #expect(provEvidence.textPreview.contains("AppIDName: Kondo Dev"))

    // 5. ICS & Markdown
    let icsURL = dir.appendingPathComponent("flight.ics")
    try Data("BEGIN:VCALENDAR\nSUMMARY:Flight SFO to NYC\nEND:VCALENDAR".utf8).write(to: icsURL)
    let icsEvidence = FileExtractor.extract(from: icsURL)
    #expect(icsEvidence.textPreview.contains("Flight SFO to NYC"))

    let mdURL = dir.appendingPathComponent("SKILL.md")
    try Data("# Write Swift\nModern Swift 6.2 guidance".utf8).write(to: mdURL)
    let mdEvidence = FileExtractor.extract(from: mdURL)
    #expect(mdEvidence.textPreview.contains("Modern Swift 6.2 guidance"))
}

// MARK: - Ledger Tests

@Test func ledgerBaselineRecordAndUndo() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let dbURL = dir.appendingPathComponent("kondo.db")
    let ledger = try Ledger(databaseURL: dbURL)

    #expect(try await ledger.isBaselineInitialized() == false)

    let existingFile = dir.appendingPathComponent("old.txt")
    try Data("old".utf8).write(to: existingFile)
    try await ledger.baselineFiles([existingFile])
    #expect(try await ledger.isBaselineInitialized() == true)
    #expect(try await ledger.isFileSeen(url: existingFile) == true)

    // Apply move + tag and undo it
    let srcFile = dir.appendingPathComponent("invoice.pdf")
    let destDir = dir.appendingPathComponent("Receipts & Bills", isDirectory: true)
    let destFile = destDir.appendingPathComponent("invoice.pdf")
    try Data("receipt".utf8).write(to: srcFile)
    try FinderTags.applyTags(["OriginalTag"], to: srcFile, colors: ["OriginalTag": .yellow], merge: false)
    let prevRaw = FinderTags.readRawEntries(at: srcFile)

    try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: srcFile, to: destFile)
    try FinderTags.applyTags(["Receipts & Bills"], to: destFile, colors: ["Receipts & Bills": .green], merge: true)

    _ = try await ledger.recordOperation(
        sourcePath: srcFile.path,
        destPath: destFile.path,
        mode: "both",
        categoryId: "receipts",
        appliedTags: ["Receipts & Bills"],
        previousRawTags: prevRaw,
        confidence: 0.91,
        source: "d1-2B"
    )

    let undone = try await ledger.undoLast(count: 1)
    #expect(undone.count == 1)
    #expect(undone.first?.status == "undone")
    #expect(FileManager.default.fileExists(atPath: srcFile.path))
    #expect(!FileManager.default.fileExists(atPath: destFile.path))
    #expect(FinderTags.readRawEntries(at: srcFile) == prevRaw)
}

// MARK: - FileOrganizer Tests

@Test func fileOrganizerTier0AndTagModeAndRenamePolicy() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let dbURL = dir.appendingPathComponent("kondo.db")
    let ledger = try Ledger(databaseURL: dbURL)

    // 1. Tier 0 .dmg rule
    let dmgURL = dir.appendingPathComponent("Slack-4.40.dmg")
    try Data("dmg".utf8).write(to: dmgURL)
    let unusedEngine = MockDecisionEngine { _, _, _ in
        Issue.record("Engine should not be called for Tier 0 installer")
        return SystemOneResponse(answers: [:])
    }
    let tagConfig = KondoConfig(watchDirectoryPath: dir.path, mode: .tags, maxTags: 3)
    let organizer = FileOrganizer(config: tagConfig)
    let dmgPlan = try await organizer.plan(for: dmgURL, in: dir, engine: unusedEngine)
    #expect(dmgPlan.categoryId == "installers")
    #expect(dmgPlan.source == "rule")
    #expect(dmgPlan.destinationPath == dmgURL.standardizedFileURL.path)

    // 2. Multi-label tag mode + Sensitive tag, file stays in place
    let w2URL = dir.appendingPathComponent("2025_W2_Acme.pdf")
    try createSamplePDF(at: w2URL)
    let taxEngine = MockDecisionEngine { _, _, _ in
        SystemOneResponse(answers: [
            "category": SystemOneAnswer(
                choice: "finance_tax",
                confidence: 0.94,
                probabilities: ["finance_tax": 0.94, "receipts": 0.61, "documents": 0.12]
            ),
            "is_sensitive": SystemOneAnswer(confidence: 0.97, value: true),
        ])
    }
    let w2Plan = try await organizer.plan(for: w2URL, in: dir, engine: taxEngine)
    #expect(w2Plan.tags == ["Finance & Legal", "Receipts & Bills", "Sensitive"])
    #expect(w2Plan.documentTypes.contains(.w2))
    #expect(w2Plan.destinationPath == w2URL.standardizedFileURL.path)
    _ = try await organizer.apply(plan: w2Plan, ledger: ledger)
    #expect(FinderTags.readTagNames(at: w2URL) == ["Finance & Legal", "Receipts & Bills", "Sensitive"])
    #expect(SpotlightKeywords.readKeywords(at: w2URL).contains(DocumentType.w2.spotlightKeyword))

    // 3. Both mode: preserves Doe.provisionprofile (allowRename=false), renames generic IMG_4821.jpg when photos allowRename=true
    var bothConfig = KondoConfig(watchDirectoryPath: dir.path, mode: .both)
    if let idx = bothConfig.categories.firstIndex(where: { $0.id == "photos" }) {
        bothConfig.categories[idx].allowRename = true
    }
    let bothOrganizer = FileOrganizer(config: bothConfig)

    let provURL = dir.appendingPathComponent("Doe.provisionprofile")
    try Data("profile".utf8).write(to: provURL)
    let devEngine = MockDecisionEngine { _, _, _ in
        SystemOneResponse(answers: [
            "category": SystemOneAnswer(choice: "dev_config", confidence: 0.95, probabilities: ["dev_config": 0.95]),
            "is_sensitive": SystemOneAnswer(confidence: 0.80, value: true),
        ])
    }
    let provPlan = try await bothOrganizer.plan(for: provURL, in: dir, engine: devEngine)
    #expect(URL(fileURLWithPath: provPlan.destinationPath).lastPathComponent == "Doe.provisionprofile")
    #expect(provPlan.renamed == false)

    let imgURL = dir.appendingPathComponent("IMG_4821.jpg")
    try createSampleJPEGWithEXIF(at: imgURL)
    let photoEngine = MockDecisionEngine { _, questions, _ in
        if questions["subject"] != nil {
            return SystemOneResponse(answers: [
                "subject": SystemOneAnswer(choice: "travel_landscape", confidence: 0.89),
            ])
        }
        return SystemOneResponse(answers: [
            "category": SystemOneAnswer(choice: "photos", confidence: 0.93, probabilities: ["photos": 0.93]),
            "is_sensitive": SystemOneAnswer(confidence: 0.95, value: false),
        ])
    }
    let imgPlan = try await bothOrganizer.plan(for: imgURL, in: dir, engine: photoEngine)
    #expect(imgPlan.renamed == true)
    #expect(URL(fileURLWithPath: imgPlan.destinationPath).lastPathComponent == "Photos_travel_landscape_2026-03-15.jpg")
}

// MARK: - UploadPredictor Tests

@Test func uploadPredictorRulesAndFileRanking() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let resume1 = dir.appendingPathComponent("Alex_Resume_2026.pdf")
    let receipt1 = dir.appendingPathComponent("Uber_Receipt.pdf")
    try Data("resume".utf8).write(to: resume1)
    try Data("receipt".utf8).write(to: receipt1)
    try FinderTags.applyTags(["Resumes"], to: resume1, colors: ["Resumes": .blue])
    try FinderTags.applyTags(["Receipts & Bills"], to: receipt1, colors: ["Receipts & Bills": .green])

    // 1. Button label match
    let btnPred = await UploadPredictor.predict(
        context: UploadContext(buttonLabel: "Upload Resume", windowTitle: "Portal", appName: "Chrome"),
        watchDirectoryURL: dir
    )
    #expect(btnPred.tags == ["Resumes"])
    #expect(btnPred.source == "rule")
    #expect(btnPred.matchedFiles.map(\.name) == ["Alex_Resume_2026.pdf"])

    // 2. Greenhouse ATS URL beats generic "Form" in window title
    let atsPred = await UploadPredictor.predict(
        context: UploadContext(
            buttonLabel: "Attach",
            windowTitle: "Application Form - Acme",
            appName: "Arc",
            pageURL: "https://boards.greenhouse.io/acme/jobs/12345"
        ),
        watchDirectoryURL: dir
    )
    #expect(atsPred.tags == ["Resumes"])
    #expect(atsPred.source == "rule")
    #expect(atsPred.matchedFiles.first?.name == "Alex_Resume_2026.pdf")
}

// MARK: - Acceptable Document Lists & Spotlight Keywords Tests

@Test func documentRequirementParserHandlesBundlesAndExplicitLists() throws {
    let identityReq = try #require(
        DocumentRequirementParser.parse(
            from: "Upload Proof of Identity\nAcceptable documents:\n• Passport\n• Driver's License\n• State ID"
        )
    )
    #expect(identityReq.displayLabel == "Proof of Identity")
    #expect(identityReq.documentTypes == [.passport, .driversLicense, .stateID])

    let addressReq = try #require(
        DocumentRequirementParser.parse(
            from: "Proof of Address — Please attach a recent utility bill, bank statement, or lease agreement"
        )
    )
    #expect(addressReq.displayLabel == "Proof of Address")
    #expect(addressReq.documentTypes == [.utilityBill, .bankStatement, .leaseAgreement])

    let explicitTwoReq = try #require(
        DocumentRequirementParser.parse(from: "Please upload your W-2 or recent pay stub")
    )
    #expect(explicitTwoReq.displayLabel == "Pay Stub & W-2")
    #expect(Set(explicitTwoReq.documentTypes) == Set([.w2, .payStub]))

    let bundleOnlyReq = try #require(
        DocumentRequirementParser.parse(from: "Upload Proof of Identity")
    )
    #expect(bundleOnlyReq.displayLabel == "Proof of Identity")
    #expect(bundleOnlyReq.documentTypes.contains(.passport))
    #expect(bundleOnlyReq.documentTypes.contains(.driversLicense))
}

@Test func spotlightKeywordsAndMultiCriteriaSavedSearch() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileURL = dir.appendingPathComponent("scan.pdf")
    try Data("pdf".utf8).write(to: fileURL)
    try FinderTags.applyTags(["Finance & Legal"], to: fileURL, colors: ["Finance & Legal": .red])

    try SpotlightKeywords.applyKeywords([DocumentType.passport.spotlightKeyword], to: fileURL)
    #expect(SpotlightKeywords.readKeywords(at: fileURL) == ["kondo_doc_passport"])
    // Verify Finder tags were not modified
    #expect(FinderTags.readTagNames(at: fileURL) == ["Finance & Legal"])

    let data = try FinderTags.buildMultiCriteriaSavedSearchData(
        keywords: ["kondo_doc_passport", "kondo_doc_drivers_license"],
        fileNames: ["Passport_Scan.pdf"],
        scopeURLs: [dir]
    )
    let plist = try #require(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
    let rawQuery = try #require(plist["RawQuery"] as? String)
    #expect(rawQuery.contains("kMDItemKeywords == \"kondo_doc_passport\"cd"))
    #expect(rawQuery.contains("kMDItemKeywords == \"kondo_doc_drivers_license\"cd"))
    #expect(rawQuery.contains(" || "))
}

@Test func uploadPredictorMatchesAcceptableDocumentLists() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let passport = dir.appendingPathComponent("Passport_Scan.pdf")
    let license = dir.appendingPathComponent("Drivers_License.jpg")
    let utility = dir.appendingPathComponent("PGE_Utility_Bill.pdf")
    let receipt = dir.appendingPathComponent("Uber_Receipt.pdf")
    let resume = dir.appendingPathComponent("Alex_Resume_2026.pdf")
    for f in [passport, license, utility, receipt, resume] {
        try Data("sample".utf8).write(to: f)
    }
    try SpotlightKeywords.applyKeywords([DocumentType.passport.spotlightKeyword], to: passport)

    // 1. Proof of Identity matches only passport + driver's license
    let idPred = await UploadPredictor.predict(
        context: UploadContext(
            buttonLabel: "Choose File",
            windowTitle: "Verify Identity",
            appName: "Chrome",
            nearbyText: "Upload Proof of Identity. Acceptable documents: Passport, Driver's License, State ID."
        ),
        watchDirectoryURL: dir
    )
    #expect(idPred.source == "requirement")
    #expect(idPred.displayLabel == "Proof of Identity")
    #expect(Set(idPred.matchedFiles.map(\.name)) == Set(["Passport_Scan.pdf", "Drivers_License.jpg"]))

    // 2. Proof of Address matches utility bill
    let addrPred = await UploadPredictor.predict(
        context: UploadContext(
            buttonLabel: "Upload",
            windowTitle: "Address Verification",
            appName: "Arc",
            nearbyText: "Proof of Address: Utility Bill, Bank Statement, or Lease Agreement"
        ),
        watchDirectoryURL: dir
    )
    #expect(addrPred.displayLabel == "Proof of Address")
    #expect(addrPred.matchedFiles.map(\.name) == ["PGE_Utility_Bill.pdf"])

    // 3. Proof of Income with no local W-2/pay stub returns empty matchedFiles (never traps user in empty dialog)
    let incomePred = await UploadPredictor.predict(
        context: UploadContext(
            buttonLabel: "Upload",
            windowTitle: "Rental Application",
            appName: "Safari",
            nearbyText: "Proof of Income: W-2, 1099, or Pay Stub"
        ),
        watchDirectoryURL: dir
    )
    #expect(incomePred.displayLabel == "Proof of Income")
    #expect(incomePred.matchedFiles.isEmpty)
}

@Test func screenshotRenameRespectsConsentAndPrivacy() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("Screenshot 2026-12-12.jpg")
    try createSampleJPEGWithEXIF(at: file)
    for (enabled, categoryEnabled, sensitive) in [(false,true,false), (true,false,false), (true,true,true), (true,true,false)] {
        var config = KondoConfig(renameInTagMode: enabled)
        let index = try #require(config.categories.firstIndex { $0.id == "screenshots" })
        config.categories[index].allowRename = categoryEnabled
        let allowed = enabled && categoryEnabled && !sensitive
        let engine = MockDecisionEngine { _, questions, _ in
            if questions["category"] != nil {
                return SystemOneResponse(answers: [
                    "category": .init(choice: "screenshots", confidence: 0.99),
                    "is_sensitive": .init(confidence: 0.98, value: sensitive)
                ])
            }
            if questions["needs_action"] != nil {
                return SystemOneResponse(answers: [
                    "needs_action": .init(value: false, noul: 0.05),
                    "obligation": .init(choice: "none", confidence: 0.95),
                ])
            }
            #expect(allowed)
            return SystemOneResponse(answers: [
                "route": .init(choice: "visual", confidence: 0.98),
                "private": .init(confidence: 0.98, value: false),
                "subject": .init(choice: "cat", confidence: 0.98)
            ])
        }
        let plan = try await FileOrganizer(config: config).plan(for: file, in: dir, engine: engine)
        #expect(plan.renamed == allowed)
        #expect(plan.tags.contains("Screenshots"))
        #expect(plan.tags.contains("Sensitive") == sensitive)
        #expect(URL(fileURLWithPath: plan.destinationPath).lastPathComponent == (allowed ? "Cat.jpg" : file.lastPathComponent))
    }
}

@Test func readyNowPreviewCountsZeroModelFindings() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    try Data("dmg".utf8).write(to: dir.appendingPathComponent("Chrome.dmg"))
    try Data("resume".utf8).write(to: dir.appendingPathComponent("my-resume.pdf"))
    // Duplicate hashing only counts files at or above the 64-byte minimum bound.
    let duplicateBytes = Data(String(repeating: "quarterly report ", count: 8).utf8)
    try duplicateBytes.write(to: dir.appendingPathComponent("report-v1.pdf"))
    try duplicateBytes.write(to: dir.appendingPathComponent("report-v2.pdf"))
    try Data("jpg".utf8).write(to: dir.appendingPathComponent("IMG_4821.jpg"))

    let catalog = FileCatalog(root: dir)
    let preview = await ReadyNowPreview.build(files: await catalog.snapshot())

    #expect(preview.installers == 1)
    #expect(preview.duplicates == 1)
    #expect(preview.recognizedDocuments == 1)
    #expect(preview.genericNames == 1)
    #expect(preview.recognizedExamples.count == 1)
    #expect(preview.recognizedExamples.first?.text.hasPrefix("my-resume.pdf →") == true)
}

@Test func installerPlanNeverConsultsTheEngine() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let dmg = dir.appendingPathComponent("Chrome.dmg")
    try Data("dmg".utf8).write(to: dmg)

    // An empty response would produce a zero-confidence plan if the engine were
    // consulted, so passing the assertions proves the installer rule ran alone.
    let engine = MockDecisionEngine { _, _, _ in SystemOneResponse(answers: [:]) }
    let organizer = FileOrganizer(config: KondoConfig(), catalog: FileCatalog(root: dir))
    let plan = try await organizer.plan(for: dmg, in: dir, engine: engine)

    #expect(plan.source == "rule")
    #expect(plan.confidence == 0.99)
    #expect(plan.tags == ["Installers"])
}
