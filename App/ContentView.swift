//
//  ContentView.swift — 主畫面、歷史紀錄、設定
//
//  英文原文 + 下方中文翻譯（中文不翻譯），每句換行，新的在最下面。
//  點單字：英文和對應的中文標亮黃色，下方卡片顯示中文意思。
//  每句可以重播原音、看回覆建議、做跟讀練習。
//

import SwiftUI
import ReplayKit
import Speech
import Translation
import MessageUI
import UIKit

private let highlight = Color(red: 1.0, green: 0.88, blue: 0.2)

// MARK: - 主畫面

struct ContentView: View {
    @StateObject private var link = CaptionLink()
    @StateObject private var translator = Translator()
    @StateObject private var player = ClipPlayer()
    @StateObject private var assistant = ReplyAssistant()

    @State private var showSettings = false
    @State private var showHistory = false
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var speechStatus = SFSpeechRecognizer.authorizationStatus()

    @AppStorage("source") private var sourceRaw = AudioSource.device.rawValue
    @AppStorage("pause") private var pause = 0.8
    @AppStorage("threshold") private var threshold = 0.01
    @AppStorage("locale") private var locale = "en-US"
    @AppStorage("langMode") private var langMode = "en"
    @AppStorage("record") private var record = true
    @AppStorage("autoReply") private var autoReply = false
    @AppStorage("background") private var background = ""
    @Environment(\.scenePhase) private var scenePhase

    private var source: AudioSource { AudioSource(rawValue: sourceRaw) ?? .device }

    var body: some View {
        let sessionID = link.currentSessionID(source: source)
        let lines = link.lines(in: sessionID)
        NavigationStack {
            VStack(spacing: 0) {
                StatusBar(link: link, source: Binding(
                    get: { source },
                    set: { new in
                        if new != .mic && link.micRunning { link.stopMic() }
                        sourceRaw = new.rawValue
                    }))
                Divider()
                TranscriptScreen(lines: lines, link: link, translator: translator,
                                 player: player, assistant: assistant, live: true,
                                 emptyView: AnyView(EmptyGuide(speechStatus: speechStatus, source: source)))
            }
            .navigationTitle("即時字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showHistory = true } label: { Image(systemName: "clock.arrow.circlepath") }
                        .accessibilityLabel("歷史紀錄")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("設定")
                }
            }
        }
        .translationTask(translationConfig) { session in
            await translator.run(session: session)
        }
        .onAppear {
            let l = link
            player.onHold = { [weak l] on in l?.setHold(on) }
            link.config = currentConfig
            link.start()
            translationConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: "en"),
                target: Locale.Language(identifier: "zh-Hant"))
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async { speechStatus = status }
            }
        }
        .onChange(of: lines) { _, newLines in
            translator.request(newLines.filter { $0.stable && $0.isEnglish }.map(\.en))
            autoSuggest(newLines)
        }
        .onChange(of: link.micRunning) { _, running in
            player.keepSession = running
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { link.start() }
        }
        .sheet(isPresented: $showSettings, onDismiss: { link.updateConfig(currentConfig) }) {
            SettingsView()
        }
        .sheet(isPresented: $showHistory) {
            HistoryView(link: link, translator: translator, player: player, assistant: assistant)
        }
    }

    private var currentConfig: CaptionConfig {
        CaptionConfig(pause: pause, threshold: threshold, locale: locale, lang: langMode, record: record)
    }

    /// 自動回覆建議：對方講完一句英文、停頓後自動產生
    private func autoSuggest(_ lines: [Line]) {
        guard autoReply, link.isLive, !assistant.busy,
              Date().timeIntervalSince(assistant.lastAuto) > 6,
              let i = lines.lastIndex(where: { $0.stable && $0.isEnglish }),
              lines[i].id != assistant.lineID,
              i == lines.count - 1 || !lines[(i + 1)...].contains(where: { $0.isEnglish })
        else { return }
        let context = lines[max(0, i - 6)..<i].map(\.en)
        assistant.suggest(for: lines[i], context: Array(context), background: background, auto: true)
    }
}

// MARK: - 字幕畫面（首頁和歷史紀錄共用）

struct TranscriptScreen: View {
    let lines: [Line]
    @ObservedObject var link: CaptionLink
    @ObservedObject var translator: Translator
    @ObservedObject var player: ClipPlayer
    @ObservedObject var assistant: ReplyAssistant
    let live: Bool
    let emptyView: AnyView

    @State private var pick: Pick?
    @StateObject private var speaker = Speaker()
    @State private var meaning: String?
    @State private var follow = true
    @State private var showDictionary = false
    @State private var shadowLine: Line?
    @State private var toast: String?
    @State private var mailRequest: MailRequest?
    @State private var preparingMail = false

    @AppStorage("fontSize") private var fontSize = 20.0
    @AppStorage("email") private var email = ""
    @AppStorage("locale") private var locale = "en-US"
    @AppStorage("background") private var background = ""

    var body: some View {
        VStack(spacing: 0) {
            list
            if let pick = pick {
                WordCard(text: pick.text, meaning: meaning, isPhrase: pick.isPhrase,
                         speaking: speaker.speaking,
                         onSpeak: { speaker.speak(pick.text, keepSession: link.micRunning) },
                         onDictionary: { showDictionary = true },
                         onClose: { self.pick = nil; meaning = nil; speaker.stop() })
            }
            if assistant.lineID != nil, lines.contains(where: { $0.id == assistant.lineID }) {
                ReplyPanel(assistant: assistant, onCopy: { text in
                    UIPasteboard.general.string = text
                    showToast("已複製：\(text)")
                })
            }
            BottomBar(mailBusy: preparingMail,
                      onCopy: { copyAll() },
                      onMail: { mail() })
        }
        .onAppear {
            let l = link
            speaker.onHold = { [weak l] on in l?.setHold(on) }
            translator.request(lines.filter { $0.stable && $0.isEnglish }.map(\.en))
        }
        .sheet(isPresented: $showDictionary) {
            if let pick = pick { DictionaryView(term: pick.text) }
        }
        .sheet(item: $shadowLine) { line in
            ShadowSheet(line: line, translation: translator.cache[line.en],
                        clip: link.clip(for: line), locale: locale,
                        blocked: link.micRunning, player: player)
        }
        .sheet(item: $mailRequest) { req in
            if MFMailComposeViewController.canSendMail() {
                MailView(request: req, onDone: { mailRequest = nil })
                    .ignoresSafeArea()
            } else {
                ShareSheet(items: req.shareItems)
            }
        }
        .overlay(alignment: .top) {
            if let toast = toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.top, 12)
                    .padding(.horizontal)
                    .transition(.opacity)
            }
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if lines.isEmpty { emptyView }
                    ForEach(lines) { line in
                        row(line).id(line.id)
                    }
                    if let err = translator.errorText {
                        Text(err).font(.footnote).foregroundStyle(.red)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in
                if live { follow = false }
            })
            .overlay(alignment: .bottomTrailing) {
                if live && !follow {
                    Button {
                        follow = true
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        Label("最新", systemImage: "arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(.thinMaterial, in: Capsule())
                    }
                    .padding()
                }
            }
            .onChange(of: link.lastUpdate) { _, _ in
                if live && follow && pick == nil && assistant.lineID == nil {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: translator.cache.count) { _, _ in
                if live && follow && pick == nil && assistant.lineID == nil {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    private func row(_ line: Line) -> some View {
        let clip = link.audioVersion >= 0 ? link.clip(for: line) : nil
        let playing = player.playingID == line.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                if line.isEnglish, !Tokenizer.tokens(line.en).isEmpty {
                    let tokens = Tokenizer.tokens(line.en)
                    WordFlowLine(line: line, tokens: tokens,
                                 selected: pick?.lineID == line.id ? pick?.range : nil,
                                 fontSize: fontSize,
                                 onTap: { i in choose(line, tokens, i...i) },
                                 onSelect: { r in choose(line, tokens, r) })
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(line.en)
                        .font(.system(size: fontSize))
                        .foregroundStyle(line.stable ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let clip = clip {
                    Button {
                        if playing {
                            player.stop()
                        } else {
                            follow = false
                            player.play(lineID: line.id, url: clip.url, start: clip.start, end: clip.end)
                        }
                    } label: {
                        Image(systemName: playing ? "stop.circle.fill" : "play.circle")
                            .font(.system(size: fontSize * 1.05))
                            .foregroundStyle(playing ? Color.orange : Color.accentColor)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(playing ? "停止" : "重播這句")
                }
                if line.isEnglish && line.stable {
                    Menu {
                        Button {
                            follow = false
                            let idx = lines.firstIndex(of: line) ?? 0
                            let context = lines[max(0, idx - 6)..<idx].map(\.en)
                            assistant.suggest(for: line, context: Array(context), background: background)
                        } label: { Label("回覆建議", systemImage: "lightbulb") }
                        Button {
                            player.stop()
                            shadowLine = line
                        } label: { Label("跟讀練習", systemImage: "mic") }
                        Button {
                            let zh = translator.cache[line.en].map { "\n" + $0 } ?? ""
                            UIPasteboard.general.string = line.en + zh
                            showToast("已複製這句")
                        } label: { Label("複製這句", systemImage: "doc.on.doc") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: fontSize * 1.05))
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel("更多")
                }
            }
            if line.isEnglish {
                if let zh = translator.cache[line.en] {
                    Text(chinese(line, zh))
                        .font(.system(size: fontSize * 0.85))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if line.stable {
                    Text("翻譯中…").font(.footnote).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
        .background(assistant.lineID == line.id ? highlight.opacity(0.12) : Color.clear)
    }

    /// 中文：在整句翻譯裡找到單字的意思，標亮黃色
    private func chinese(_ line: Line, _ zh: String) -> AttributedString {
        var out = AttributedString(zh)
        guard let p = pick, p.lineID == line.id, let meaning = meaning,
              let r = Self.findMeaning(meaning, in: zh),
              let lower = AttributedString.Index(r.lowerBound, within: out),
              let upper = AttributedString.Index(r.upperBound, within: out) else { return out }
        out[lower..<upper].backgroundColor = highlight
        out[lower..<upper].foregroundColor = Color.black
        return out
    }

    static func findMeaning(_ meaning: String, in zh: String) -> Range<String.Index>? {
        let trimmed = meaning.trimmingCharacters(in: CharacterSet(charactersIn: " 。．.!！?？"))
        if !trimmed.isEmpty, let r = zh.range(of: trimmed) { return r }
        let pieces = trimmed
            .components(separatedBy: CharacterSet(charactersIn: "，,、；;／/ （）()"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        for piece in pieces {
            if let r = zh.range(of: piece) { return r }
            if piece.hasSuffix("的"), piece.count > 1, let r = zh.range(of: String(piece.dropLast())) { return r }
        }
        return nil
    }

    /// 選了一個單字或一段字：顯示翻譯卡片
    private func choose(_ line: Line, _ tokens: [Token], _ range: ClosedRange<Int>) {
        let text: String
        if range.count == 1 {
            text = tokens[range.lowerBound].word.trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
        } else {
            text = Tokenizer.phrase(line.en, tokens, range)
        }
        guard !text.isEmpty else { return }
        follow = false
        pick = Pick(lineID: line.id, range: range, text: text, isPhrase: range.count > 1)
        meaning = nil
        translator.request([line.en])
        translator.lookup(text) { result in
            if pick?.text == text { meaning = result ?? "（查不到）" }
        }
    }

    // MARK: 複製、寄信

    private func exportText() -> String {
        lines.map { line in
            [line.en, line.isEnglish ? translator.cache[line.en] : nil]
                .compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func copyAll() {
        guard !lines.isEmpty else { showToast("還沒有字幕"); return }
        UIPasteboard.general.string = exportText()
        showToast("已複製全部字幕")
    }

    private func mail() {
        guard !lines.isEmpty else { showToast("還沒有字幕"); return }
        guard !preparingMail else { return }
        preparingMail = true
        let text = exportText()
        Task {
            let audio = await link.exportAudio(for: lines)
            preparingMail = false
            if let audio = audio,
               let size = try? audio.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > 20_000_000 {
                showToast("錄音檔較大（\(size / 1_000_000)MB），部分信箱可能寄不出去")
            }
            let f = DateFormatter()
            f.dateFormat = "yyyy/MM/dd HH:mm"
            mailRequest = MailRequest(recipient: email,
                                      subject: "即時字幕 \(f.string(from: Date()))",
                                      body: text, attachment: audio)
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation { if toast == text { toast = nil } }
        }
    }
}

struct Pick: Equatable {
    let lineID: String
    let range: ClosedRange<Int>
    let text: String
    let isPhrase: Bool
}

// MARK: - 上方狀態列（收音來源切換）

struct StatusBar: View {
    @ObservedObject var link: CaptionLink
    @Binding var source: AudioSource

    var body: some View {
        VStack(spacing: 8) {
            Picker("收音來源", selection: $source) {
                Text("手機聲音").tag(AudioSource.device)
                Text("麥克風").tag(AudioSource.mic)
            }
            .pickerStyle(.segmented)
            .disabled(source == .device && link.connected && link.live?.isRunning == true)

            HStack(spacing: 12) {
                Circle().fill(dotColor).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                    LevelMeter(level: level)
                    if let hint = hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if source == .device {
                    BroadcastButton()
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color.secondary.opacity(0.15)))
                } else {
                    Button {
                        if link.micRunning {
                            link.stopMic()
                        } else {
                            Task { await link.startMic() }
                        }
                    } label: {
                        Image(systemName: link.micRunning ? "stop.fill" : "mic.fill")
                            .font(.title2)
                            .foregroundStyle(link.micRunning ? Color.red : Color.accentColor)
                            .frame(width: 52, height: 52)
                            .background(Circle().fill(Color.secondary.opacity(0.15)))
                    }
                    .accessibilityLabel(link.micRunning ? "停止收音" : "開始收音")
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var deviceLive: Bool { link.connected && link.live?.isRunning == true }

    private var level: Float {
        if source == .mic { return link.micRunning ? (link.micState?.level ?? 0) : 0 }
        return deviceLive ? (link.live?.level ?? 0) : 0
    }

    private var dotColor: Color {
        if source == .mic { return link.micRunning ? .green : .gray }
        if deviceLive { return .green }
        return link.connected ? .orange : .gray
    }

    private var message: String {
        if source == .mic {
            if link.micRunning { return link.micState?.status ?? "收聽中" }
            return link.micError ?? "按右邊的麥克風按鈕開始收音"
        }
        guard link.connected, let s = link.live else { return "按右邊的圓形按鈕 → 開始廣播" }
        return s.status
    }

    private var hint: String? {
        if source == .mic {
            return link.micRunning ? "收音中請讓這個畫面保持開著（不會自動鎖定）" : "適合實體會議，或把手機放在電腦喇叭旁"
        }
        guard deviceLive, link.config.record ?? true else { return nil }
        let missing = link.missingAudioCount
        return missing > 0
            ? "錄音同步中（還有 \(missing) 段）…停止廣播前請先回到這個 App"
            : "停止廣播前請先回到這個 App，錄音才會完整"
    }
}

struct LevelMeter: View {
    let level: Float
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(Color.green)
                    .frame(width: g.size.width * CGFloat(min(max(level, 0), 1)))
            }
        }
        .frame(height: 4)
    }
}

/// 系統的「開始廣播」按鈕，自動指定我們的擴充功能
struct BroadcastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 52, height: 52))
        picker.preferredExtension = Self.extensionBundleID
        picker.showsMicrophoneButton = false
        return picker
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}

    static var extensionBundleID: String? {
        guard let dir = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return nil }
        for url in items where url.pathExtension == "appex" {
            if let id = Bundle(url: url)?.bundleIdentifier { return id }
        }
        return nil
    }
}

struct EmptyGuide: View {
    let speechStatus: SFSpeechRecognizerAuthorizationStatus
    let source: AudioSource
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if speechStatus == .denied || speechStatus == .restricted {
                Text("語音辨識權限被關閉了，請到「設定 > App > 即時字幕」打開「語音辨識」。")
                    .foregroundStyle(.red)
            }
            Text("怎麼開始").font(.headline)
            if source == .device {
                Text("1. 按上方右側的圓形按鈕，選「即時字幕」，再按「開始廣播」。\n2. 切到 Podcast、YouTube、Teams 播放（戴耳機也可以）。\n3. 回到這裡看字幕。點英文單字看中文意思（長按拖曳可以選一整段），點 ▶︎ 重播原音，點 ⋯ 看回覆建議或跟讀。\n4. 要結束時，先回到這個 App 等錄音同步完成，再停止廣播。")
                Text("Netflix、Apple Music 等有版權保護的聲音會被系統靜音，抓不到。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("1. 按上方右側的麥克風按鈕開始收音。\n2. 實體會議：把手機放在桌上；電腦開會：把手機放在電腦喇叭旁。\n3. 收音時請讓這個畫面保持開著。")
            }
            Text("過去的紀錄在左上角的 🕘 歷史紀錄。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }
}

// MARK: - 單字卡片、回覆建議、下方按鈕列

struct WordCard: View {
    let text: String
    let meaning: String?
    let isPhrase: Bool
    let speaking: Bool
    let onSpeak: () -> Void
    let onDictionary: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .font(isPhrase ? .headline : .title2.bold())
                    .lineLimit(isPhrase ? 3 : 1)
                if let meaning = meaning {
                    Text(meaning)
                        .font(isPhrase ? .body : .title3)
                        .lineLimit(isPhrase ? 4 : 2)
                } else {
                    ProgressView()
                }
            }
            Spacer(minLength: 4)
            Button(action: onSpeak) {
                Image(systemName: speaking ? "speaker.wave.3.fill" : "speaker.wave.2")
                    .font(.title2)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("唸出來")
            if !isPhrase {
                Button("字典", action: onDictionary)
                    .buttonStyle(.bordered)
            }
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill").font(.title2)
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("關閉")
        }
        .padding()
        .background(highlight.opacity(0.22))
    }
}

struct ReplyPanel: View {
    @ObservedObject var assistant: ReplyAssistant
    let onCopy: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("回覆建議", systemImage: "lightbulb.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Spacer()
                Button { assistant.close() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2)
                }
                .foregroundStyle(.secondary)
                .accessibilityLabel("關閉回覆建議")
            }
            Text("對方：\(assistant.source)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if assistant.busy {
                HStack(spacing: 8) { ProgressView(); Text("產生中…").foregroundStyle(.secondary) }
            }
            if let msg = assistant.message {
                Text(msg).font(.callout).foregroundStyle(.red)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(assistant.suggestions) { s in
                        Button { onCopy(s.en) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.en).font(.body.weight(.semibold)).foregroundStyle(.primary)
                                if !s.zh.isEmpty {
                                    Text(s.zh).font(.callout).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
            if !assistant.suggestions.isEmpty {
                Text("點一下就會複製英文").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(Color.orange.opacity(0.08))
    }
}

struct BottomBar: View {
    let mailBusy: Bool
    let onCopy: () -> Void
    let onMail: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onCopy) {
                Label("全部複製", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Button(action: onMail) {
                Group {
                    if mailBusy {
                        HStack(spacing: 8) { ProgressView(); Text("準備中") }
                    } else {
                        Label("寄信（含錄音）", systemImage: "envelope")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(mailBusy)
        }
        .controlSize(.large)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - 歷史紀錄

struct HistoryView: View {
    @ObservedObject var link: CaptionLink
    @ObservedObject var translator: Translator
    @ObservedObject var player: ClipPlayer
    @ObservedObject var assistant: ReplyAssistant
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if link.sessions.isEmpty {
                    Text("還沒有紀錄。").foregroundStyle(.secondary)
                }
                ForEach(link.sessions) { s in
                    NavigationLink {
                        SessionDetail(sessionID: s.id, title: Self.title(s), link: link,
                                      translator: translator, player: player, assistant: assistant)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(Self.title(s)).font(.headline)
                                if s.paragraphs.contains(where: { $0.hasAudio ?? false }) {
                                    Image(systemName: "waveform").foregroundStyle(.secondary)
                                }
                            }
                            Text(s.paragraphs.first?.text ?? "")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 4)
                    }
                }
                .onDelete { offsets in
                    let ids = offsets.map { link.sessions[$0].id }
                    ids.forEach { link.deleteSession($0) }
                }
            }
            .navigationTitle("歷史紀錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    static func title(_ s: SessionBlock) -> String {
        let f = DateFormatter()
        f.dateFormat = "M/d（EEE）HH:mm"
        f.locale = Locale(identifier: "zh_TW")
        return f.string(from: s.date)
    }
}

struct SessionDetail: View {
    let sessionID: String
    let title: String
    @ObservedObject var link: CaptionLink
    @ObservedObject var translator: Translator
    @ObservedObject var player: ClipPlayer
    @ObservedObject var assistant: ReplyAssistant

    var body: some View {
        TranscriptScreen(lines: link.lines(in: sessionID), link: link, translator: translator,
                         player: player, assistant: assistant, live: false,
                         emptyView: AnyView(Text("這筆紀錄沒有內容。").foregroundStyle(.secondary)))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear { player.stop() }
    }
}

// MARK: - 字典、寄信、分享

struct DictionaryView: UIViewControllerRepresentable {
    let term: String
    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }
    func updateUIViewController(_ vc: UIReferenceLibraryViewController, context: Context) {}
}

struct MailRequest: Identifiable {
    let id = UUID()
    let recipient: String
    let subject: String
    let body: String
    let attachment: URL?

    var shareItems: [Any] {
        var items: [Any] = [body]
        if let a = attachment { items.append(a) }
        return items
    }
}

struct MailView: UIViewControllerRepresentable {
    let request: MailRequest
    let onDone: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        if !request.recipient.isEmpty { vc.setToRecipients([request.recipient]) }
        vc.setSubject(request.subject)
        vc.setMessageBody(request.body, isHTML: false)
        if let url = request.attachment, let data = try? Data(contentsOf: url) {
            vc.addAttachmentData(data, mimeType: "audio/mp4", fileName: url.lastPathComponent)
        }
        return vc
    }

    func updateUIViewController(_ vc: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onDone: () -> Void
        init(onDone: @escaping () -> Void) { self.onDone = onDone }
        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            onDone()
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 設定

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("email") private var email = ""
    @AppStorage("fontSize") private var fontSize = 20.0
    @AppStorage("pause") private var pause = 0.8
    @AppStorage("threshold") private var threshold = 0.01
    @AppStorage("locale") private var locale = "en-US"
    @AppStorage("langMode") private var langMode = "en"
    @AppStorage("record") private var record = true
    @AppStorage("autoReply") private var autoReply = false
    @AppStorage("background") private var background = ""

    private let accents = [
        ("en-US", "美國"),
        ("en-GB", "英國"),
        ("en-AU", "澳洲"),
        ("en-IN", "印度")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("會議語言", selection: $langMode) {
                        Text("英文（顯示中文翻譯）").tag("en")
                        Text("中文（不翻譯）").tag("zh")
                        Text("中英混合（實驗功能）").tag("mixed")
                    }
                    Picker("英文口音", selection: $locale) {
                        ForEach(accents, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    Toggle("自動錄音", isOn: $record)
                } header: {
                    Text("收音")
                } footer: {
                    Text("中英混合會同時用中文和英文辨識，每段選比較有把握的結果，比較耗電。公司會議如果不方便錄音，請關掉「自動錄音」，只保留字幕。")
                }

                Section {
                    Toggle("自動產生回覆建議", isOn: $autoReply)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("會議背景（選填）")
                        TextField("例如：我是伺服器驗證主管，這是跟客戶的每週進度會議", text: $background, axis: .vertical)
                            .lineLimit(2...5)
                    }
                } header: {
                    Text("回覆建議")
                } footer: {
                    Text("用 iPhone 內建的 Apple Intelligence 在手機上產生，內容不會上傳。開啟自動模式時，對方講完一句英文後會自動給建議。")
                }

                Section("寄信") {
                    TextField("收件信箱", text: $email)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("字幕") {
                    VStack(alignment: .leading) {
                        Text("字體大小：\(Int(fontSize))")
                        Slider(value: $fontSize, in: 14...34, step: 1)
                    }
                }

                Section {
                    VStack(alignment: .leading) {
                        Text("停頓多久換段：\(pause, specifier: "%.1f") 秒")
                        Slider(value: $pause, in: 0.4...2.0, step: 0.1)
                    }
                    VStack(alignment: .leading) {
                        Text("靜音門檻：\(threshold, specifier: "%.3f")")
                        Slider(value: $threshold, in: 0.002...0.05)
                    }
                } header: {
                    Text("換段")
                } footer: {
                    Text("聲音低於靜音門檻、而且持續超過設定秒數就換段。有背景音樂一直不換段，就把門檻調高。")
                }

                Section("翻譯") {
                    Text("第一次翻譯時，系統會請你下載英文和中文（繁體）語言包，下載後就能離線翻譯。「字典」按鈕要先到「設定 > 一般 > 辭典」勾選英漢辭典。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
