//
//  Models.swift — 資料格式、與擴充功能的本機連線、翻譯
//

import Foundation
import Network
import Translation

// MARK: - 共用資料格式（擴充功能裡也有一份一樣的）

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

struct SessionBlock: Codable, Identifiable {
    let id: String
    var date: Date
    var paragraphs: [Paragraph]
}

/// 畫面上的一句話
struct Line: Identifiable, Equatable {
    let id: String
    let en: String
    let stable: Bool   // 已經不會再變動，可以翻譯
}

private struct SavedHistory: Codable {
    var blocks: [SessionBlock]
    var clearedSession: String
    var clearedThrough: Int
}

// MARK: - 與擴充功能的本機連線

@MainActor
final class CaptionLink: ObservableObject {
    @Published private(set) var blocks: [SessionBlock] = []
    @Published private(set) var live: TranscriptState?
    @Published private(set) var connected = false
    @Published private(set) var lastUpdate = Date.distantPast

    var config = CaptionConfig(pause: 0.8, threshold: 0.01, locale: "en-US")

    private var connection: NWConnection?
    private var generation = 0
    private let netQueue = DispatchQueue(label: "LiveCaption.link")
    private var clearedSession = ""
    private var clearedThrough = -1
    private var saveScheduled = false

    init() { load() }

    func start() {
        if connection == nil { connect() }
    }

    // MARK: 連線

    private func connect() {
        generation += 1
        let gen = generation
        let c = NWConnection(host: "127.0.0.1", port: 47321, using: .tcp)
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
            sendConfig()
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
            var latest: TranscriptState?
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = Data(buf[buf.startIndex..<nl])
                buf = Data(buf[buf.index(after: nl)...])
                if let s = try? JSONDecoder().decode(TranscriptState.self, from: line) {
                    latest = s
                }
            }
            if let s = latest {
                Task { @MainActor in self?.apply(s, gen: gen) }
            }
            if isComplete || error != nil {
                c.cancel()
                return
            }
            self?.receive(c, gen: gen, buffer: buf)
        }
    }

    func updateConfig(_ cfg: CaptionConfig) {
        config = cfg
        sendConfig()
    }

    private func sendConfig() {
        guard let c = connection, connected,
              var data = try? JSONEncoder().encode(config) else { return }
        data.append(0x0A)
        c.send(content: data, completion: .contentProcessed { _ in })
    }

    // MARK: 合併字幕紀錄

    private func apply(_ s: TranscriptState, gen: Int) {
        guard gen == generation else { return }
        live = s
        lastUpdate = Date()

        let incoming = s.paragraphs.filter { s.sessionID != clearedSession || $0.id > clearedThrough }
        if let i = blocks.firstIndex(where: { $0.id == s.sessionID }) {
            var merged: [Int: Paragraph] = [:]
            for p in blocks[i].paragraphs { merged[p.id] = p }
            for p in incoming { merged[p.id] = p }
            let sorted = merged.values.sorted { $0.id < $1.id }
            if sorted != blocks[i].paragraphs { blocks[i].paragraphs = sorted }
        } else if !incoming.isEmpty {
            blocks.append(SessionBlock(id: s.sessionID, date: Date(), paragraphs: incoming))
        }
        scheduleSave()
    }

    var lines: [Line] {
        var out: [Line] = []
        for b in blocks {
            for p in b.paragraphs {
                let parts = Self.sentences(p.text)
                for (i, s) in parts.enumerated() {
                    out.append(Line(id: "\(b.id)-\(p.id)-\(i)", en: s,
                                    stable: p.isFinal || i < parts.count - 1))
                }
            }
        }
        return out
    }

    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        let ns = text as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: .bySentences) { s, _, _, _ in
            if let s = s {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { out.append(t) }
            }
        }
        if out.isEmpty {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(t) }
        }
        return out
    }

    func clear() {
        if let s = live {
            clearedSession = s.sessionID
            clearedThrough = s.paragraphs.last?.id ?? -1
        }
        blocks = []
        save()
    }

    // MARK: 存檔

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

// MARK: - 翻譯（iPhone 內建，離線）

@MainActor
final class Translator: ObservableObject {
    @Published private(set) var cache: [String: String] = [:]
    @Published private(set) var errorText: String?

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
        stride(from: 0, to: todo.count, by: 8).forEach { start in
            jobs.append(Job(texts: Array(todo[start..<min(start + 8, todo.count)]), done: nil))
        }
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
                await withCheckedContinuation { c in wake = c }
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
                job.done?(out)
            } catch {
                errorText = "翻譯失敗：\(error.localizedDescription)"
                job.texts.forEach { pending.remove($0) }
                job.done?([:])
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }
}
