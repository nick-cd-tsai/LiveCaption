//
//  Shadowing.swift — 跟讀練習
//  先聽原音或標準發音 → 自己唸一次 → 用語音辨識比對，唸對的字綠色、漏掉或唸錯的紅色
//

import SwiftUI
import AVFoundation
import Speech

@MainActor
final class ShadowCoach: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var heard = ""
    @Published private(set) var marks: [(word: String, ok: Bool)] = []
    @Published private(set) var score: Int?
    @Published private(set) var errorText: String?
    @Published private(set) var hasTake = false

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var file: AVAudioFile?
    private var player: AVAudioPlayer?
    private let synth = AVSpeechSynthesizer()
    private var target = ""
    private let takeURL = FileManager.default.temporaryDirectory.appendingPathComponent("shadow-take.caf")

    func start(target: String, locale: String) async {
        guard !recording else { return }
        self.target = target
        heard = ""
        marks = []
        score = nil
        errorText = nil
        player?.stop()
        synth.stopSpeaking(at: .immediate)

        guard await AVAudioApplication.requestRecordPermission() else {
            errorText = "麥克風權限被關閉了，請到「設定 > App > 即時字幕」打開「麥克風」。"
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)) else {
            errorText = "不支援這個辨識語言"
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
        } catch {
            errorText = "無法使用麥克風：\(error.localizedDescription)"
            return
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, _ in
            let text = result?.bestTranscription.formattedString
            Task { @MainActor in
                if let text = text { self?.heard = text }
            }
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            errorText = "找不到可用的麥克風"
            return
        }
        try? FileManager.default.removeItem(at: takeURL)
        let f = try? AVAudioFile(forWriting: takeURL, settings: format.settings)
        file = f
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            req.append(buffer)
            try? f?.write(from: buffer)
        }
        do {
            engine.prepare()
            try engine.start()
            recording = true
        } catch {
            input.removeTap(onBus: 0)
            errorText = "麥克風啟動失敗：\(error.localizedDescription)"
        }
    }

    func stop() {
        guard recording else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        request?.endAudio()
        recording = false
        file = nil
        hasTake = true
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)   // 等最後的辨識結果
            evaluate()
            task = nil
            request = nil
        }
    }

    func cancel() {
        if recording {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            request?.endAudio()
            recording = false
        }
        task?.cancel()
        player?.stop()
        synth.stopSpeaking(at: .immediate)
    }

    func playTake() {
        guard hasTake, let p = try? AVAudioPlayer(contentsOf: takeURL) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        player = p
        p.play()
    }

    func speak(_ text: String) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        u.rate = 0.45
        synth.speak(u)
    }

    // MARK: 比對（找出最長共同子序列，標記唸到的字）

    private func evaluate() {
        let targetWords = Self.words(target)
        let heardWords = Self.words(heard).map { $0.lowercased() }
        let t = targetWords.map { $0.lowercased() }
        guard !t.isEmpty else { return }
        let n = t.count, m = heardWords.count
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    dp[i][j] = t[i] == heardWords[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        var ok = Array(repeating: false, count: n)
        var i = 0, j = 0
        while i < n && j < m {
            if t[i] == heardWords[j] { ok[i] = true; i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { i += 1 }
            else { j += 1 }
        }
        marks = zip(targetWords, ok).map { (word: $0.0, ok: $0.1) }
        score = Int((Double(ok.filter { $0 }.count) / Double(n) * 100).rounded())
    }

    static func words(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'’")).inverted)
            .map { $0.replacingOccurrences(of: "’", with: "'") }
            .filter { !$0.isEmpty }
    }
}

struct ShadowSheet: View {
    let line: Line
    let translation: String?
    let clip: (url: URL, start: Double, end: Double?)?
    let locale: String
    let blocked: Bool          // 麥克風模式收音中，不能同時跟讀
    @ObservedObject var player: ClipPlayer
    @StateObject private var coach = ShadowCoach()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        if coach.marks.isEmpty {
                            Text(line.en).font(.title3.weight(.semibold))
                        } else {
                            Text(markedText).font(.title3.weight(.semibold))
                        }
                        if let zh = translation {
                            Text(zh).foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 10) {
                        if let clip = clip {
                            Button {
                                player.play(lineID: line.id, url: clip.url, start: clip.start, end: clip.end)
                            } label: {
                                Label("聽原音", systemImage: "play.circle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                        Button {
                            coach.speak(line.en)
                        } label: {
                            Label("標準發音", systemImage: "speaker.wave.2").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.large)

                    if blocked {
                        Text("麥克風模式正在收音，請先停止收音再做跟讀練習。")
                            .foregroundStyle(.orange)
                    } else {
                        Button {
                            if coach.recording {
                                coach.stop()
                            } else {
                                player.stop()
                                Task { await coach.start(target: line.en, locale: locale) }
                            }
                        } label: {
                            Label(coach.recording ? "唸完了，停止" : "換我唸",
                                  systemImage: coach.recording ? "stop.circle.fill" : "mic.circle.fill")
                                .font(.title3.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 56)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(coach.recording ? .red : .accentColor)
                    }

                    if coach.recording {
                        Text(coach.heard.isEmpty ? "請開始唸…" : coach.heard)
                            .foregroundStyle(.secondary)
                    }

                    if let score = coach.score {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(score) 分")
                                .font(.system(size: 44, weight: .bold))
                                .foregroundStyle(score >= 80 ? .green : (score >= 50 ? .orange : .red))
                            Text("綠色是唸對的字，紅色是漏掉或被聽成別的字。")
                                .font(.footnote).foregroundStyle(.secondary)
                            Text("辨識結果：\(coach.heard.isEmpty ? "（沒有聽到）" : coach.heard)")
                                .font(.callout)
                            HStack(spacing: 10) {
                                Button {
                                    coach.playTake()
                                } label: {
                                    Label("聽我的錄音", systemImage: "person.wave.2").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                Button {
                                    Task { await coach.start(target: line.en, locale: locale) }
                                } label: {
                                    Label("再試一次", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .disabled(blocked)
                            }
                            .controlSize(.large)
                        }
                    }

                    if let err = coach.errorText {
                        Text(err).foregroundStyle(.red)
                    }
                }
                .padding()
            }
            .navigationTitle("跟讀練習")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onDisappear {
            coach.cancel()
            player.stop()
        }
    }

    private var markedText: AttributedString {
        var out = AttributedString()
        for (i, m) in coach.marks.enumerated() {
            var w = AttributedString(m.word)
            w.foregroundColor = m.ok ? Color.green : Color.red
            out += w
            if i < coach.marks.count - 1 { out += AttributedString(" ") }
        }
        return out
    }
}
