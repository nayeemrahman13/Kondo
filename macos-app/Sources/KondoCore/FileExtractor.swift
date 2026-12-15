import CoreGraphics
import Darwin
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

public struct ExtractedEvidence: Sendable, Equatable {
    public let fileURL: URL
    public let fileName: String
    public let fileExtension: String
    public let fileSize: Int64
    public let mimeType: String
    public let whereFroms: [String]
    public let isScreenCapture: Bool
    public let exifSummary: [String: String]
    public let textPreview: String
    public let imageDataURL: String?
    public let notes: [String]

    public init(
        fileURL: URL,
        fileName: String,
        fileExtension: String,
        fileSize: Int64,
        mimeType: String,
        whereFroms: [String] = [],
        isScreenCapture: Bool = false,
        exifSummary: [String: String] = [:],
        textPreview: String = "",
        imageDataURL: String? = nil,
        notes: [String] = []
    ) {
        self.fileURL = fileURL
        self.fileName = fileName
        self.fileExtension = fileExtension
        self.fileSize = fileSize
        self.mimeType = mimeType
        self.whereFroms = whereFroms
        self.isScreenCapture = isScreenCapture
        self.exifSummary = exifSummary
        self.textPreview = textPreview
        self.imageDataURL = imageDataURL
        self.notes = notes
    }

    var isScreenshot: Bool {
        isScreenCapture || Self.hasScreenshotName(fileURL)
    }

    static func hasScreenshotName(_ url: URL) -> Bool {
        url.deletingPathExtension().lastPathComponent.range(
            of: #"^Screen\s?Shot\s+\d{4}"#, options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    public func renderStateText() -> String {
        var lines: [String] = [
            "Downloaded File Metadata",
            "Filename: \(fileName)",
            "Extension: \(fileExtension.isEmpty ? "(none)" : ".\(fileExtension)")",
            "MIME Type: \(mimeType)",
            "Size Bytes: \(fileSize)",
        ]
        if !whereFroms.isEmpty {
            lines.append("Downloaded From: \(whereFroms.prefix(3).joined(separator: " | "))")
        }
        if isScreenCapture {
            lines.append("macOS Screen Capture Metadata: true")
        }
        if !exifSummary.isEmpty {
            let sortedExif = exifSummary.keys.sorted().compactMap { key -> String? in
                guard let val = exifSummary[key] else { return nil }
                return "\(key)=\(val)"
            }
            lines.append("Image EXIF: \(sortedExif.joined(separator: ", "))")
        }
        if !notes.isEmpty {
            lines.append("Extraction Notes: \(notes.joined(separator: "; "))")
        }
        if !textPreview.isEmpty {
            lines.append("")
            lines.append("Content Preview:")
            lines.append(textPreview)
        }
        return lines.joined(separator: "\n")
    }
}

public enum FileExtractor {
    public static func extract(
        from url: URL,
        maxTextChars: Int = 3500,
        maxImageEdge: Int = 768
    ) -> ExtractedEvidence {
        let maxTextChars = min(max(0, maxTextChars), 1_000_000)
        let maxImageEdge = min(max(1, maxImageEdge), 4096)
        let standardized = url.standardizedFileURL
        let fileName = standardized.lastPathComponent
        let ext = standardized.pathExtension.lowercased()
        let attrs = (try? FileManager.default.attributesOfItem(atPath: standardized.path)) ?? [:]
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let whereFroms = readStringArrayXattr(at: standardized, key: "com.apple.metadata:kMDItemWhereFroms")
        let isScreenCapture = readBoolXattr(at: standardized, key: "com.apple.metadata:kMDItemIsScreenCapture")
        let headerBytes = readPrefixBytes(at: standardized, maxBytes: 32)
        let mimeType = detectMimeType(url: standardized, ext: ext, header: headerBytes)

        var exifSummary: [String: String] = [:]
        var textPreview = ""
        var imageDataURL: String?
        var notes: [String] = []

        if ext == "pdf" || mimeType == "application/pdf" {
            let (pdfText, pdfImage, pdfNotes) = extractPDF(
                at: standardized,
                maxTextChars: maxTextChars,
                maxImageEdge: maxImageEdge
            )
            textPreview = pdfText
            imageDataURL = pdfImage
            notes.append(contentsOf: pdfNotes)
        } else if FileExtensionSets.images.contains(ext) || mimeType.hasPrefix("image/") {
            let (exif, dataURL, ocrText, imgNotes) = extractImage(
                at: standardized,
                screenshot: isScreenCapture || ExtractedEvidence.hasScreenshotName(standardized),
                maxImageEdge: maxImageEdge,
                maxTextChars: maxTextChars
            )
            exifSummary = exif
            imageDataURL = dataURL
            textPreview = ocrText
            notes.append(contentsOf: imgNotes)
        } else if FileExtensionSets.provisioningProfiles.contains(ext) {
            textPreview = extractProvisioningProfile(at: standardized, maxTextChars: maxTextChars)
        } else if ext == "plist" {
            textPreview = extractPropertyList(at: standardized, maxTextChars: maxTextChars)
        } else if ext == "docx" || ext == "epub" || ext == "zip" {
            let (zipText, zipNotes) = extractZipLike(at: standardized, ext: ext, maxTextChars: maxTextChars)
            textPreview = zipText
            notes.append(contentsOf: zipNotes)
        } else if FileExtensionSets.text.contains(ext) || mimeType.hasPrefix("text/") {
            textPreview = readUTF8Preview(at: standardized, maxChars: maxTextChars)
        } else if FileExtensionSets.media.contains(ext) {
            notes.append("Media file (\(ext))")
        }

        return ExtractedEvidence(
            fileURL: standardized,
            fileName: fileName,
            fileExtension: ext,
            fileSize: fileSize,
            mimeType: mimeType,
            whereFroms: whereFroms,
            isScreenCapture: isScreenCapture,
            exifSummary: exifSummary,
            textPreview: truncate(textPreview, maxChars: maxTextChars),
            imageDataURL: imageDataURL,
            notes: notes
        )
    }

    /// Fast text-only preview without Vision OCR or image rendering, suitable for interactive reranking and overlap checks.
    public static func quickTextPreview(from url: URL, maxChars: Int = 450) -> String {
        let limit = min(max(0, maxChars), 100_000)
        guard limit > 0 else { return "" }
        let standardized = url.standardizedFileURL
        let ext = standardized.pathExtension.lowercased()
        let headerBytes = readPrefixBytes(at: standardized, maxBytes: 32)
        let mimeType = detectMimeType(url: standardized, ext: ext, header: headerBytes)

        if ext == "pdf" || mimeType == "application/pdf" {
            guard let doc = PDFDocument(url: standardized) else { return "" }
            var chunks: [String] = []
            for idx in 0..<min(doc.pageCount, 2) {
                if let pageText = doc.page(at: idx)?.string {
                    let cleaned = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { chunks.append(cleaned) }
                }
            }
            return truncate(chunks.joined(separator: "\n"), maxChars: limit)
        }
        if FileExtensionSets.provisioningProfiles.contains(ext) {
            return extractProvisioningProfile(at: standardized, maxTextChars: limit)
        }
        if ext == "plist" {
            return extractPropertyList(at: standardized, maxTextChars: limit)
        }
        if ext == "docx" {
            if let xml = runUnzip(arguments: ["-p", standardized.path, "word/document.xml"]) {
                return truncate(stripXMLTags(xml), maxChars: limit)
            }
            return ""
        }
        if FileExtensionSets.text.contains(ext) || mimeType.hasPrefix("text/") {
            return readUTF8Preview(at: standardized, maxChars: limit)
        }
        return ""
    }

    // MARK: - Magic Bytes & Xattrs

    private static func readPrefixBytes(at url: URL, maxBytes: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: maxBytes)) ?? Data()
    }

    private static func detectMimeType(url: URL, ext: String, header: Data) -> String {
        let bytes = [UInt8](header)
        if bytes.count >= 4 {
            if bytes.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "application/pdf" }
            if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
            if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
            if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
            if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
                if ext == "docx" {
                    return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
                }
                if ext == "epub" { return "application/epub+zip" }
                return "application/zip"
            }
            if bytes.starts(with: [0x62, 0x70, 0x6C, 0x69, 0x73, 0x74]) {
                return "application/x-bplist"
            }
        }
        if bytes.count >= 12,
           bytes[0..<4] == [0x52, 0x49, 0x46, 0x46][...],
           bytes[8..<12] == [0x57, 0x45, 0x42, 0x50][...] {
            return "image/webp"
        }
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext), let mime = utType.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    private static func readXattrData(at url: URL, key: String) -> Data? {
        let size = getxattr(url.path, key, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let readCount = data.withUnsafeMutableBytes { rawBuf -> ssize_t in
            guard let base = rawBuf.baseAddress else { return -1 }
            return getxattr(url.path, key, base, size, 0, 0)
        }
        return readCount > 0 ? data : nil
    }

    private static func readStringArrayXattr(at url: URL, key: String) -> [String] {
        guard let data = readXattrData(at: url, key: key),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let arr = plist as? [String] else {
            return []
        }
        return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func readBoolXattr(at url: URL, key: String) -> Bool {
        guard let data = readXattrData(at: url, key: key),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return false
        }
        if let boolVal = plist as? Bool { return boolVal }
        if let numVal = plist as? NSNumber { return numVal.boolValue }
        return false
    }

    // MARK: - PDF Extraction

    private static func extractPDF(
        at url: URL,
        maxTextChars: Int,
        maxImageEdge: Int
    ) -> (text: String, imageDataURL: String?, notes: [String]) {
        guard let doc = PDFDocument(url: url) else {
            return ("", nil, ["Could not open PDF"])
        }
        let pageCount = doc.pageCount
        var notes = ["PDF pages: \(pageCount)"]
        var chunks: [String] = []
        let pagesToRead = min(pageCount, 3)
        for idx in 0..<pagesToRead {
            if let page = doc.page(at: idx), let pageText = page.string {
                let cleaned = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    chunks.append(cleaned)
                }
            }
        }
        var combined = chunks.joined(separator: "\n\n")
        var imageDataURL: String?

        if combined.count < 80, let firstPage = doc.page(at: 0) {
            if let cgImage = renderPDFPage(firstPage, maxEdge: maxImageEdge) {
                imageDataURL = encodeJPEGDataURL(cgImage: cgImage, maxEdge: maxImageEdge)
                let ocr = recognizeText(in: cgImage)
                if !ocr.isEmpty {
                    combined = combined.isEmpty ? ocr : "\(combined)\n\n\(ocr)"
                    notes.append("Applied Vision OCR on scanned PDF page 1")
                } else {
                    notes.append("Rendered scanned PDF page 1 as image")
                }
            }
        }

        return (truncate(combined, maxChars: maxTextChars), imageDataURL, notes)
    }

    private static func renderPDFPage(_ page: PDFPage, maxEdge: Int) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(CGFloat(maxEdge) / max(bounds.width, bounds.height), 2.0)
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    // MARK: - Image Extraction

    private static func extractImage(
        at url: URL,
        screenshot: Bool,
        maxImageEdge: Int,
        maxTextChars: Int
    ) -> (exif: [String: String], imageDataURL: String?, ocrText: String, notes: [String]) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return ([:], nil, "", ["Could not decode image"])
        }
        var exif: [String: String] = [:]
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int {
                exif["dimensions"] = "\(w)x\(h)"
            }
            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                if let make = tiff[kCGImagePropertyTIFFMake] as? String { exif["camera_make"] = make }
                if let model = tiff[kCGImagePropertyTIFFModel] as? String { exif["camera_model"] = model }
                if let software = tiff[kCGImagePropertyTIFFSoftware] as? String { exif["software"] = software }
            }
            if let exifDict = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                if let date = exifDict[kCGImagePropertyExifDateTimeOriginal] as? String {
                    exif["date_taken"] = date
                }
            }
        }

        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxImageEdge,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)

        var dataURL: String?
        var ocrText = ""
        if let cgImage {
            dataURL = encodeJPEGDataURL(cgImage: cgImage, maxEdge: maxImageEdge)
            ocrText = truncate(recognizeText(in: cgImage, accurate: screenshot), maxChars: min(maxTextChars, 1200))
        }
        return (exif, dataURL, ocrText, [])
    }

    private static func encodeJPEGDataURL(cgImage: CGImage, maxEdge: Int) -> String? {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.78,
            kCGImageDestinationImageMaxPixelSize: maxEdge,
        ]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let b64 = (mutableData as Data).base64EncodedString()
        return "data:image/jpeg;base64,\(b64)"
    }

    private static func recognizeText(in cgImage: CGImage, accurate: Bool = false) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = accurate
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let strings = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return strings.joined(separator: "\n")
        } catch {
            return ""
        }
    }

    // MARK: - Plist & Provisioning Profile

    // A small preview must not require buffering an entire download or inflated archive.
    private static func previewData(from handle: FileHandle) throws -> Data? {
        let limit = 4 * 1024 * 1024
        var data = Data()
        while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
            guard data.count + chunk.count <= limit else { return nil }
            data.append(chunk)
        }
        return data
    }

    private static func previewData(at url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? previewData(from: handle)
    }

    private static func extractPropertyList(at url: URL, maxTextChars: Int) -> String {
        guard let data = previewData(at: url) else { return "" }
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            return truncate(summarizePlistObject(plist), maxChars: maxTextChars)
        }
        return readUTF8Preview(at: url, maxChars: maxTextChars)
    }

    private static func extractProvisioningProfile(at url: URL, maxTextChars: Int) -> String {
        guard let data = previewData(at: url) else { return "" }
        guard let startRange = data.range(of: Data("<?xml".utf8)),
              let endRange = data.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<data.endIndex) else {
            return "Apple Provisioning Profile (binary CMS payload)"
        }
        let xmlSlice = data[startRange.lowerBound..<endRange.upperBound]
        if let plist = try? PropertyListSerialization.propertyList(from: Data(xmlSlice), options: [], format: nil) {
            return truncate("Apple Provisioning Profile:\n" + summarizePlistObject(plist), maxChars: maxTextChars)
        }
        return truncate(String(decoding: xmlSlice, as: UTF8.self), maxChars: maxTextChars)
    }

    private static func summarizePlistObject(_ obj: Any, depth: Int = 0) -> String {
        guard depth < 3 else { return "..." }
        if let dict = obj as? [String: Any] {
            let keys = dict.keys.sorted().prefix(25)
            return keys.map { key in
                let val = dict[key]
                let rendered: String
                if let str = val as? String {
                    rendered = str
                } else if let num = val as? NSNumber {
                    rendered = num.stringValue
                } else if let date = val as? Date {
                    rendered = ISO8601DateFormatter().string(from: date)
                } else if let arr = val as? [Any] {
                    rendered = "[\(arr.count) items]"
                } else if let nested = val as? [String: Any] {
                    rendered = "{\(nested.keys.sorted().prefix(8).joined(separator: ", "))}"
                } else if val is Data {
                    rendered = "<binary data>"
                } else {
                    rendered = String(describing: val ?? "")
                }
                return "\(key): \(rendered)"
            }.joined(separator: "\n")
        }
        return String(describing: obj)
    }

    // MARK: - Zip / DOCX / EPUB

    private static func extractZipLike(
        at url: URL,
        ext: String,
        maxTextChars: Int
    ) -> (text: String, notes: [String]) {
        if ext == "docx" {
            if let xml = runUnzip(arguments: ["-p", url.path, "word/document.xml"]) {
                let stripped = stripXMLTags(xml)
                if !stripped.isEmpty {
                    return (truncate(stripped, maxChars: maxTextChars), ["Extracted DOCX word/document.xml"])
                }
            }
        }
        let listing = runUnzip(arguments: ["-Z1", url.path]) ?? ""
        let entries = listing
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty }
        if entries.isEmpty {
            return ("", ["Empty or unreadable zip archive"])
        }
        let summary = "Archive entries (\(entries.count) total):\n" + entries.prefix(40).joined(separator: "\n")
        return (truncate(summary, maxChars: maxTextChars), ["Inspected zip listing"])
    }

    private static func runUnzip(arguments: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = arguments
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
            let reader = outPipe.fileHandleForReading
            let data = try? previewData(from: reader)
            try? reader.close()
            if data == nil, proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
            guard let data, proc.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private static func stripXMLTags(_ xml: String) -> String {
        let withoutTags = xml.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let collapsed = withoutTags.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Text Helpers

    private static func readUTF8Preview(at url: URL, maxChars: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let maxBytes = max(4096, maxChars * 4)
        guard let data = try? handle.read(upToCount: maxBytes) else { return "" }
        let decoded = String(decoding: data, as: UTF8.self)
        return truncate(decoded.trimmingCharacters(in: .whitespacesAndNewlines), maxChars: maxChars)
    }

    private static func truncate(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let idx = text.index(text.startIndex, offsetBy: maxChars)
        return String(text[..<idx])
    }
}
