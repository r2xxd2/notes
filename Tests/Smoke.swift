import AVFoundation
import CoreMedia
import Speech
import Translation

enum SmokeError: Error { case sample(OSStatus), noResults, badExport }

func makeSample(_ pcm: AVAudioPCMBuffer, at timestamp: CMTime) throws -> CMSampleBuffer {
    var description: CMAudioFormatDescription?
    let formatStatus = CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, asbd: pcm.format.streamDescription, layoutSize: 0,
        layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
        formatDescriptionOut: &description
    )
    guard formatStatus == noErr, let description else { throw SmokeError.sample(formatStatus) }
    var sample: CMSampleBuffer?
    let creation = CMAudioSampleBufferCreateWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
        makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
        sampleCount: Int(pcm.frameLength), presentationTimeStamp: timestamp,
        packetDescriptions: nil, sampleBufferOut: &sample
    )
    guard creation == noErr, let sample else { throw SmokeError.sample(creation) }
    let copying = CMSampleBufferSetDataBufferFromAudioBufferList(
        sample, blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList
    )
    guard copying == noErr else { throw SmokeError.sample(copying) }
    let ready = CMSampleBufferSetDataReady(sample)
    guard ready == noErr else { throw SmokeError.sample(ready) }
    return sample
}

@main
struct Smoke {
    @MainActor static func main() async throws {
        print("Checking Apple Speech assets…")
        try await AppleSpeech.prepare()
        print("Apple Speech assets ready.")
        var results: [AudioSource: [String]] = [:]
        let update: @MainActor (SpeechUpdate) -> Void = {
            if $0.isFinal { results[$0.source, default: []].append($0.text) }
        }
        let failure: @Sendable (Error) -> Void = { print("Speech error: \($0)") }
        let files = try TakeFiles()
        let micWriter = TrackWriter(url: files.directory.appendingPathComponent("microphone.caf"))
        let systemWriter = TrackWriter(url: files.directory.appendingPathComponent("system.caf"))
        let mic = try await SpeechTrack(source: .microphone, recording: micWriter, update: update, failure: failure)
        let system = try await SpeechTrack(source: .system, recording: systemWriter, update: update, failure: failure)
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[1]))
        var offset: Int64 = 0
        while file.framePosition < file.length {
            let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024)!
            try file.read(into: pcm)
            guard pcm.frameLength > 0 else { break }
            let sample = try makeSample(pcm, at: CMTime(value: offset, timescale: 22_050))
            mic.input.receive(sample)
            system.input.receive(sample)
            offset += Int64(pcm.frameLength)
        }
        async let micDone: Void = mic.finish(flush: true)
        async let systemDone: Void = system.finish(flush: true)
        _ = await (micDone, systemDone)
        let translated = TranslationSession(installedSource: Locale.Language(identifier: "en-US"),
                                            target: Locale.Language(identifier: "ru-RU"))
        var textBlocks: [String] = []
        for source in AudioSource.allCases {
            let text = results[source, default: []].joined(separator: " ")
            guard text.localizedCaseInsensitiveContains("screen") else { throw SmokeError.noResults }
            let russian = try await translated.translate(text).targetText
            guard russian.localizedCaseInsensitiveContains("экран") else { throw SmokeError.noResults }
            print("\(source.rawValue) EN: \(text)\n\(source.rawValue) RU: \(russian)")
            textBlocks.append("\(source.rawValue)\n\(text)\n\(russian)")
        }
        let tracks = [micWriter.close(), systemWriter.close()].compactMap { $0 }
        guard tracks.count == 2 else { throw SmokeError.badExport }
        let recording = RecordedTake(files: files, tracks: tracks, startedAt: Date(timeIntervalSince1970: 1_799_234_567.123))
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let encoder = URL(fileURLWithPath: CommandLine.arguments[3])
        let text = textBlocks.joined(separator: "\n\n")
        let title = "Team / Синхронизация"
        let name = try recording.save(to: output, title: title, transcript: text, encoder: encoder)
        let duplicate = try recording.save(to: output, title: title, transcript: text, encoder: encoder)
        let untitled = try recording.save(to: output, title: "   ", transcript: text, encoder: encoder)
        guard name == untitled + "_Team _ Синхронизация", duplicate == name + "_2",
              untitled.range(of: #"^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.\d{3}$"#, options: .regularExpression) != nil
        else { throw SmokeError.badExport }
        for stem in [name, duplicate, untitled] {
            let directory = output.appendingPathComponent(stem, isDirectory: true)
            let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            guard Set(contents) == [stem + ".mp3", stem + ".txt"] else { throw SmokeError.badExport }
        }
        let savedFolder = output.appendingPathComponent(name, isDirectory: true)
        let saved = try String(contentsOf: savedFolder.appendingPathComponent(name + ".txt"), encoding: .utf8)
        guard saved == text else { throw SmokeError.badExport }
        let mp3 = try AVAudioFile(forReading: savedFolder.appendingPathComponent(name + ".mp3"))
        let duration = Double(mp3.length) / mp3.processingFormat.sampleRate
        guard (3.3...4.1).contains(duration), mp3.processingFormat.channelCount == 1 else {
            throw SmokeError.badExport
        }
        print("Verified \(duration)s mono MP3 and TXT in a folder with the same name. Empty title and duplicates passed.")
    }
}
