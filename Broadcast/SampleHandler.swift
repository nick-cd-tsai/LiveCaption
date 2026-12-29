//
//  SampleHandler.swift  — 螢幕廣播擴充功能
//
//  接收 iPhone 其他 App 播放的聲音（ReplayKit audioApp），交給 CaptionEngine 辨識和錄音，
//  再透過手機內部的本機連線（127.0.0.1）把文字和音檔傳給主 App。
//

import ReplayKit
import CoreMedia
import Network

final class Client {
    let connection: NWConnection
    var sending = false
    var dirty = false
    var pending = Set<Int>()
    var buffer = Data()
    init(_ c: NWConnection) { connection = c }
}

final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {

    private let queue = DispatchQueue(label: "LiveCaption.broadcast")
    private lazy var engine: CaptionEngine = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rec", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        let e = CaptionEngine(queue: queue, audioDir: dir)
        e.sourceLabel = "手機聲音 · "
        return e
    }()
    private var listener: NWListener?
    private var clients: [Client] = []
    private var lastSend: TimeInterval = 0
    private var sendScheduled = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: ReplayKit 回呼

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        queue.async { self.setUp() }
    }

    override func broadcastFinished() {
        queue.sync {
            engine.stop()
            push(force: true)
        }
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {
            listener?.cancel()
            clients.forEach { $0.connection.cancel() }
            clients.removeAll()
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }
        queue.async { self.engine.feed(sampleBuffer: sampleBuffer) }
    }

    private func setUp() {
        engine.onChange = { [weak self] changed in
            guard let self = self else { return }
            changed.forEach { id in self.clients.forEach { $0.pending.insert(id) } }
            self.push(force: !changed.isEmpty)
        }
        engine.onAudio = { [weak self] id in
            guard let self = self else { return }
            self.clients.forEach { self.sendAudio(id: id, to: $0) }
        }
        startServer()
        if let err = engine.start() {
            push(force: true)
            let error = NSError(domain: "LiveCaption", code: 1,
                                userInfo: [NSLocalizedDescriptionKey: err])
            queue.asyncAfter(deadline: .now() + 0.5) { self.finishBroadcastWithError(error) }
        }
    }

    // MARK: 本機連線伺服器

    private func startServer() {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: captionPort) else { return }
        do {
            let l = try NWListener(using: params, on: port)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.start(queue: queue)
            listener = l
        } catch {
            engine.fail("無法建立本機連線：\(error.localizedDescription)")
        }
    }

    private func accept(_ conn: NWConnection) {
        let client = Client(conn)
        client.pending = Set(engine.paragraphs.map(\.id))   // 新連線：送完整內容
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
                self.handle(line, from: client)
            }
            if isComplete || error != nil {
                client.connection.cancel()
                return
            }
            self.receive(client)
        }
    }

    private func handle(_ data: Data, from client: Client) {
        guard let msg = try? JSONDecoder().decode(ClientMessage.self, from: data) else { return }
        if let cfg = msg.config { engine.apply(cfg) }
        if let h = msg.hold { engine.hold = h }
        if let want = msg.want {
            want.forEach { sendAudio(id: $0, to: client) }
        }
    }

    private func encode(_ msg: ServerMessage) -> Data? {
        guard var data = try? JSONEncoder().encode(msg) else { return nil }
        data.append(0x0A)
        return data
    }

    /// 通知所有主 App 有新內容（每 0.15 秒最多一次）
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
        let state = engine.snapshot(ids: Array(client.pending))
        client.pending.removeAll()
        guard let data = encode(ServerMessage(state: state, audio: nil)) else { return }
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

    private func sendAudio(id: Int, to client: Client) {
        guard let bytes = try? Data(contentsOf: engine.audioURL(id: id)),
              let data = encode(ServerMessage(state: nil,
                                              audio: AudioBlob(session: engine.sessionID, id: id, data: bytes)))
        else { return }
        client.connection.send(content: data, completion: .contentProcessed { _ in })
    }
}
