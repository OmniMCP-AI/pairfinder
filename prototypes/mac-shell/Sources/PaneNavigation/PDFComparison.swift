import CoreGraphics
import Darwin
import Foundation

/// A read-only snapshot of two PDF files selected for visual comparison.
public struct PDFComparison: Sendable {
    public struct Overlay: Sendable {
        public let left: CGImage
        public let right: CGImage
        public let leftSize: CGSize
        public let rightSize: CGSize
    }

    private let left: Input
    private let right: Input

    public var leftPageCount: Int { left.pageCount }
    public var rightPageCount: Int { right.pageCount }

    public init(left: URL, right: URL) throws {
        self.left = try Input(url: left, side: "left")
        self.right = try Input(url: right, side: "right")
    }

    static func firstPagePreview(of bytes: Data) throws -> CGImage {
        guard let document = makeDocument(from: bytes), !document.isEncrypted || document.isUnlocked,
              let page = document.page(at: 1) else { throw Failure("The PDF could not be read.") }
        defer { withExtendedLifetime(document) {} }
        let size = try pageSize(page)
        let scale = min(2, 1_600 / max(size.width, size.height))
        let canvas = CGSize(width: (size.width * scale).rounded(.up), height: (size.height * scale).rounded(.up))
        return try render(page, size: size, canvas: canvas, scale: scale)
    }

    private static func makeDocument(from bytes: Data) -> CGPDFDocument? {
        guard let data = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGPDFDocument(data)
    }

    public func overlay(leftPage: Int, rightPage: Int) throws -> Overlay {
        try Task.checkCancellation()
        let leftDocument = try left.document()
        let rightDocument = try right.document()
        defer { withExtendedLifetime((leftDocument, rightDocument)) {} }
        guard (1...leftPageCount).contains(leftPage), (1...rightPageCount).contains(rightPage),
              let a = leftDocument.page(at: leftPage), let b = rightDocument.page(at: rightPage) else {
            throw Failure("Choose a page present in each PDF.")
        }
        let leftSize = try Self.pageSize(a)
        let rightSize = try Self.pageSize(b)
        let width = max(leftSize.width, rightSize.width)
        let height = max(leftSize.height, rightSize.height)
        let scale = min(2, 1_600 / max(width, height))
        let canvas = CGSize(width: (width * scale).rounded(.up), height: (height * scale).rounded(.up))
        let renderedLeft = try Self.render(a, size: leftSize, canvas: canvas, scale: scale)
        let renderedRight = try Self.render(b, size: rightSize, canvas: canvas, scale: scale)
        try Task.checkCancellation()
        return Overlay(left: renderedLeft, right: renderedRight, leftSize: leftSize, rightSize: rightSize)
    }

    private static func pageSize(_ page: CGPDFPage) throws -> CGSize {
        let box = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        var unit: CGPDFReal = 1
        if let dictionary = page.dictionary {
            _ = CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit)
        }
        let width = box.width * unit
        let height = box.height * unit
        guard width.isFinite, height.isFinite, (1...14_400).contains(width), (1...14_400).contains(height),
              box.minX.isFinite, box.minY.isFinite, page.rotationAngle.isMultiple(of: 90) else {
            throw Failure("A selected PDF page has unsupported dimensions or rotation.")
        }
        return page.rotationAngle.isMultiple(of: 180) ? CGSize(width: width, height: height) :
            CGSize(width: height, height: width)
    }

    private static func render(_ page: CGPDFPage, size: CGSize, canvas: CGSize, scale: CGFloat) throws -> CGImage {
        try Task.checkCancellation()
        guard let context = CGContext(data: nil, width: Int(canvas.width), height: Int(canvas.height),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure("The PDF preview could not be rendered.")
        }
        let width = size.width * scale
        let height = size.height * scale
        let frame = CGRect(x: (canvas.width - width) / 2, y: (canvas.height - height) / 2,
                           width: width, height: height)
        context.clear(CGRect(origin: .zero, size: canvas))
        context.clip(to: frame)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        // Draw both pages on the same pixel canvas at the same scale.
        context.concatenate(page.getDrawingTransform(.cropBox, rect: frame, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let image = context.makeImage() else {
            throw Failure("The PDF preview could not be rendered.")
        }
        return image
    }

    private struct Input: Sendable {
        let bytes: Data
        let side: String
        let pageCount: Int

        init(url: URL, side: String) throws {
            try Task.checkCancellation()
            let failure = Failure("Can’t read the selected \(side) PDF. Choose an available regular file.")
            guard url.isFileURL else { throw failure }
            var entry = stat()
            let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path, lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
                      entry.st_flags & UInt32(SF_DATALESS) == 0 else { return -1 }
                return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }
            guard descriptor >= 0 else { throw failure }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var before = stat()
            guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                  before.st_dev == entry.st_dev, before.st_ino == entry.st_ino,
                  before.st_flags & UInt32(SF_DATALESS) == 0 else { throw failure }
            let limit = 16 * 1024 * 1024
            guard before.st_size <= limit else { throw Failure("Choose a \(side) PDF up to 16 MiB.") }
            var bytes = Data()
            while bytes.count <= limit {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)),
                      !chunk.isEmpty else { break }
                bytes.append(chunk)
            }
            let changed = Failure("The \(side) PDF changed while opening. Reopen the comparison.")
            var after = stat()
            guard fstat(descriptor, &after) == 0, bytes.count == before.st_size,
                  after.st_size == before.st_size,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
                  after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
                  after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw changed }
            let document = try Self.document(from: bytes, side: side)
            guard (1...1_000).contains(document.numberOfPages) else {
                throw Failure("Choose a \(side) PDF with 1 to 1,000 pages.")
            }
            self.bytes = bytes
            self.side = side
            pageCount = document.numberOfPages
        }

        func document() throws -> CGPDFDocument {
            try Self.document(from: bytes, side: side)
        }

        private static func document(from bytes: Data, side: String) throws -> CGPDFDocument {
            guard let document = makeDocument(from: bytes) else {
                throw Failure("Couldn’t open the \(side) PDF.")
            }
            guard !document.isEncrypted else { throw Failure("Choose an unencrypted \(side) PDF.") }
            return document
        }
    }

    private struct Failure: LocalizedError {
        let message: String

        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
