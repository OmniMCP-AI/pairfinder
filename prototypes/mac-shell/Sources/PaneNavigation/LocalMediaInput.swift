@preconcurrency import AVFoundation
import AudioToolbox
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Supplies native metadata readers with only the validated open file.
final class LocalMediaInput: NSObject, AVAssetResourceLoaderDelegate {
    enum Failure: Error { case invalidFile, unreadable }

    private let url: URL
    private let file: FileHandle
    private let size: Int64
    private let modified: timespec
    private let type: UTType
    private let deadline: ContinuousClock.Instant?
    // Each reader uses this input serially. Bound cumulative reads, including repeated seeks.
    private var remainingBytes: Int

    static func contentType(for url: URL) -> UTType? {
        switch url.pathExtension.lowercased() {
        case "mov": return .quickTimeMovie
        case "mp4", "m4v": return .mpeg4Movie
        case "m4a": return .mpeg4Audio
        case "mp3": return .mp3
        case "wav": return .wav
        default: return nil
        }
    }

    init(_ selected: URL, maximumReadBytes: Int = 64 * 1024 * 1024,
         deadline: ContinuousClock.Instant? = nil) throws {
        guard selected.isFileURL, let type = Self.contentType(for: selected) else {
            throw Failure.invalidFile
        }
        var entry = stat()
        let descriptor = selected.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path, lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
                  entry.st_flags & UInt32(SF_DATALESS) == 0 else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw Failure.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        var volume = statfs()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_dev == entry.st_dev, info.st_ino == entry.st_ino,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw Failure.invalidFile
        }

        guard let header = try handle.read(upToCount: 12), Self.matchesHeader(header, type: type) else {
            throw Failure.unreadable
        }

        let ext = selected.pathExtension.lowercased()
        url = URL(string: "pairfinder-media://\(UUID().uuidString)/input.\(ext)")!
        file = handle
        size = info.st_size
        modified = info.st_mtimespec
        self.type = type
        self.deadline = deadline
        remainingBytes = maximumReadBytes - header.count
    }

    private static func matchesHeader(_ header: Data, type: UTType) -> Bool {
        guard header.count == 12 else { return false }
        switch type {
        case .wav:
            return header.starts(with: "RIFF".utf8) && header.suffix(4).elementsEqual("WAVE".utf8)
        case .mp3:
            return header.starts(with: "ID3".utf8) || (header[0] == 0xff && header[1] & 0xe0 == 0xe0)
        default:
            return ["ftyp", "moov", "wide", "mdat", "free", "skip", "uuid", "pnot"]
                .contains(String(decoding: header[4..<8], as: UTF8.self))
        }
    }

    func makeAsset(preciseTiming: Bool) -> AVURLAsset {
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
            AVURLAssetPreferPreciseDurationAndTimingKey: preciseTiming,
        ])
        asset.resourceLoader.setDelegate(self, queue: DispatchQueue(label: "PairFinder.LocalMediaInput"))
        return asset
    }

    func estimateAudioDuration() -> Double? {
        let fileType: AudioFileTypeID
        switch type {
        case .wav: fileType = kAudioFileWAVEType
        case .mp3: fileType = kAudioFileMP3Type
        case .mpeg4Audio: fileType = kAudioFileM4AType
        default: return nil
        }

        var audioFile: AudioFileID?
        let status = AudioFileOpenWithCallbacks(Unmanaged.passUnretained(self).toOpaque(), { context, offset, count, buffer, actual in
            let input = Unmanaged<LocalMediaInput>.fromOpaque(context).takeUnretainedValue()
            guard !Task.isCancelled, input.isWithinDeadline, offset >= 0, offset <= input.size else {
                return kAudioFileUnspecifiedError
            }
            let length = min(Int(count), Int(input.size - offset))
            guard length <= input.remainingBytes else { return kAudioFileUnspecifiedError }
            let read = pread(input.file.fileDescriptor, buffer, length, offset)
            guard read >= 0 else { return kAudioFileUnspecifiedError }
            input.remainingBytes -= read
            actual.pointee = UInt32(read)
            return noErr
        }, nil, { context in
            Unmanaged<LocalMediaInput>.fromOpaque(context).takeUnretainedValue().size
        }, nil, fileType, &audioFile)
        guard status == noErr, let audioFile else { return nil }
        defer {
            AudioFileClose(audioFile)
            withExtendedLifetime(self) {}
        }

        var seconds: Double = 0
        var propertySize = UInt32(MemoryLayout<Double>.size)
        guard AudioFileGetProperty(audioFile, kAudioFilePropertyEstimatedDuration, &propertySize, &seconds) == noErr,
              isWithinDeadline, isUnchanged, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    var isUnchanged: Bool {
        var current = stat()
        return fstat(file.fileDescriptor, &current) == 0 && current.st_size == size
            && current.st_mtimespec.tv_sec == modified.tv_sec && current.st_mtimespec.tv_nsec == modified.tv_nsec
    }

    private var isWithinDeadline: Bool {
        deadline.map { ContinuousClock.now < $0 } ?? true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == url else { return false }
        guard isWithinDeadline else {
            request.finishLoading(with: Failure.unreadable)
            return true
        }
        if let information = request.contentInformationRequest {
            if let allowed = information.allowedContentTypes, !allowed.isEmpty, !allowed.contains(type.identifier) {
                request.finishLoading(with: Failure.unreadable)
                return true
            }
            information.contentType = type.identifier
            information.contentLength = size
            information.isByteRangeAccessSupported = true
            information.isEntireLengthAvailableOnDemand = true
        }
        do {
            if let data = request.dataRequest { try respond(to: data) }
            request.finishLoading()
        } catch {
            request.finishLoading(with: error)
        }
        return true
    }

    private func respond(to request: AVAssetResourceLoadingDataRequest) throws {
        let offset = request.currentOffset
        guard request.requestedOffset >= 0, offset >= request.requestedOffset, offset <= size,
              request.requestedLength >= 0 else { throw Failure.unreadable }
        let remaining = Int(size - offset)
        let consumed = Int(offset - request.requestedOffset)
        var count = remaining
        if !request.requestsAllDataToEndOfResource {
            count = min(remaining, max(0, request.requestedLength - consumed))
        }
        guard count <= remainingBytes else { throw Failure.unreadable }
        try file.seek(toOffset: UInt64(offset))
        while count > 0 {
            guard isWithinDeadline, let bytes = try file.read(upToCount: min(count, 256 * 1024)), !bytes.isEmpty else {
                throw Failure.unreadable
            }
            remainingBytes -= bytes.count
            count -= bytes.count
            request.respond(with: bytes)
        }
    }
}
