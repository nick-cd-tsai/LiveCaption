//
//  ContentView.swift — 主畫面
//
//  英文原文 + 下方中文翻譯，每句換行，新的在最下面。
//  點單字：英文和對應的中文標亮黃色，下方卡片顯示中文意思。
//  可以全部複製、寄信。
//

import SwiftUI
import ReplayKit
import Speech
import Translation
import MessageUI
import UIKit

private let highlight = Color(red: 1.0, green: 0.88, blue: 0.2)

struct WordPick: Equatable {
    let lineID: String
    let location: Int
    let length: Int
    let word: String
}

struct ContentView: View {
    @StateObject private var link = CaptionLink()
    @StateObject private var translator = Translator()

    @State private var pick: WordPick?
    @State private var meaning: String?
    @State private var follow = true
    @State private var showSettings = false
    @State private var showMail = false
    @State private var showDictionary = false
    @State private var confirmClear = false
    @State private var toast: String?
    @State private var speechStatus = SFSpeechRecognizer.authorizationStatus()
    @State private var translationConfig: TranslationSession.Configuration?

    @AppStorage("fontSize") private var fontSize = 20.0
    @AppStorage("email") private var email = ""
    @AppStorage("pause") private var pause = 0.8
    @AppStorage("threshold") private var threshold = 0.01
    @AppStorage("locale") private var locale = "en-US"
    @Environment(\.scenePhase) private var scenePhase

    private static let wordRegex = try! NSRegularExpression(pattern: "[A-Za-z][A-Za-z'’\\-]*")

    var body: some View {
        let lines = link.lines
        NavigationStack {
            VStack(spacing: 0) {
                StatusBar(connected: link.connected, state: link.live, lastUpdate: link.lastUpdate)
                Divider()
                transcript(lines)
                if let pick = pick {
                    WordCard(word: pick.word, meaning: meaning,
                             onDictionary: { showDictionary = true },
                             onClose: { self.pick = nil; meaning = nil })
                }
                BottomBar(onCopy: { copyAll(lines) },
                          onMail: { mail(lines) },
                          onClear: { confirmClear = true })
            }
            .navigationTitle("即時字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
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
            translator.request(newLines.filter { $0.stable }.map(\.en))
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { link.start() }
        }
        .sheet(isPresented: $showSettings, onDismiss: { link.updateConfig(currentConfig) }) {
            SettingsView()
        }
        .sheet(isPresented: $showMail) {
            MailView(isPresented: $showMail, recipient: email,
                     subject: mailSubject, body: exportText(lines))
                .ignoresSafeArea()
        }
        .sheet(isPresented: $showDictionary) {
            if let pick = pick { DictionaryView(term: pick.word) }
        }
        .confirmationDialog("清除所有字幕？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                link.clear()
                pick = nil
                meaning = nil
            }
        }
        .overlay(alignment: .top) {
            if let toast = toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.top, 60)
                    .transition(.opacity)
            }
        }
    }

    private var currentConfig: CaptionConfig {
        CaptionConfig(pause: pause, threshold: threshold, locale: locale)
    }

    // MARK: 字幕列表

    private func transcript(_ lines: [Line]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if lines.isEmpty {
                        EmptyGuide(speechStatus: speechStatus, connected: link.connected)
                    }
                    ForEach(lines) { line in
                        row(line)
                            .id(line.id)
                    }
                    if let err = translator.errorText {
                        Text(err).font(.footnote).foregroundStyle(.red)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .environment(\.openURL, OpenURLAction { url in
                tapped(url, lines: lines)
                return .handled
            })
            .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in
                follow = false
            })
            .overlay(alignment: .bottomTrailing) {
                if !follow {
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
                if follow && pick == nil { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: translator.cache.count) { _, _ in
                if follow && pick == nil { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private func row(_ line: Line) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(english(line))
                .font(.system(size: fontSize))
                .tint(line.stable ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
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

    /// 英文：每個單字都是可以點的連結；選到的字標亮黃色
    private func english(_ line: Line) -> AttributedString {
        let ns = line.en as NSString
        var out = AttributedString()
        var last = 0
        for m in Self.wordRegex.matches(in: line.en, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > last {
                out += AttributedString(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            }
            var w = AttributedString(ns.substring(with: m.range))
            if let p = pick, p.lineID == line.id, p.location == m.range.location {
                w.backgroundColor = highlight
                w.foregroundColor = Color.black
            } else {
                w.link = URL(string: "lc://w?id=\(line.id)&l=\(m.range.location)&n=\(m.range.length)")
            }
            out += w
            last = m.range.location + m.range.length
        }
        if last < ns.length { out += AttributedString(ns.substring(from: last)) }
        return out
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

    private func tapped(_ url: URL, lines: [Line]) {
        guard url.scheme == "lc",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value,
              let loc = Int(items.first(where: { $0.name == "l" })?.value ?? ""),
              let len = Int(items.first(where: { $0.name == "n" })?.value ?? ""),
              let line = lines.first(where: { $0.id == id }) else { return }
        let ns = line.en as NSString
        guard loc + len <= ns.length else { return }
        let word = ns.substring(with: NSRange(location: loc, length: len))
            .trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
        pick = WordPick(lineID: id, location: loc, length: len, word: word)
        meaning = nil
        translator.request([line.en])
        translator.lookup(word) { result in
            if pick?.word == word { meaning = result ?? "（查不到）" }
        }
    }

    // MARK: 複製、寄信

    private func exportText(_ lines: [Line]) -> String {
        lines.map { line in
            [line.en, translator.cache[line.en]].compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private var mailSubject: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy/MM/dd HH:mm"
        return "即時字幕 \(f.string(from: Date()))"
    }

    private func copyAll(_ lines: [Line]) {
        guard !lines.isEmpty else { showToast("還沒有字幕"); return }
        UIPasteboard.general.string = exportText(lines)
        showToast("已複製全部中英文")
    }

    private func mail(_ lines: [Line]) {
        guard !lines.isEmpty else { showToast("還沒有字幕"); return }
        if MFMailComposeViewController.canSendMail() {
            showMail = true
            return
        }
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = email
        c.queryItems = [URLQueryItem(name: "subject", value: mailSubject),
                        URLQueryItem(name: "body", value: exportText(lines))]
        if let url = c.url {
            UIApplication.shared.open(url) { ok in
                if !ok { showToast("找不到郵件 App，已改成複製") ; UIPasteboard.general.string = exportText(lines) }
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation { if toast == text { toast = nil } }
        }
    }
}

// MARK: - 上方狀態列

struct StatusBar: View {
    let connected: Bool
    let state: TranscriptState?
    let lastUpdate: Date

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(dotColor).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                LevelMeter(level: live ? (state?.level ?? 0) : 0)
            }
            Spacer(minLength: 8)
            BroadcastButton()
                .frame(width: 52, height: 52)
                .background(Circle().fill(Color.secondary.opacity(0.15)))
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var live: Bool { connected && state?.isRunning == true }

    private var dotColor: Color {
        if live { return .green }
        return connected ? .orange : .gray
    }

    private var message: String {
        guard connected, let s = state else { return "尚未開始：按右邊的圓形按鈕 → 開始廣播" }
        return s.status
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
    let connected: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if speechStatus == .denied || speechStatus == .restricted {
                Text("語音辨識權限被關閉了，請到「設定 > App > 即時字幕」打開「語音辨識」。")
                    .foregroundStyle(.red)
            }
            Text("怎麼開始").font(.headline)
            Text("1. 按上方右側的圓形按鈕，選「即時字幕」，再按「開始廣播」。\n2. 切到 Podcast、YouTube 播放英文（戴耳機也可以）。\n3. 回到這裡看字幕。點任何英文單字就會顯示中文意思。")
            Text("Netflix、Apple Music 等有版權保護的聲音會被系統靜音，抓不到。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }
}

// MARK: - 單字卡片、下方按鈕列

struct WordCard: View {
    let word: String
    let meaning: String?
    let onDictionary: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(word).font(.title2.bold())
                if let meaning = meaning {
                    Text(meaning).font(.title3)
                } else {
                    ProgressView()
                }
            }
            Spacer()
            Button("字典", action: onDictionary)
                .buttonStyle(.bordered)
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

struct BottomBar: View {
    let onCopy: () -> Void
    let onMail: () -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onCopy) {
                Label("全部複製", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Button(action: onMail) {
                Label("寄信", systemImage: "envelope").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button(action: onClear) {
                Image(systemName: "trash")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("清除")
        }
        .controlSize(.large)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - 字典、寄信

struct DictionaryView: UIViewControllerRepresentable {
    let term: String
    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }
    func updateUIViewController(_ vc: UIReferenceLibraryViewController, context: Context) {}
}

struct MailView: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let recipient: String
    let subject: String
    let body: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        if !recipient.isEmpty { vc.setToRecipients([recipient]) }
        vc.setSubject(subject)
        vc.setMessageBody(body, isHTML: false)
        return vc
    }

    func updateUIViewController(_ vc: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let parent: MailView
        init(_ parent: MailView) { self.parent = parent }
        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            parent.isPresented = false
        }
    }
}

// MARK: - 設定

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("email") private var email = ""
    @AppStorage("fontSize") private var fontSize = 20.0
    @AppStorage("pause") private var pause = 0.8
    @AppStorage("threshold") private var threshold = 0.01
    @AppStorage("locale") private var locale = "en-US"

    private let languages = [
        ("en-US", "英文（美國）"),
        ("en-GB", "英文（英國）"),
        ("en-AU", "英文（澳洲）"),
        ("en-IN", "英文（印度）")
    ]

    var body: some View {
        NavigationStack {
            Form {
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
                    Picker("辨識語言", selection: $locale) {
                        ForEach(languages, id: \.0) { Text($0.1).tag($0.0) }
                    }
                }
                Section {
                    VStack(alignment: .leading) {
                        Text("停頓多久換行：\(pause, specifier: "%.1f") 秒")
                        Slider(value: $pause, in: 0.4...2.0, step: 0.1)
                    }
                    VStack(alignment: .leading) {
                        Text("靜音門檻：\(threshold, specifier: "%.3f")")
                        Slider(value: $threshold, in: 0.002...0.05)
                    }
                } header: {
                    Text("換行")
                } footer: {
                    Text("除了句號會換行，聲音低於靜音門檻、而且持續超過設定的秒數也會換行。有背景音樂一直不換行，就把門檻調高。")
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
