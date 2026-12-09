import AVFoundation
import CoreMedia
import Foundation

enum RecordingError: LocalizedError {
    case noAudio, incompatibleAudio, missingEncoder, encodingFailed

    var errorDescription: String? {
        switch self {
        case .noAudio: "No audio was captured."
        case .incompatibleAudio: "The captured audio could not be combined."
        case .missingEncoder: "The MP3 encoder is missing from the app."
        case .encodingFailed: "The MP3 encoder could not finish the recording."
        }
    }
}

final class TakeFiles: Sendable {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct RecordedTrack: Sendable {
    let url: URL
    let arrival: UInt64
}

// Access stays on the corresponding capture queue until that queue is drained on Stop.
final class TrackWriter: @unchecked Sendable {
    private let url: URL
    private var file: AVAudioFile?
    private var firstTime: Double?
    private var arrival: UInt64?

    init(url: URL) { self.url = url }

    func append(_ pcm: AVAudioPCMBuffer, timestamp: CMTime) throws {
        let time = timestamp.seconds
        if file == nil {
            file = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                   commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
            firstTime = time.isFinite ? time : nil
            arrival = DispatchTime.now().uptimeNanoseconds
        }
        guard let file else { return }

        if let firstTime, let arrival, time.isFinite {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - arrival) / 1_000_000_000
            let relativeTime = time - firstTime
            if relativeTime > 0, relativeTime <= elapsed + 2 {
                let expected = AVAudioFramePosition((relativeTime * pcm.format.sampleRate).rounded())
                let missing = expected - file.framePosition
                if missing > AVAudioFramePosition(pcm.format.sampleRate / 50) {
                    try appendSilence(missing, to: file)
                }
            }
        }
        try file.write(from: pcm)
    }

    func close() -> RecordedTrack? {
        let hasFrames = (file?.framePosition ?? 0) > 0
        file = nil
        guard hasFrames, let arrival else { return nil }
        return RecordedTrack(url: url, arrival: arrival)
    }

    private func appendSilence(_ frames: AVAudioFramePosition, to file: AVAudioFile) throws {
        let count = AVAudioFrameCount(min(frames, 4096))
        guard let silence = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)
        else { throw RecordingError.incompatibleAudio }
        var remaining = frames
        while remaining > 0 {
            silence.frameLength = AVAudioFrameCount(min(remaining, AVAudioFramePosition(count)))
            for channel in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) }
            }
            try file.write(from: silence)
            remaining -= AVAudioFramePosition(silence.frameLength)
        }
    }
}

struct RecordedTake: Sendable {
    let files: TakeFiles
    let tracks: [RecordedTrack]
    let startedAt: Date

    func save(to folder: URL, title: String, transcript: String, encoder: URL) throws -> String {
        guard !tracks.isEmpty else { throw RecordingError.noAudio }
        let manager = FileManager.default
        let prefix = filename(for: startedAt, title: title)
        var basename = prefix
        var suffix = 2
        while manager.fileExists(atPath: folder.appendingPathComponent(basename, isDirectory: true).path) {
            basename = "\(prefix)_\(suffix)"
            suffix += 1
        }

        let scratch = folder.appendingPathComponent(".notes-export-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: scratch) }

        let wav = files.directory.appendingPathComponent("mix-\(UUID().uuidString).wav")
        defer { try? manager.removeItem(at: wav) }
        try mixTracks(into: wav)

        let temporaryMP3 = scratch.appendingPathComponent(basename + ".mp3")
        let temporaryText = scratch.appendingPathComponent(basename + ".txt")
        try encode(wav: wav, to: temporaryMP3, using: encoder)
        try transcript.write(to: temporaryText, atomically: true, encoding: .utf8)

        let destination = folder.appendingPathComponent(basename, isDirectory: true)
        try manager.moveItem(at: scratch, to: destination)
        return basename
    }

    private func filename(for date: Date, title: String) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = .current
        format.dateFormat = "yyyy-MM-dd_HH-mm-ss.SSS"
        let timestamp = format.string(from: date)

        let disallowed = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = title.components(separatedBy: disallowed).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var suffix = ""
        var utf8Length = 0
        for character in cleaned {
            // Count decomposed bytes to keep the name short on filesystems that normalize Unicode.
            let length = String(character).decomposedStringWithCanonicalMapping.utf8.count
            guard utf8Length + length <= 150 else { break }
            suffix.append(character)
            utf8Length += length
        }
        return suffix.isEmpty ? timestamp : "\(timestamp)_\(suffix)"
    }

    private struct Input {
        let file: AVAudioFile
        let offset: AVAudioFramePosition
        let buffer: AVAudioPCMBuffer
    }

    private func mixTracks(into url: URL) throws {
        guard let earliest = tracks.map(\.arrival).min() else { throw RecordingError.noAudio }
        let inputs = try tracks.map { track -> Input in
            let file = try AVAudioFile(forReading: track.url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let offsetSeconds = Double(track.arrival - earliest) / 1_000_000_000
            let offset = AVAudioFramePosition((offsetSeconds * file.processingFormat.sampleRate).rounded())
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)
            else { throw RecordingError.incompatibleAudio }
            return Input(file: file, offset: offset, buffer: buffer)
        }
        guard let reference = inputs.first,
              inputs.allSatisfy({ $0.file.processingFormat.sampleRate == reference.file.processingFormat.sampleRate }),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                        sampleRate: reference.file.processingFormat.sampleRate,
                                        channels: 1, interleaved: true),
              let mixedBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
              let destination = mixedBuffer.int16ChannelData?[0]
        else { throw RecordingError.incompatibleAudio }

        let output = try AVAudioFile(forWriting: url, settings: format.settings,
                                     commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        let totalFrames = inputs.map { $0.file.length + $0.offset }.max() ?? 0
        var position: AVAudioFramePosition = 0
        var mix = [Float](repeating: 0, count: Int(mixedBuffer.frameCapacity))

        while position < totalFrames {
            let count = AVAudioFrameCount(min(AVAudioFramePosition(mixedBuffer.frameCapacity), totalFrames - position))
            for index in 0..<Int(count) { mix[index] = 0 }
            for input in inputs {
                let start = max(position, input.offset)
                let end = min(position + AVAudioFramePosition(count), input.offset + input.file.length)
                guard end > start else { continue }
                try input.file.read(into: input.buffer, frameCount: AVAudioFrameCount(end - start))
                guard let data = input.buffer.floatChannelData else { throw RecordingError.incompatibleAudio }
                let channels = Int(input.buffer.format.channelCount)
                let gain = 1 / Float(channels * inputs.count)
                let begin = Int(start - position)
                for channel in 0..<channels {
                    for index in 0..<Int(input.buffer.frameLength) {
                        mix[begin + index] += data[channel][index] * gain
                    }
                }
            }
            mixedBuffer.frameLength = count
            for index in 0..<Int(count) {
                destination[index] = Int16(max(-1, min(1, mix[index])) * 32_767)
            }
            try output.write(from: mixedBuffer)
            position += AVAudioFramePosition(count)
        }
    }

    private func encode(wav: URL, to destination: URL, using encoder: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: encoder.path) else { throw RecordingError.missingEncoder }
        let process = Process()
        process.executableURL = encoder
        process.arguments = ["--silent", "-m", "m", "-b", "48", "--resample", "24", wav.path, destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let size = (try destination.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard process.terminationStatus == 0, size > 0 else { throw RecordingError.encodingFailed }
    }
}
