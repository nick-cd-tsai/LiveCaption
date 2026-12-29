//
//  WordFlow.swift — 英文字幕的逐字顯示
//  點一下：選一個單字；長按後拖曳：選一段字（放開後翻譯）
//  另外包含唸出單字／句子的 Speaker
//

import SwiftUI
import AVFoundation

// MARK: - 單字切分

struct Token: Identifiable {
    let id: Int
    let display: String      // 顯示的文字（單字＋後面的標點）
    let word: String         // 單字本身
    let location: Int        // 單字在句子中的位置
    let length: Int
}

enum Tokenizer {
    private static let regex = try! NSRegularExpression(pattern: "[A-Za-z0-9][A-Za-z0-9'’\\-]*")

    static func tokens(_ text: String) -> [Token] {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }
        var out: [Token] = []
        for (i, m) in matches.enumerated() {
            let start = i == 0 ? 0 : m.range.location
            let end = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
            let display = ns.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(Token(id: i, display: display, word: ns.substring(with: m.range),
                             location: m.range.location, length: m.range.length))
        }
        return out
    }

    /// 第 a 到第 b 個單字在句子中的文字
    static func phrase(_ text: String, _ tokens: [Token], _ range: ClosedRange<Int>) -> String {
        guard range.lowerBound >= 0, range.upperBound < tokens.count else { return "" }
        let start = tokens[range.lowerBound].location
        let last = tokens[range.upperBound]
        let ns = text as NSString
        return ns.substring(with: NSRange(location: start, length: last.location + last.length - start))
    }
}

// MARK: - 自動換行的排版

struct FlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, width: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxWidth {
                y += rowHeight + lineSpacing
                x = 0
                rowHeight = 0
            }
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
            width = max(width, x - spacing)
        }
        return CGSize(width: proposal.width ?? width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX {
                y += rowHeight + lineSpacing
                x = bounds.minX
                rowHeight = 0
            }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
    }
}

private struct TokenFrameKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

// MARK: - 一句英文

struct WordFlowLine: View {
    let line: Line
    let tokens: [Token]
    let selected: ClosedRange<Int>?        // 目前選取（翻譯卡片顯示中）的字
    let fontSize: Double
    let onTap: (Int) -> Void
    let onSelect: (ClosedRange<Int>) -> Void

    @State private var frames: [Int: CGRect] = [:]
    @State private var dragStart: Int?
    @State private var dragRange: ClosedRange<Int>?

    private let space = "wordflow"

    var body: some View {
        FlowLayout(spacing: fontSize * 0.28, lineSpacing: fontSize * 0.2) {
            ForEach(tokens) { t in
                let on = (dragRange ?? selected)?.contains(t.id) ?? false
                Text(t.display)
                    .font(.system(size: fontSize))
                    .foregroundStyle(on ? Color.black : (line.stable ? Color.primary : Color.secondary))
                    .padding(.horizontal, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(on ? Color(red: 1.0, green: 0.88, blue: 0.2) : Color.clear)
                    )
                    .background(GeometryReader { g in
                        Color.clear.preference(key: TokenFrameKey.self,
                                               value: [t.id: g.frame(in: .named(space))])
                    })
                    .onTapGesture { onTap(t.id) }
            }
        }
        .coordinateSpace(name: space)
        .onPreferenceChange(TokenFrameKey.self) { frames = $0 }
        .gesture(
            LongPressGesture(minimumDuration: 0.35)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(space)))
                .onChanged { value in
                    switch value {
                    case .second(true, let drag?):
                        if dragStart == nil { dragStart = index(at: drag.startLocation) }
                        guard let a = dragStart else { return }
                        let b = index(at: drag.location) ?? a
                        dragRange = min(a, b)...max(a, b)
                    case .second(true, nil):
                        break
                    default:
                        break
                    }
                }
                .onEnded { _ in
                    if let r = dragRange { onSelect(r) }
                    dragStart = nil
                    dragRange = nil
                }
        )
    }

    /// 手指位置對應到哪個單字（找最近的那個）
    private func index(at p: CGPoint) -> Int? {
        if let hit = frames.first(where: { $0.value.insetBy(dx: -3, dy: -3).contains(p) }) {
            return hit.key
        }
        let sameRow = frames.filter { p.y >= $0.value.minY - 4 && p.y <= $0.value.maxY + 4 }
        let pool = sameRow.isEmpty ? frames : sameRow
        return pool.min(by: { dist($0.value, p) < dist($1.value, p) })?.key
    }

    private func dist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return dx * dx + dy * dy * 4
    }
}

// MARK: - 唸出單字或句子

@MainActor
final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var speaking = false
    private let synth = AVSpeechSynthesizer()
    private var keepSession = false
    var onHold: ((Bool) -> Void)?

    override init() {
        super.init()
        synth.delegate = self
    }

    func speak(_ text: String, keepSession: Bool) {
        synth.stopSpeaking(at: .immediate)
        self.keepSession = keepSession
        if !keepSession {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try? session.setActive(true)
        }
        onHold?(true)    // 唸的時候暫停收音，避免被辨識成字幕
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "en-US")
        u.rate = 0.42
        speaking = true
        synth.speak(u)
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }

    private func finish() {
        speaking = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            Task { @MainActor in
                guard let self = self, !self.speaking else { return }
                self.onHold?(false)
                if !self.keepSession {
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }
            }
        }
    }
}
