import AVFoundation
import CoreMedia
import ScreenCaptureKit
import Speech

enum AudioSource: String, CaseIterable, Sendable {
    case microphone = "You"
    case system = "Others"
}

enum CaptureError: LocalizedError {
    case microphonePermission, noDisplay, speechUnavailable, speechAssets, audioFormat, audioOverrun

    static func message(for error: Error) -> String {
        let underlying = error as NSError
        if underlying.domain == SCStreamErrorDomain,
           underlying.code == SCStreamError.Code.userDeclined.rawValue {
            return "Allow Notes to capture system audio in System Settings, then reopen Notes."
        }
        return error.localizedDescription
    }

    var errorDescription: String? {
        switch self {
        case .microphonePermission: "Allow microphone access in System Settings."
        case .noDisplay: "System audio is unavailable. Check access in System Settings."
        case .speechUnavailable: "Apple Speech is unavailable on this Mac."
        case .speechAssets: "The Apple Speech language package is not ready yet."
        case .audioFormat: "The audio could not be processed."
        case .audioOverrun: "Audio processing fell behind. Start a new note to try again."
        }
    }
}

struct SpeechUpdate: Sendable {
    let source: AudioSource
    let text: String
    let isFinal: Bool
}

@MainActor
struct AppleSpeech {
    static let english = Locale(identifier: "en-US")

    static func makeTranscriber() -> SpeechTranscriber {
        SpeechTranscriber(locale: english, preset: .progressiveTranscription)
    }

    static func prepare() async throws {
        let transcriber = makeTranscriber()
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            return
        case .unsupported:
            throw CaptureError.speechUnavailable
        default:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                throw CaptureError.speechAssets
            }
        }
    }
}

// Each instance is only called from its own serial sample-handler queue.
final class AudioInput: @unchecked Sendable {
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let recording: TrackWriter?
    private let reportFailure: @Sendable (Error) -> Void
    private var converter: AVAudioConverter?
    private var failed = false

    init(format: AVAudioFormat, input: AsyncStream<AnalyzerInput>.Continuation, recording: TrackWriter?,
         reportFailure: @escaping @Sendable (Error) -> Void) {
        self.format = format
        self.input = input
        self.recording = recording
        self.reportFailure = reportFailure
    }

    func receive(_ sample: CMSampleBuffer) {
        guard !failed, sample.isValid, sample.numSamples > 0,
              let description = sample.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let sourceFormat = AVAudioFormat(streamDescription: asbd),
              let raw = AVAudioPCMBuffer(pcmFormat: sourceFormat,
                                         frameCapacity: AVAudioFrameCount(sample.numSamples)) else { return }

        raw.frameLength = raw.frameCapacity
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(raw.frameLength), into: raw.mutableAudioBufferList
        )
        guard status == noErr else {
            fail(CaptureError.audioFormat)
            return
        }

        do {
            let buffer = try convert(raw)
            guard buffer.frameLength > 0 else { return }
            try recording?.append(buffer, timestamp: sample.presentationTimeStamp)
            if case .dropped = input.yield(AnalyzerInput(buffer: buffer)) {
                fail(CaptureError.audioOverrun)
            }
        } catch {
            fail(error)
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }

        let capacity = ceil(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 256
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity))
        else { throw CaptureError.audioFormat }

        var suppliedInput = false
        var underlying: NSError?
        let outcome = converter.convert(to: output, error: &underlying) { _, status in
            if suppliedInput {
                status.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            status.pointee = .haveData
            return buffer
        }
        if let underlying { throw underlying }
        guard outcome != .error else { throw CaptureError.audioFormat }
        return output
    }

    private func fail(_ error: Error) {
        failed = true
        reportFailure(error)
    }
}

@MainActor
final class SpeechTrack {
    let input: AudioInput
    private let analyzer: SpeechAnalyzer
    private let samples: AsyncStream<AnalyzerInput>.Continuation
    private let results: Task<Void, Never>

    init(source: AudioSource, recording: TrackWriter? = nil, update: @escaping @MainActor (SpeechUpdate) -> Void,
         failure: @escaping @Sendable (Error) -> Void) async throws {
        let transcriber = AppleSpeech.makeTranscriber()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        else { throw CaptureError.audioFormat }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audio = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(500))
        do {
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: audio.stream)
        } catch {
            audio.continuation.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }

        self.analyzer = analyzer
        samples = audio.continuation
        input = AudioInput(format: format, input: audio.continuation, recording: recording, reportFailure: failure)
        results = Task {
            do {
                for try await result in transcriber.results {
                    update(SpeechUpdate(source: source, text: String(result.text.characters),
                                        isFinal: result.isFinal))
                }
            } catch {
                if !Task.isCancelled { failure(error) }
            }
        }
    }

    func finish(flush: Bool) async {
        samples.finish()
        if flush {
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                await results.value
                return
            } catch {
                // A stream can end before Speech receives its first audio buffer.
            }
        }
        results.cancel()
        await analyzer.cancelAndFinishNow()
        await results.value
    }
}

final class CaptureReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let microphone: AudioInput
    private let system: AudioInput
    private let failure: @Sendable (Error) -> Void

    init(microphone: AudioInput, system: AudioInput, failure: @escaping @Sendable (Error) -> Void) {
        self.microphone = microphone
        self.system = system
        self.failure = failure
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        switch outputType {
        case .audio: system.receive(sampleBuffer)
        case .microphone: microphone.receive(sampleBuffer)
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        failure(error)
    }
}

@MainActor
final class CallAudio {
    private let stream: SCStream
    private let receiver: CaptureReceiver
    private let microphone: SpeechTrack
    private let system: SpeechTrack
    private let microphoneQueue = DispatchQueue(label: "notes.microphone")
    private let systemQueue = DispatchQueue(label: "notes.system")
    private let files: TakeFiles
    private let microphoneRecording: TrackWriter
    private let systemRecording: TrackWriter
    private let startedAt: Date

    static func start(update: @escaping @MainActor (SpeechUpdate) -> Void,
                      failure: @escaping @Sendable (Error) -> Void) async throws -> CallAudio {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw CaptureError.microphonePermission
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first else { throw CaptureError.noDisplay }

        let files = try TakeFiles()
        let microphoneRecording = TrackWriter(url: files.directory.appendingPathComponent("microphone.caf"))
        let systemRecording = TrackWriter(url: files.directory.appendingPathComponent("system.caf"))
        let microphone = try await SpeechTrack(source: .microphone, recording: microphoneRecording,
                                               update: update, failure: failure)
        do {
            let system = try await SpeechTrack(source: .system, recording: systemRecording,
                                               update: update, failure: failure)
            do {
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let capture = try CallAudio(filter: filter, microphone: microphone, system: system,
                                            files: files, microphoneRecording: microphoneRecording,
                                            systemRecording: systemRecording,
                                            failure: failure)
                try await capture.stream.startCapture()
                return capture
            } catch {
                await system.finish(flush: false)
                throw error
            }
        } catch {
            await microphone.finish(flush: false)
            throw error
        }
    }

    private init(filter: SCContentFilter, microphone: SpeechTrack, system: SpeechTrack, files: TakeFiles,
                 microphoneRecording: TrackWriter, systemRecording: TrackWriter,
                 failure: @escaping @Sendable (Error) -> Void) throws {
        self.microphone = microphone
        self.system = system
        self.files = files
        self.microphoneRecording = microphoneRecording
        self.systemRecording = systemRecording
        startedAt = Date()
        receiver = CaptureReceiver(microphone: microphone.input, system: system.input, failure: failure)

        let configuration = SCStreamConfiguration()
        configuration.width = 64
        configuration.height = 64
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.captureMicrophone = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 1
        stream = SCStream(filter: filter, configuration: configuration, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .audio, sampleHandlerQueue: systemQueue)
        try stream.addStreamOutput(receiver, type: .microphone, sampleHandlerQueue: microphoneQueue)
    }

    func stop(flush: Bool = true) async -> RecordedTake {
        try? await stream.stopCapture()
        try? stream.removeStreamOutput(receiver, type: .microphone)
        try? stream.removeStreamOutput(receiver, type: .audio)
        let tracks = [microphoneQueue.sync { microphoneRecording.close() },
                      systemQueue.sync { systemRecording.close() }].compactMap { $0 }
        async let mic: Void = microphone.finish(flush: flush)
        async let output: Void = system.finish(flush: flush)
        _ = await (mic, output)
        return RecordedTake(files: files, tracks: tracks, startedAt: startedAt)
    }
}
