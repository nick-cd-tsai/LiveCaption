//
//  CaptionEngine.swift — 主 App 和廣播擴充功能共用
//
//  負責：語音辨識（英文／中文／中英混合）、停頓換段、每段錄成一個音檔。
//  輸入可以是螢幕廣播的聲音（CMSampleBuffer），也可以是麥克風（AVAudioPCMBuffer）。
//  所有狀態都在 queue 上處理。
//

import Foundation
import Speech
import AVFoundation
import CoreMedia
import AudioToolbox

// MARK: - 共用資料格式

struct Seg: Codable, Equatable {
    var l: Int      // 在段落文字中的位置
    var n: Int      // 長度
    var t: Double   // 開始秒數（相對於段落音檔開頭）
    var d: Double   // 持續秒數
}

struct Paragraph: Codable, Identifiable, Equatable {
    let id: Int
    var text: String
    var isFinal: Bool
    var hasAudio: Bool?
    var segs: [Seg]?
    var lang: String?        // "en" 或 "zh"
}

struct TranscriptState: Codable {
    var sessionID: String
    var isRunning: Bool
    var status: String
    var paragraphs: [Paragraph]   // 只包含有變動的段落
    var level: Float
}

struct AudioBlob: Codable {
    var session: String
    var id: Int
    var data: Data
}

struct ServerMessage: Codable {
    var state: TranscriptState?
    var audio: AudioBlob?
}

struct CaptionConfig: Codable, Equatable {
    var pause: Double
    var threshold: Double
    var locale: String          // 英文口音，例如 en-US
    var lang: String?           // "en" / "zh" / "mixed"
    var record: Bool?
}

struct ClientMessage: Codable {
    var config: CaptionConfig?
    var want: [Int]?
    var hold: Bool?
}

let captionPort: UInt16 = 47321

// MARK: - 辨識引擎

final class CaptionEngine {

    let sessionID: String
    let queue: DispatchQueue
    let audioDir: URL

    /// 段落有變動時呼叫（在 queue 上）。參數是變動的段落 id；空陣列代表只有音量或狀態變了
    var onChange: (([Int]) -> Void)?
    /// 某段音檔寫完時呼叫（在 queue 上）
    var onAudio: ((Int) -> Void)?

    private(set) var paragraphs: [Paragraph] = []
    private(set) var status = "準備中"
    private(set) var running = false
    private(set) var level: Float = 0
    var hold = false
    var sourceLabel = ""

    // 設定
    private(set) var config = CaptionConfig(pause: 0.8, threshold: 0.01, locale: "en-US",
                                            lang: "en", record: true)

    private final class Track {
        let lang: String
        let request: SFSpeechAudioBufferRecognitionRequest
        var task: SFSpeechRecognitionTask?
        var text = ""
        var done = false
        var segs: [Seg]?
        var confidence: Double = 0
        init(lang: String, request: SFSpeechAudioBufferRecognitionRequest) {
            self.lang = lang
            self.request = request
        }
    }

    private var recognizers: [String: SFSpeechRecognizer] = [:]
    private var tracks: [Int: [Track]] = [:]      // 每段的辨識工作（中英混合時有兩個）
    private var currentID = -1
    private var nextID = 0
    private var isOpen = false                       // 目前段落是否還在收音
    private var stickyLang = "en"                  // 中英混合時，結果出來前先顯示哪個

    private var lastVoice: TimeInterval = 0
    private var paragraphStart: TimeInterval = 0
    private var heardSound = false
    private let softMaxSeconds = 30.0
    private let hardMaxSeconds = 55.0

    private var audioFile: AVAudioFile?
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var recordingBroken = false
    private var audioClosed = Set<Int>()

    private var timer: DispatchSourceTimer?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(sessionID: String = UUID().uuidString, queue: DispatchQueue, audioDir: URL) {
        self.sessionID = sessionID
        self.queue = queue
        self.audioDir = audioDir
        try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
    }

    func audioURL(id: Int) -> URL {
        audioDir.appendingPathComponent("\(sessionID)-\(id).m4a")
    }

    // MARK: 開始／停止

    /// 開始辨識。失敗時回傳錯誤訊息
    func start() -> String? {
        let auth = SFSpeechRecognizer.authorizationStatus()
        if auth == .denied || auth == .restricted {
            status = "語音辨識權限被關閉了，請到「設定 > App > 即時字幕」打開。"
            return status
        }
        if let err = makeRecognizers() {
            status = err
            return err
        }
        running = true
        updateStatus()

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        onChange?([])
        return nil
    }

    func stop() {
        timer?.cancel()
        timer = nil
        endParagraph()
        running = false
        status = "已停止"
        onChange?([])
    }

    func fail(_ message: String) {
        status = message
        running = false
        onChange?([])
    }

    func apply(_ cfg: CaptionConfig) {
        let old = config
        config = cfg
        if running && (old.locale != cfg.locale || (old.lang ?? "en") != (cfg.lang ?? "en")) {
            endParagraph()
            if let err = makeRecognizers() { status = err }
        }
        if running { updateStatus() }
        onChange?([])
    }

    private var activeLangs: [String] {
        switch config.lang ?? "en" {
        case "zh": return ["zh"]
        case "mixed": return ["en", "zh"]
        default: return ["en"]
        }
    }

    private func makeRecognizers() -> String? {
        recognizers.removeAll()
        for lang in activeLangs {
            let id = lang == "zh" ? "zh-TW" : config.locale
            guard let r = SFSpeechRecognizer(locale: Locale(identifier: id)) else {
                return "不支援這個辨識語言：\(id)"
            }
            r.queue = OperationQueue()
            recognizers[lang] = r
        }
        return nil
    }

    private func updateStatus() {
        let langName: String
        switch config.lang ?? "en" {
        case "zh": langName = "中文"
        case "mixed": langName = "中英混合"
        default: langName = "英文"
        }
        let rec = (config.record ?? true) && !recordingBroken ? "錄音中" : "不錄音"
        status = "收聽中 · \(sourceLabel)\(langName) · \(rec)"
    }

    // MARK: 輸入：螢幕廣播

    func feed(sampleBuffer: CMSampleBuffer) {
        guard running, !hold else { return }
        let rms = Self.rms(of: sampleBuffer)
        beginFeed(rms: rms)
        tracks[currentID]?.forEach { $0.request.appendAudioSampleBuffer(sampleBuffer) }
        if let pcm = Self.pcmBuffer(from: sampleBuffer) { record(pcm) }
        checkForBreak(at: now)
    }

    // MARK: 輸入：麥克風

    func feed(pcm: AVAudioPCMBuffer) {
        guard running, !hold else { return }
        let rms = Self.rms(of: pcm)
        beginFeed(rms: rms)
        tracks[currentID]?.forEach { $0.request.append(pcm) }
        record(pcm)
        checkForBreak(at: now)
    }

    private func beginFeed(rms: Float) {
        let t = now
        if !isOpen { startParagraph(at: t) }
        let db = 20 * log10(max(rms, 0.00001))
        level = max(level, min(1, max(0, (db + 50) / 45)))
        if rms > Float(config.threshold) {
            lastVoice = t
            heardSound = true
        }
    }

    private func tick() {
        level *= 0.5
        checkForBreak(at: now)
        onChange?([])
    }

    private func checkForBreak(at t: TimeInterval) {
        guard isOpen, heardSound else { return }
        let silent = t - lastVoice
        let age = t - paragraphStart
        if silent >= config.pause
            || (age >= softMaxSeconds && silent >= 0.2)
            || age >= hardMaxSeconds {
            endParagraph()
        }
    }

    // MARK: 段落

    private func startParagraph(at t: TimeInterval) {
        let pid = nextID
        nextID += 1
        currentID = pid
        isOpen = true
        paragraphStart = t
        lastVoice = t
        heardSound = false
        openAudioFile(id: pid)

        var list: [Track] = []
        for lang in activeLangs {
            guard let r = recognizers[lang] else { continue }
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            req.addsPunctuation = true
            req.taskHint = .dictation
            if r.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
            let track = Track(lang: lang, request: req)
            track.task = r.recognitionTask(with: req) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                var segs: [Seg]?
                var confidence: Double = 0
                if isFinal, let res = result {
                    let s = res.bestTranscription.segments
                    segs = s.map { Seg(l: $0.substringRange.location, n: $0.substringRange.length,
                                       t: $0.timestamp, d: $0.duration) }
                    if !s.isEmpty {
                        confidence = s.map { Double($0.confidence) }.reduce(0, +) / Double(s.count)
                    }
                }
                let failed = error != nil
                self?.queue.async {
                    self?.update(pid: pid, lang: lang, text: text, isFinal: isFinal,
                                 segs: segs, confidence: confidence, failed: failed)
                }
            }
            list.append(track)
        }
        tracks[pid] = list
    }

    private func endParagraph() {
        guard isOpen else { return }
        isOpen = false
        tracks[currentID]?.forEach { $0.request.endAudio() }
        let closedID = currentID
        let recorded = closeAudioFile()
        if recorded { audioClosed.insert(closedID) }
        if let i = paragraphs.firstIndex(where: { $0.id == closedID }) {
            paragraphs[i].isFinal = true
            if recorded { paragraphs[i].hasAudio = true }
            onChange?([closedID])
        }
        if recorded { onAudio?(closedID) }
    }

    private func update(pid: Int, lang: String, text: String?, isFinal: Bool,
                        segs: [Seg]?, confidence: Double, failed: Bool) {
        guard let list = tracks[pid], let track = list.first(where: { $0.lang == lang }) else { return }
        if let text = text, !text.isEmpty { track.text = text }
        if let segs = segs { track.segs = segs; track.confidence = confidence }
        if isFinal || failed { track.done = true }

        // 選出要顯示的結果
        let chosen = choose(list)
        if !chosen.text.isEmpty {
            if let i = paragraphs.firstIndex(where: { $0.id == pid }) {
                paragraphs[i].text = chosen.text
                paragraphs[i].lang = chosen.lang
                paragraphs[i].segs = chosen.segs
            } else {
                let p = Paragraph(id: pid, text: chosen.text, isFinal: !(isOpen && pid == currentID),
                                  hasAudio: audioClosed.contains(pid) ? true : nil,
                                  segs: chosen.segs, lang: chosen.lang)
                paragraphs.append(p)
                paragraphs.sort { $0.id < $1.id }
                if paragraphs.count > 400 { paragraphs.removeFirst(paragraphs.count - 400) }
                if audioClosed.contains(pid) { onAudio?(pid) }
            }
        }

        if list.allSatisfy({ $0.done }) {
            if list.count > 1 { stickyLang = chosen.lang }
            list.forEach { $0.task = nil }
            tracks[pid] = nil
            if pid == currentID && isOpen { endParagraph() }   // 辨識意外結束：下一段聲音進來會重開
        }
        onChange?([pid])
    }

    /// 中英混合：兩邊都完成後比信心分數；還沒完成前先顯示上一段選中的語言
    private func choose(_ list: [Track]) -> (text: String, lang: String, segs: [Seg]?) {
        if list.count == 1 {
            let t = list[0]
            return (t.text, t.lang, t.segs)
        }
        let en = list.first { $0.lang == "en" }
        let zh = list.first { $0.lang == "zh" }
        guard let e = en, let z = zh else {
            let t = list[0]
            return (t.text, t.lang, t.segs)
        }
        if e.done && z.done {
            var zhScore = z.confidence
            if Self.cjkRatio(z.text) < 0.3 { zhScore -= 0.3 }   // 中文辨識結果幾乎沒有中文字 → 可能是英文
            if e.text.isEmpty { return (z.text, "zh", z.segs) }
            if z.text.isEmpty { return (e.text, "en", e.segs) }
            return zhScore > e.confidence ? (z.text, "zh", z.segs) : (e.text, "en", e.segs)
        }
        let first = stickyLang == "zh" ? z : e
        let second = stickyLang == "zh" ? e : z
        if !first.text.isEmpty { return (first.text, first.lang, first.segs) }
        return (second.text, second.lang, second.segs)
    }

    static func cjkRatio(_ s: String) -> Double {
        let letters = s.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return 0 }
        let cjk = letters.filter { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
        return Double(cjk.count) / Double(letters.count)
    }

    func snapshot(ids: [Int]?) -> TranscriptState {
        let list: [Paragraph]
        if let ids = ids {
            let set = Set(ids)
            list = paragraphs.filter { set.contains($0.id) }
        } else {
            list = paragraphs
        }
        return TranscriptState(sessionID: sessionID, isRunning: running, status: status,
                               paragraphs: list, level: level)
    }

    // MARK: 錄音（每段一個 m4a，人聲用的低位元率）

    private func openAudioFile(id: Int) {
        audioFile = nil
        converter = nil
        converterInput = nil
        guard (config.record ?? true), !recordingBroken else { return }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 24000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32000
        ]
        do {
            audioFile = try AVAudioFile(forWriting: audioURL(id: id), settings: settings,
                                        commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            recordingBroken = true
            updateStatus()
        }
    }

    /// 關閉目前的音檔；有錄到東西就回傳 true
    private func closeAudioFile() -> Bool {
        let had = audioFile != nil && (audioFile?.length ?? 0) > 0
        audioFile = nil      // 釋放時會自動寫完檔案
        converter = nil
        converterInput = nil
        return had
    }

    private func record(_ input: AVAudioPCMBuffer) {
        guard let file = audioFile else { return }
        if converter == nil || converterInput != input.format {
            converter = AVAudioConverter(from: input.format, to: file.processingFormat)
            converterInput = input.format
        }
        guard let conv = converter else { return }
        let ratio = file.processingFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        conv.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return input
        }
        if output.frameLength > 0 {
            try? file.write(from: output)
        }
    }

    // MARK: 工具

    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let fd = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return nil }
        var asbd = asbdPointer.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    /// 複製一份麥克風的緩衝區（系統會重複使用原本那份）
    static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let out = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        out.frameLength = b.frameLength
        let src = UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList)
        let dst = UnsafeMutableAudioBufferListPointer(out.mutableAudioBufferList)
        for (s, d) in zip(src, dst) {
            if let sp = s.mData, let dp = d.mData {
                memcpy(dp, sp, Int(min(s.mDataByteSize, d.mDataByteSize)))
            }
        }
        return out
    }

    static func rms(of b: AVAudioPCMBuffer) -> Float {
        guard let ch = b.floatChannelData, b.frameLength > 0 else { return 0 }
        let n = Int(b.frameLength)
        var sum: Float = 0
        var i = 0
        while i < n {
            let v = ch[0][i]
            sum += v * v
            i += 2
        }
        return (sum / Float((n + 1) / 2)).squareRoot()
    }

    static func rms(of sampleBuffer: CMSampleBuffer) -> Float {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(format),
              let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return 0 }
        let asbd = asbdPointer.pointee

        var length = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length,
                                          totalLengthOut: nil,
                                          dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
              let ptr = dataPointer, length > 0 else { return 0 }

        let raw = UnsafeRawPointer(ptr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        var sum: Double = 0
        var n = 0

        if isFloat && asbd.mBitsPerChannel == 32 {
            let count = length / 4
            let p = raw.assumingMemoryBound(to: Float32.self)
            for i in stride(from: 0, to: count, by: 2) {
                let v = Double(p[i]); sum += v * v; n += 1
            }
        } else if asbd.mBitsPerChannel == 16 {
            let count = length / 2
            let p = raw.assumingMemoryBound(to: Int16.self)
            for i in stride(from: 0, to: count, by: 2) {
                let s = isBigEndian ? Int16(bigEndian: p[i]) : p[i]
                let v = Double(s) / 32768.0
                sum += v * v; n += 1
            }
        }
        return n > 0 ? Float((sum / Double(n)).squareRoot()) : 0
    }
}
