@preconcurrency import AVFoundation
@preconcurrency import Speech
import Observation

@MainActor
@Observable
final class VoiceLookup {
    private(set) var listening = false
    var message = ""
    private let engine = AVAudioEngine()
    private let speaker = AVSpeechSynthesizer()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var timer: Task<Void, Never>?
    private var transcript = ""
    private var installingTap = false
    private var starting = false
    private var sessionID = UUID()

    func start(onPhrase: @escaping (String) -> Void) async {
        guard !starting && !listening else { return }
        starting = true
        defer { starting = false }
        let authorization = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard authorization == .authorized, await AVAudioApplication.requestRecordPermission(),
              let recognizer, recognizer.isAvailable else {
            message = "Распознавание речи недоступно. Проверь доступ к микрофону и распознаванию речи."
            return
        }

        speaker.stopSpeaking(at: .immediate)
        transcript = ""
        let id = UUID()
        sessionID = id
        let input = engine.inputNode
        let audioRequest = SFSpeechAudioBufferRecognitionRequest()
        audioRequest.shouldReportPartialResults = true
        audioRequest.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request = audioRequest
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                stop()
                message = "Микрофон не передаёт звук."
                return
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                audioRequest.append(buffer)
            }
            installingTap = true
            engine.prepare()
            try engine.start()
            listening = true
            message = "Слушаю…"
            recognition = recognizer.recognitionTask(with: audioRequest) { [weak self] result, error in
                let phrase = result?.bestTranscription.formattedString
                let done = result?.isFinal == true || error != nil
                Task { @MainActor in
                    guard let self, self.listening, self.sessionID == id else { return }
                    if let phrase {
                        self.transcript = phrase
                        self.message = phrase
                    }
                    if done { self.finish(onPhrase: onPhrase) }
                }
            }
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(7))
                guard !Task.isCancelled else { return }
                self?.finish(onPhrase: onPhrase)
            }
        } catch {
            stop()
            message = "Не удалось запустить микрофон: \(error.localizedDescription)"
        }
    }

    func finish(onPhrase: (String) -> Void) {
        guard listening else { return }
        stop()
        onPhrase(transcript)
    }

    private func stop() {
        listening = false
        timer?.cancel()
        timer = nil
        engine.stop()
        if installingTap {
            engine.inputNode.removeTap(onBus: 0)
            installingTap = false
        }
        request?.endAudio()
        recognition?.cancel()
        recognition = nil
        request = nil
    }

    func say(_ text: String) {
        message = text
        let utterance = AVSpeechUtterance(string: text.replacingOccurrences(of: " ед.", with: " единиц"))
        utterance.voice = AVSpeechSynthesisVoice(language: "ru-RU")
        speaker.speak(utterance)
    }

    static func cellAddress(in phrase: String) -> String? {
        let words = phrase.lowercased().split { !$0.isLetter && !$0.isNumber }
        let numbers = ["один": "1", "одна": "1", "два": "2", "две": "2", "три": "3",
                       "четыре": "4", "пять": "5", "шесть": "6", "семь": "7", "восемь": "8",
                       "девять": "9", "десять": "10", "одиннадцать": "11", "двенадцать": "12",
                       "тринадцать": "13", "четырнадцать": "14", "пятнадцать": "15",
                       "шестнадцать": "16", "семнадцать": "17", "восемнадцать": "18",
                       "девятнадцать": "19", "двадцать": "20"]
        let normalized = words.map { numbers[String($0)] ?? String($0) }.joined(separator: " ")
        guard let token = normalized.range(
            of: #"(?<![\p{L}\d])[aаbбв](?:\s*[- ]\s*|(?=\d))\d+\s+\d+(?![\p{L}\d])"#,
            options: .regularExpression
        ) else { return nil }
        let parts = normalized[token].split(whereSeparator: \.isWhitespace)
        let compact = parts.joined(separator: " ")
        let zone = "aа".contains(compact.first!) ? "A" : "B"
        let digits = compact.dropFirst().split(whereSeparator: \.isWhitespace)
        guard digits.count == 2 else { return nil }
        return "\(zone)-\(digits[0])-\(digits[1])"
    }
}
