//
//  Assistant.swift — 回覆建議（iPhone 內建的 Apple Intelligence 模型，離線、不上傳）
//

import Foundation
import FoundationModels

struct ReplySuggestion: Identifiable, Equatable {
    let id = UUID()
    let en: String
    let zh: String
}

@MainActor
final class ReplyAssistant: ObservableObject {
    @Published private(set) var lineID: String?
    @Published private(set) var source = ""
    @Published private(set) var suggestions: [ReplySuggestion] = []
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    private(set) var lastAuto = Date.distantPast
    private var task: Task<Void, Never>?

    static var unavailableReason: String? {
        if #available(iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return nil
            case .unavailable(.deviceNotEligible):
                return "這支手機不支援 Apple Intelligence。"
            case .unavailable(.appleIntelligenceNotEnabled):
                return "請到「設定 > Apple Intelligence 與 Siri」開啟 Apple Intelligence。"
            case .unavailable(.modelNotReady):
                return "Apple Intelligence 模型還在下載中，請接上 Wi-Fi 稍後再試。"
            default:
                return "Apple Intelligence 目前無法使用。"
            }
        }
        return "需要 iOS 26 以上才能使用回覆建議。"
    }

    func suggest(for line: Line, context: [String], background: String, auto: Bool = false) {
        if auto { lastAuto = Date() }
        task?.cancel()
        lineID = line.id
        source = line.en
        suggestions = []
        message = nil
        if let reason = Self.unavailableReason {
            busy = false
            message = reason
            return
        }
        busy = true
        let text = line.en
        task = Task {
            let result = await Self.generate(text: text, context: context, background: background)
            if Task.isCancelled { return }
            busy = false
            switch result {
            case .success(let list):
                suggestions = list
                if list.isEmpty { message = "沒有產生建議，請再試一次。" }
            case .failure(let error):
                message = "產生失敗：\(error.localizedDescription)"
            }
        }
    }

    func close() {
        task?.cancel()
        lineID = nil
        suggestions = []
        message = nil
        busy = false
    }

    nonisolated static func generate(text: String, context: [String],
                                     background: String) async -> Result<[ReplySuggestion], Error> {
        guard #available(iOS 26.0, *) else { return .success([]) }
        var prompt = ""
        if !background.isEmpty { prompt += "Meeting background: \(background)\n" }
        if !context.isEmpty {
            prompt += "Earlier in the conversation:\n" + context.joined(separator: "\n") + "\n"
        }
        prompt += "The other person just said: \"\(text)\"\nYour 3 reply suggestions:"
        do {
            let session = LanguageModelSession(instructions: """
                You help a Taiwanese engineering manager who is not a native English speaker reply during work meetings.
                Suggest exactly 3 short, natural, polite spoken English replies (each under 20 words) to what the other person just said.
                Make them different: 1) agree or confirm, 2) ask a clarifying question, 3) give a careful answer or say you will follow up.
                Output exactly 3 lines and nothing else. Format of each line: English reply ||| 繁體中文翻譯
                """)
            let response = try await session.respond(to: prompt)
            return .success(parse(response.content))
        } catch {
            return .failure(error)
        }
    }

    nonisolated static func parse(_ text: String) -> [ReplySuggestion] {
        let list: [ReplySuggestion] = text.split(whereSeparator: \.isNewline).compactMap { raw in
            var line = String(raw).trimmingCharacters(in: .whitespaces)
            while let f = line.first, "0123456789.-*•)） ".contains(f) { line.removeFirst() }
            let parts = line.components(separatedBy: "|||")
            let en = parts[0].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”"))
            guard !en.isEmpty else { return nil }
            let zh = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            return ReplySuggestion(en: en, zh: zh)
        }
        return Array(list.prefix(3))
    }
}
