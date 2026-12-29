//
//  Models.swift — 字幕紀錄、收音（螢幕廣播或麥克風）、錄音檔、重播、翻譯
//  （資料格式和辨識引擎在 Shared/CaptionEngine.swift）
//

import Foundation
import Network
import Translation
import AVFoundation
import Speech
import UIKit

struct SessionBlock: Codable, Identifiable {
    let id: String
    var date: Date
    var paragraphs: [Paragraph]
}

/// 畫面上的一句話
struct Line: Identifiable, Equatable {
    let id: String
    let en: String          // 句子文字（英文或中文）
    let stable: Bool        // 已經不會再變動
    let lang: String        // "en" / "zh"
    let session: String
    let paragraphID: Int
    let location: Int       // 在段落文字中的位置
    let length: Int

    var isEnglish: Bool { lang == "en" && CaptionEngine.cjkRatio(en) < 0.3 }
}

enum AudioSource: String {
    case device     // 手機聲音（螢幕廣播）
    case mic        // 麥克風
}

private struct SavedHistory: Codable {
    var blocks: [SessionBlock]
    var clearedSession: String
    var clearedThrough: Int
}

// MARK: - 收音 + 字幕紀錄 + 錄音檔

@MainActor
final class CaptionLink: ObservableObject {
    @Published private(set) var blocks: [SessionBlock] = []
    @Published private(set) var live: TranscriptState?          // 螢幕廣播的狀態
    @Published private(set) var micState: TranscriptState?      // 麥克風的狀態
    @Published private(set) var connected = false
    @Published private(set) var micRunning = false
    @Published private(set) var lastUpdate = Date.distantPast
    @Published private(set) var audioVersion = 0
    @Published var micError: String?

    var config = CaptionConfig(pause: 0.8, threshold: 0.01, locale: "en-US", lang: "en", record: true)

    private var connection: NWConnection?
    private var generation = 0
    private let netQueue = DispatchQueue(label: "LiveCaption.link")
    private var clearedSession = ""
    private var clearedThrough = -1
    private var maxSeen: [String: Int] = [:]
    private var requested = Set<String>()
    private var saveScheduled = false
    /// 這次打開 App 之後才開始的紀錄（首頁只顯示這些，舊的在歷史紀錄）
    @Published private(set) var latestThisRun: String?

    // 麥克風模式
    private let micQueue = DispatchQueue(label: "LiveCaption.mic")
    private var micEngine: CaptionEngine?
    private let audioEngine = AVAudioEngine()

    init() {
        try? FileManager.default.createDirectory(at: Self.audioRoot, withIntermediateDirectories: true)
        load()
    }

    func start() {
        if connection == nil { connect() }
    }

    // MARK: 螢幕廣播：本機連線

    private func connect() {
        generation += 1
        let gen = generation
        requested.removeAll()
        guard let port = NWEndpoint.Port(rawValue: captionPort) else { return }
        let c = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection = c
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.handle(state, gen: gen) }
        }
        c.start(queue: netQueue)
        receive(c, gen: gen, buffer: Data())
    }

    private func handle(_ state: NWConnection.State, gen: Int) {
        guard gen == generation else { return }
        switch state {
        case .ready:
            connected = true
            send(ClientMessage(config: config, want: nil, hold: false))
        case .waiting, .failed, .cancelled:
            connected = false
            connection?.cancel()
            connection = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                Task { @MainActor in
                    guard let self = self, self.generation == gen, self.connection == nil else { return }
                    self.connect()
                }
            }
        default:
            break
        }
    }

    nonisolated private func receive(_ c: NWConnection, gen: Int, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            var buf = buffer
            if let data = data { buf.append(data) }
            var states: [TranscriptState] = []
            var audios: [AudioBlob] = []
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = Data(buf[buf.startIndex..<nl])
                buf = Data(buf[buf.index(after: nl)...])
                if let msg = try? JSONDecoder().decode(ServerMessage.self, from: line) {
                    if let s = msg.state { states.append(s) }
                    if let a = msg.audio { audios.append(a) }
                }
            }
            if !states.isEmpty || !audios.isEmpty {
                Task { @MainActor in
                    for a in audios { self?.storeAudio(a) }
                    for s in states { self?.applyRemote(s, gen: gen) }
                }
            }
            if isComplete || error != nil {
                c.cancel()
                return
            }
            self?.receive(c, gen: gen, buffer: buf)
        }
    }

    private func send(_ msg: ClientMessage) {
        guard let c = connection, connected,
              var data = try? JSONEncoder().encode(msg) else { return }
        data.append(0x0A)
        c.send(content: data, completion: .contentProcessed { _ in })
    }

    func updateConfig(_ cfg: CaptionConfig) {
        config = cfg
        send(ClientMessage(config: cfg, want: nil, hold: nil))
        if let eng = micEngine {
            micQueue.async { eng.apply(cfg) }
        }
    }

    /// 重播原音時暫停收音，避免把重播的聲音又辨識一次
    func setHold(_ on: Bool) {
        send(ClientMessage(config: nil, want: nil, hold: on))
        if let eng = micEngine {
            micQueue.async { eng.hold = on }
        }
    }

    private func applyRemote(_ s: TranscriptState, gen: Int) {
        guard gen == generation else { return }
        live = s
        merge(s)
        // 向擴充功能要還沒拿到的音檔（只有目前這次廣播的才拿得到）
        if let block = blocks.first(where: { $0.id == s.sessionID }) {
            let want = block.paragraphs
                .filter { ($0.hasAudio ?? false) && !hasAudio(session: s.sessionID, id: $0.id) }
                .map(\.id)
                .filter { !requested.contains("\(s.sessionID)-\($0)") }
            if !want.isEmpty {
                want.forEach { requested.insert("\(s.sessionID)-\($0)") }
                send(ClientMessage(config: nil, want: want, hold: nil))
            }
        }
    }

    // MARK: 麥克風模式

    func startMic() async {
        guard !micRunning else { return }
        micError = nil

        let micOK = await AVAudioApplication.requestRecordPermission()
        guard micOK else {
            micError = "麥克風權限被關閉了，請到「設定 > App > 即時字幕」打開「麥克風」。"
            return
        }
        let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else {
            micError = "語音辨識權限被關閉了，請到「設定 > App > 即時字幕」打開。"
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try session.setActive(true)
        } catch {
            micError = "無法使用麥克風：\(error.localizedDescription)"
            return
        }

        let eng = CaptionEngine(queue: micQueue, audioDir: Self.audioRoot)
        eng.sourceLabel = "麥克風 · "
        let cfg = config
        eng.onChange = { [weak self, weak eng] changed in
            guard let eng = eng else { return }
            let snap = eng.snapshot(ids: changed)
            Task { @MainActor in self?.applyLocal(snap) }
        }
        eng.onAudio = { [weak self] _ in
            Task { @MainActor in self?.audioVersion += 1 }
        }
        let startError: String? = await withCheckedContinuation { c in
            micQueue.async {
                eng.apply(cfg)
                c.resume(returning: eng.start())
            }
        }
        if let err = startError {
            micError = err
            return
        }

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            micError = "找不到可用的麥克風"
            micQueue.async { eng.stop() }
            return
        }
        input.removeTap(onBus: 0)
        let queue = micQueue
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            guard let copy = CaptionEngine.copy(buffer) else { return }
            queue.async { eng.feed(pcm: copy) }
        }
        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            micQueue.async { eng.stop() }
            micError = "麥克風啟動失敗：\(error.localizedDescription)"
            return
        }
        micEngine = eng
        micRunning = true
        UIApplication.shared.isIdleTimerDisabled = true   // 使用中不要自動鎖定
    }

    func stopMic() {
        guard micRunning, let eng = micEngine else { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        micQueue.async { eng.stop() }
        micRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            Task { @MainActor in
                self?.micEngine = nil
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    private func applyLocal(_ s: TranscriptState) {
        micState = s
        merge(s)
    }

    // MARK: 合併字幕紀錄（只送有變動的段落）

    private func merge(_ s: TranscriptState) {
        lastUpdate = Date()
        if let m = s.paragraphs.map(\.id).max() {
            maxSeen[s.sessionID] = max(maxSeen[s.sessionID] ?? -1, m)
        }
        let incoming = s.paragraphs.filter { s.sessionID != clearedSession || $0.id > clearedThrough }
        guard !incoming.isEmpty else { return }
        if let i = blocks.firstIndex(where: { $0.id == s.sessionID }) {
            var merged: [Int: Paragraph] = [:]
            for p in blocks[i].paragraphs { merged[p.id] = p }
            for p in incoming { merged[p.id] = p }
            blocks[i].paragraphs = merged.values.sorted { $0.id < $1.id }
        } else {
            blocks.append(SessionBlock(id: s.sessionID, date: Date(), paragraphs: incoming))
            latestThisRun = s.sessionID
        }
        scheduleSave()
    }

    // MARK: 音檔

    static var audioRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("audio", isDirectory: true)
    }

    func audioURL(session: String, id: Int) -> URL {
        Self.audioRoot.appendingPathComponent("\(session)-\(id).m4a")
    }

    func hasAudio(session: String, id: Int) -> Bool {
        FileManager.default.fileExists(atPath: audioURL(session: session, id: id).path)
    }

    private func storeAudio(_ a: AudioBlob) {
        try? a.data.write(to: audioURL(session: a.session, id: a.id), options: .atomic)
        audioVersion += 1
    }

    /// 目前這次廣播還沒傳到 App 的音檔數量
    var missingAudioCount: Int {
        guard let s = live, s.isRunning,
              let block = blocks.first(where: { $0.id == s.sessionID }) else { return 0 }
        return block.paragraphs.filter { ($0.hasAudio ?? false) && !hasAudio(session: s.sessionID, id: $0.id) }.count
    }

    func paragraph(session: String, id: Int) -> Paragraph? {
        blocks.first(where: { $0.id == session })?.paragraphs.first(where: { $0.id == id })
    }

    /// 一句話在段落音檔裡的起訖秒數
    func clip(for line: Line) -> (url: URL, start: Double, end: Double?)? {
        guard hasAudio(session: line.session, id: line.paragraphID) else { return nil }
        let url = audioURL(session: line.session, id: line.paragraphID)
        let range = NSRange(location: line.location, length: line.length)
        if let segs = paragraph(session: line.session, id: line.paragraphID)?.segs {
            let hits = segs.filter {
                NSIntersectionRange(NSRange(location: $0.l, length: $0.n), range).length > 0
            }
            if let first = hits.first, let last = hits.last, last.t + last.d > 0 {
                return (url, first.t, last.t + last.d)
            }
        }
        return (url, 0, nil)   // 沒有時間資訊：播整段
    }

    /// 把畫面上所有句子的音檔接成一個 m4a（寄信用）
    func exportAudio(for lines: [Line]) async -> URL? {
        var seen = Set<String>()
        var urls: [URL] = []
        for l in lines {
            let key = "\(l.session)-\(l.paragraphID)"
            if seen.insert(key).inserted, hasAudio(session: l.session, id: l.paragraphID) {
                urls.append(audioURL(session: l.session, id: l.paragraphID))
            }
        }
        guard !urls.isEmpty else { return nil }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        var cursor = CMTime.zero
        for url in urls {
            let asset = AVURLAsset(url: url)
            guard let src = try? await asset.loadTracks(withMediaType: .audio).first,
                  let duration = try? await asset.load(.duration),
                  duration.seconds > 0 else { continue }
            try? track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: src, at: cursor)
            cursor = cursor + duration
        }
        guard cursor.seconds > 0,
              let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A)
        else { return nil }

        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("即時字幕-\(f.string(from: Date())).m4a")
        try? FileManager.default.removeItem(at: out)
        do {
            try await export.export(to: out, as: .m4a)
            return out
        } catch {
            return nil
        }
    }

    // MARK: 句子

    /// 某一次紀錄的所有句子
    func lines(in sessionID: String?) -> [Line] {
        guard let sessionID = sessionID else { return [] }
        var out: [Line] = []
        for b in blocks where b.id == sessionID {
            for p in b.paragraphs {
                let lang = p.lang ?? "en"
                let parts = Self.sentences(p.text, chinese: lang == "zh")
                for (i, s) in parts.enumerated() {
                    out.append(Line(id: "\(b.id)-\(p.id)-\(i)", en: s.text,
                                    stable: p.isFinal || i < parts.count - 1,
                                    lang: lang, session: b.id, paragraphID: p.id,
                                    location: s.range.location, length: s.range.length))
                }
            }
        }
        return out
    }

    /// 依句號斷句；太長、沒有標點的句子再切成較短的幾行
    static func sentences(_ text: String, chinese: Bool) -> [(text: String, range: NSRange)] {
        let ns = text as NSString
        var raw: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: [.bySentences, .substringNotRequired]) { _, r, _, _ in
            raw.append(r)
        }
        if raw.isEmpty { raw = [NSRange(location: 0, length: ns.length)] }

        var out: [(text: String, range: NSRange)] = []
        for r in raw {
            let pieces = chinese ? splitLongChinese(ns, r) : splitLong(ns, r)
            for piece in pieces {
                let trimmed = trim(ns, piece)
                if trimmed.length > 0 { out.append((text: ns.substring(with: trimmed), range: trimmed)) }
            }
        }
        return out
    }

    private static func trim(_ ns: NSString, _ r: NSRange) -> NSRange {
        var start = r.location
        var end = r.location + r.length
        let ws = CharacterSet.whitespacesAndNewlines
        while start < end, let u = UnicodeScalar(ns.character(at: start)), ws.contains(u) { start += 1 }
        while end > start, let u = UnicodeScalar(ns.character(at: end - 1)), ws.contains(u) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    /// 英文：超過 24 個字就切開，優先在逗號後切，沒有逗號就每 14 個字切一次
    private static func splitLong(_ ns: NSString, _ r: NSRange) -> [NSRange] {
        let text = ns.substring(with: r) as NSString
        var words: [NSRange] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length),
                                 options: [.byWords, .substringNotRequired]) { _, w, _, _ in
            words.append(w)
        }
        guard words.count > 24 else { return [r] }

        var pieces: [NSRange] = []
        var startChar = 0
        var count = 0
        for (i, w) in words.enumerated() {
            count += 1
            let end = w.location + w.length
            let nextIsComma = end < text.length && text.character(at: end) == 44   // ","
            let remaining = words.count - i - 1
            if remaining >= 5 && ((count >= 8 && nextIsComma) || count >= 14) {
                let cut = nextIsComma ? end + 1 : end
                pieces.append(NSRange(location: r.location + startChar, length: cut - startChar))
                startChar = cut
                count = 0
            }
        }
        pieces.append(NSRange(location: r.location + startChar, length: text.length - startChar))
        return pieces
    }

    /// 中文：超過 40 個字就在逗號後切開
    private static func splitLongChinese(_ ns: NSString, _ r: NSRange) -> [NSRange] {
        guard r.length > 40 else { return [r] }
        var pieces: [NSRange] = []
        var start = r.location
        let end = r.location + r.length
        var i = r.location
        while i < end {
            let c = ns.character(at: i)
            if (c == 0xFF0C || c == 44) && i - start >= 15 && end - i > 8 {   // "，" 或 ","
                pieces.append(NSRange(location: start, length: i + 1 - start))
                start = i + 1
            }
            i += 1
        }
        pieces.append(NSRange(location: start, length: end - start))
        return pieces
    }

    // MARK: 清除、存檔

    /// 首頁顯示哪一次紀錄：正在收音的那次，沒有的話就是最近一次
    func currentSessionID(source: AudioSource) -> String? {
        if source == .mic, micRunning, let m = micState { return m.sessionID }
        if source == .device, connected, let l = live, l.isRunning { return l.sessionID }
        return latestThisRun
    }

    /// 首頁清空（紀錄仍保留在歷史紀錄）
    func clearScreen() {
        latestThisRun = nil
    }

    var isLive: Bool { micRunning || (connected && live?.isRunning == true) }

    /// 歷史紀錄（新的在前）
    var sessions: [SessionBlock] {
        blocks.filter { !$0.paragraphs.isEmpty }.reversed()
    }

    func deleteSession(_ id: String) {
        blocks.removeAll { $0.id == id }
        if let files = try? FileManager.default.contentsOfDirectory(at: Self.audioRoot, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix(id + "-") {
                try? FileManager.default.removeItem(at: f)
            }
        }
        if id == live?.sessionID || id == micState?.sessionID {
            clearedSession = id
            clearedThrough = maxSeen[id] ?? -1
        }
        audioVersion += 1
        save()
    }

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("history.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode(SavedHistory.self, from: data) else { return }
        blocks = saved.blocks
        clearedSession = saved.clearedSession
        clearedThrough = saved.clearedThrough
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            Task { @MainActor in
                self?.saveScheduled = false
                self?.save()
            }
        }
    }

    private func save() {
        let saved = SavedHistory(blocks: blocks, clearedSession: clearedSession,
                                 clearedThrough: clearedThrough)
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - 重播某一句原音

@MainActor
final class ClipPlayer: ObservableObject {
    @Published private(set) var playingID: String?
    private var player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?
    var onHold: ((Bool) -> Void)?
    /// 麥克風模式時，音訊工作階段由麥克風負責，不要更動
    var keepSession = false

    func play(lineID: String, url: URL, start: Double, end: Double?) {
        stop()
        do {
            if !keepSession {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try session.setActive(true)
            }
            let p = try AVAudioPlayer(contentsOf: url)
            onHold?(true)
            p.currentTime = max(0, start - 0.15)
            p.play()
            player = p
            playingID = lineID
            let length = (end ?? p.duration) - max(0, start - 0.15) + 0.25
            stopTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.3, length) * 1_000_000_000))
                if !Task.isCancelled { self?.stop() }
            }
        } catch {
            playingID = nil
        }
    }

    func stop() {
        stopTask?.cancel()
        stopTask = nil
        player?.stop()
        player = nil
        if playingID != nil {
            playingID = nil
            if !keepSession {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            // 稍等一下再恢復收音，避免最後一點聲音被收進去
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                Task { @MainActor in
                    if self?.playingID == nil { self?.onHold?(false) }
                }
            }
        }
    }
}

// MARK: - 翻譯（iPhone 內建，離線）

@MainActor
final class Translator: ObservableObject {
    @Published private(set) var cache: [String: String] = [:]
    @Published private(set) var errorText: String?
    /// 翻譯連續失敗時 +1，畫面收到後會重新建立翻譯工作階段
    @Published private(set) var restartToken = 0
    private var failures = 0

    private struct Job {
        let texts: [String]
        let done: (([String: String]) -> Void)?
    }

    private var jobs: [Job] = []
    private var pending = Set<String>()
    private var wake: CheckedContinuation<Void, Never>?

    /// 翻譯整句（已翻過或正在翻的會略過）
    func request(_ texts: [String]) {
        let todo = texts.filter { cache[$0] == nil && !pending.contains($0) }
        guard !todo.isEmpty else { return }
        todo.forEach { pending.insert($0) }
        // 最新的句子先翻
        let firstSentenceJob = jobs.firstIndex(where: { $0.done == nil }) ?? jobs.count
        var chunks: [Job] = []
        stride(from: 0, to: todo.count, by: 6).forEach { start in
            chunks.append(Job(texts: Array(todo[start..<min(start + 6, todo.count)]), done: nil))
        }
        jobs.insert(contentsOf: chunks.reversed(), at: firstSentenceJob)
        wakeUp()
    }

    /// 查單字（插隊優先處理）
    func lookup(_ word: String, done: @escaping (String?) -> Void) {
        if let hit = cache[word] { done(hit); return }
        jobs.insert(Job(texts: [word], done: { done($0[word]) }), at: 0)
        wakeUp()
    }

    private func wakeUp() {
        wake?.resume()
        wake = nil
    }

    func run(session: TranslationSession) async {
        while !Task.isCancelled {
            if jobs.isEmpty {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { c in wake = c }
                } onCancel: {
                    Task { @MainActor in self.wakeUp() }
                }
                continue
            }
            let job = jobs.removeFirst()
            let requests = job.texts.enumerated().map {
                TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
            }
            do {
                let responses = try await session.translations(from: requests)
                var out: [String: String] = [:]
                for r in responses {
                    if let id = r.clientIdentifier, let i = Int(id), i < job.texts.count {
                        out[job.texts[i]] = r.targetText
                    }
                }
                for (k, v) in out { cache[k] = v }
                job.texts.forEach { pending.remove($0) }
                errorText = nil
                failures = 0
                job.done?(out)
            } catch {
                errorText = "翻譯暫時失敗，正在重新啟動…"
                job.texts.forEach { pending.remove($0) }
                job.done?([:])
                failures += 1
                if failures >= 2 {
                    failures = 0
                    restartToken += 1     // 讓畫面重新建立翻譯工作階段
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}
