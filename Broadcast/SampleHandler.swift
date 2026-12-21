//
//  SampleHandler.swift  — 螢幕廣播擴充功能
//
//  在背景接收 iPhone 其他 App 播放的聲音（ReplayKit audioApp），
//  用系統語音辨識轉成英文；偵測到停頓就開新段落；
//  透過手機內部的本機連線（127.0.0.1）把結果傳給主 App。
//

import ReplayKit
import Speech
import CoreMedia
import AudioToolbox
import Network

// MARK: - 共用資料格式（主 App 裡也有一份一樣的）

struct Paragraph: Codable, Identifiable, Equatable {
    let id: Int
    var text: String
    var isFinal: Bool
}

struct TranscriptState: Codable {
    var sessionID: String
    var isRunning: Bool
    var status: String
    var paragraphs: [Paragraph]
    var level: Float
}

struct CaptionConfig: Codable {
    var pause: Double
    var threshold: Double
    var locale: String
}

let captionPort: NWEndpoint.Port = 47321

// MARK: - 連到主 App 的用戶端

final class Client {
    let connection: NWConnection
    var sending = false
    var dirty = false
    var buffer = Data()
    init(_ c: NWConnection) { connection = c }
}

// MARK: - 廣播處理

final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {

    private let queue = DispatchQueue(label: "LiveCaption.broadcast")
    private var timer: DispatchSourceTimer?
    private var listener: NWListener?
    private var clients: [Client] = []

    private var recognizer: SFSpeechRecognizer?
    private var localeID = "en-US"
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var tasks: [Int: SFSpeechRecognitionTask] = [:]

    private var currentID = -1
    private var nextID = 0
    private var paragraphs: [Paragraph] = []
    private let sessionID = UUID().uuidString
    private var status = "準備中"
    private var running = false
    private var level: Float = 0

    // 換段偵測
    private var lastVoice: TimeInterval = 0
    private var paragraphStart: TimeInterval = 0
    private var heardSound = false
    private var pauseSeconds = 0.8
    private var threshold: Float = 0.01
    private let softMaxSeconds = 40.0
    private let hardMaxSeconds = 80.0

    private var lastSend: TimeInterval = 0
    private var sendScheduled = false

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: ReplayKit 回呼

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        queue.async { self.setUp() }
    }

    override func broadcastPaused() {
        queue.async { self.status = "已暫停"; self.push(force: true) }
    }

    override func broadcastResumed() {
        queue.async { self.status = "收聽中"; self.push(force: true) }
    }

    override func broadcastFinished() {
        queue.sync {
            timer?.cancel()
            timer = nil
            request?.endAudio()
            request = nil
            running = false
            status = "已停止"
            push(force: true)
        }
        Thread.sleep(forTimeInterval: 0.3)
        queue.sync {
            listener?.cancel()
            clients.forEach { $0.connection.cancel() }
            clients.removeAll()
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }
        queue.async { self.handleAudio(sampleBuffer) }
    }

    // MARK: 初始化

    private func setUp() {
        startServer()

        let auth = SFSpeechRecognizer.authorizationStatus()
        if auth == .denied || auth == .restricted {
            fail("語音辨識權限被關閉了，請到「設定 > App > 即時字幕」打開。")
            return
        }
        if auth == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in }
        }

        guard makeRecognizer() else { return }
        running = true

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        push(force: true)
    }

    @discardableResult
    private func makeRecognizer() -> Bool {
        guard let r = SFSpeechRecognizer(locale: Locale(identifier: localeID)) else {
            fail("不支援這個辨識語言：\(localeID)")
            return false
        }
        r.queue = OperationQueue()
        recognizer = r
        status = r.supportsOnDeviceRecognition ? "收聽中（離線辨識）" : "收聽中（線上辨識）"
        return true
    }

    private func fail(_ message: String) {
        status = message
        running = false
        push(force: true)
        let error = NSError(domain: "LiveCaption", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: message])
        queue.asyncAfter(deadline: .now() + 0.5) {
            self.finishBroadcastWithError(error)
        }
    }

    // MARK: 本機連線伺服器

    private func startServer() {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: captionPort)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let err) = state {
                    self?.status = "本機連線失敗：\(err.localizedDescription)"
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            status = "無法建立本機連線：\(error.localizedDescription)"
        }
    }

    private func accept(_ conn: NWConnection) {
        let client = Client(conn)
        clients.append(client)
        conn.stateUpdateHandler = { [weak self, weak client] state in
            guard let self = self, let client = client else { return }
            switch state {
            case .ready:
                self.send(to: client)
            case .failed, .cancelled:
                self.clients.removeAll { $0 === client }
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive(client)
    }

    private func receive(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self, weak client] data, _, isComplete, error in
            guard let self = self, let client = client else { return }
            if let data = data { client.buffer.append(data) }
            while let nl = client.buffer.firstIndex(of: 0x0A) {
                let line = Data(client.buffer[client.buffer.startIndex..<nl])
                client.buffer = Data(client.buffer[client.buffer.index(after: nl)...])
                self.applyConfig(line)
            }
            if isComplete || error != nil {
                client.connection.cancel()
                return
            }
            self.receive(client)
        }
    }

    private func applyConfig(_ data: Data) {
        guard let cfg = try? JSONDecoder().decode(CaptionConfig.self, from: data) else { return }
        if cfg.pause > 0 { pauseSeconds = cfg.pause }
        if cfg.threshold > 0 { threshold = Float(cfg.threshold) }
        if !cfg.locale.isEmpty && cfg.locale != localeID {
            localeID = cfg.locale
            if running {
                endParagraph()
                makeRecognizer()
            }
        }
    }

    /// 把目前狀態送給所有連上的主 App（每 0.15 秒最多一次）
    private func push(force: Bool = false) {
        let t = now
        if !force && t - lastSend < 0.15 {
            if !sendScheduled {
                sendScheduled = true
                queue.asyncAfter(deadline: .now() + 0.15) {
                    self.sendScheduled = false
                    self.push(force: true)
                }
            }
            return
        }
        lastSend = t
        clients.forEach { send(to: $0) }
    }

    private func send(to client: Client) {
        guard case .ready = client.connection.state else { return }
        if client.sending { client.dirty = true; return }   // 上一筆還沒送完：只記號，不堆積
        let state = TranscriptState(sessionID: sessionID, isRunning: running, status: status,
                                    paragraphs: paragraphs, level: level)
        guard var data = try? JSONEncoder().encode(state) else { return }
        data.append(0x0A)
        client.sending = true
        client.connection.send(content: data, completion: .contentProcessed { [weak self, weak client] _ in
            guard let self = self, let client = client else { return }
            client.sending = false
            if client.dirty {
                client.dirty = false
                self.send(to: client)
            }
        })
    }

    // MARK: 音訊處理

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard running, let recognizer = recognizer else { return }
        let t = now
        if request == nil { startParagraph(with: recognizer, at: t) }

        let rms = Self.rms(of: sampleBuffer)
        level = min(1, rms * 6)
        if rms > threshold {
            lastVoice = t
            heardSound = true
        }
        request?.appendAudioSampleBuffer(sampleBuffer)
        checkForBreak(at: t)
    }

    private func tick() {
        level *= 0.6
        checkForBreak(at: now)
        push()
    }

    private func checkForBreak(at t: TimeInterval) {
        guard request != nil, heardSound else { return }
        let silent = t - lastVoice
        let age = t - paragraphStart
        if silent >= pauseSeconds
            || (age >= softMaxSeconds && silent >= 0.25)
            || age >= hardMaxSeconds {
            endParagraph()
        }
    }

    // MARK: 段落 = 一次辨識工作

    private func startParagraph(with recognizer: SFSpeechRecognizer, at t: TimeInterval) {
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }

        let pid = nextID
        nextID += 1
        currentID = pid
        request = req
        paragraphStart = t
        lastVoice = t
        heardSound = false

        tasks[pid] = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            let message = error?.localizedDescription
            self?.queue.async {
                self?.update(pid: pid, text: text, isFinal: isFinal, failed: failed, message: message)
            }
        }
    }

    private func endParagraph() {
        request?.endAudio()
        request = nil
        if let i = paragraphs.firstIndex(where: { $0.id == currentID }) {
            paragraphs[i].isFinal = true
        }
        push(force: true)
    }

    private func update(pid: Int, text: String?, isFinal: Bool, failed: Bool, message: String?) {
        if let text = text, !text.isEmpty {
            if let i = paragraphs.firstIndex(where: { $0.id == pid }) {
                paragraphs[i].text = text
            } else {
                paragraphs.append(Paragraph(id: pid, text: text, isFinal: false))
                paragraphs.sort { $0.id < $1.id }
                if paragraphs.count > 400 {
                    paragraphs.removeFirst(paragraphs.count - 400)
                }
            }
        }
        if isFinal || failed {
            if let i = paragraphs.firstIndex(where: { $0.id == pid }) {
                paragraphs[i].isFinal = true
            }
            tasks[pid] = nil
            if pid == currentID, request != nil {
                request?.endAudio()
                request = nil
            }
            // 授權類錯誤要讓使用者看到
            if failed, let message = message, paragraphs.isEmpty,
               SFSpeechRecognizer.authorizationStatus() != .authorized {
                status = "語音辨識無法使用：\(message)。請先打開主 App 允許語音辨識。"
            }
        }
        push()
    }

    // MARK: 音量（RMS）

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
