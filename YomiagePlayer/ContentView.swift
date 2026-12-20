import SwiftUI
import UIKit
import AVFoundation
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var speech: SpeechManager

    @State private var inputText = """
    これは読み上げのサンプルです。シークバーをドラッグすると、好きな位置から読み上げを再開できます。
    画面をロックしても再生は続き、ロック画面のシークバーからも位置を変更できます。
    速度スライダーで読み上げの速さを調整できます。お好みに合わせて使ってみてください。
    """

    // スライダーをユーザーが操作している間は、再生側の進捗で値を上書きしない。
    @State private var isEditingSlider = false
    @State private var sliderValue: Double = 0
    // ファイル取り込み（書類ピッカー）の表示状態。
    @State private var showingImporter = false
    // 読み込めなかったファイルの通知。
    @State private var showingImportError = false
    @State private var importErrorMessage = ""
    // プレイリスト：全削除の確認、並べ替えモード。
    @State private var showingClearConfirm = false
    @State private var playlistEditMode: EditMode = .inactive

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    TextEditor(text: $inputText)
                        .font(.body)
                        .frame(height: 160)
                        .scrollContentBackground(.hidden)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.secondary.opacity(0.3))
                        )

                Button {
                    speech.load(text: inputText)
                    sliderValue = 0
                } label: {
                    Label("このテキストを読み込む", systemImage: "text.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                // テキストの取り込み（A: クリップボード / C: ファイル）
                HStack(spacing: 12) {
                    Button {
                        pasteFromClipboard()
                    } label: {
                        Label("ペーストして読み込む", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        showingImporter = true
                    } label: {
                        Label("ファイルから読み込む", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .fileImporter(
                    isPresented: $showingImporter,
                    allowedContentTypes: importContentTypes,
                    allowsMultipleSelection: true
                ) { result in
                    if case .success(let urls) = result {
                        importFiles(urls)
                    }
                }
                .alert("読み込めなかったファイル", isPresented: $showingImportError) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(importErrorMessage)
                }

                // シークバー
                VStack(spacing: 4) {
                    Slider(
                        value: $sliderValue,
                        in: 0...1,
                        onEditingChanged: { editing in
                            isEditingSlider = editing
                            if !editing {
                                speech.seek(toFraction: sliderValue)
                            }
                        }
                    )
                    HStack {
                        Text(timeString(speech.elapsedTime))
                        Spacer()
                        Text(timeString(speech.duration))
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                // 再生コントロール
                HStack(spacing: 40) {
                    Button {
                        speech.skip(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15").font(.title)
                    }

                    Button {
                        speech.togglePlayPause()
                    } label: {
                        Image(systemName: speech.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 56))
                    }

                    Button {
                        speech.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15").font(.title)
                    }
                }
                .padding(.top, 4)

                // プレイリスト（ファイルを追加したときだけ表示）
                if !speech.playlist.isEmpty {
                    playlistSection
                }

                // 速度調整（1.0×〜2.0×、1.0×＝標準100%）
                VStack(spacing: 4) {
                    HStack {
                        Image(systemName: "tortoise")
                        Slider(value: $speech.speedMultiplier, in: 1.0...2.0, step: 0.01)
                            .onChange(of: speech.speedMultiplier) { _ in
                                speech.applySpeedChange()
                            }
                        Image(systemName: "hare")
                    }
                    Text(speedLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.secondary)

                // 間（文末・段落の無音）の長さ（0〜100、1＝標準）
                VStack(spacing: 4) {
                    HStack {
                        Image(systemName: "minus")
                        Slider(value: $speech.pauseScale, in: 0.0...100.0, step: 1.0)
                        Image(systemName: "plus")
                    }
                    Text(pauseLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.secondary)

                // 音声（ボイス）選択
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("音声（\(speech.availableVoices.count)件）")
                            .font(.subheadline.bold())
                        Spacer()
                        Picker("音声", selection: $speech.selectedVoiceIdentifier) {
                            ForEach(speech.availableVoices, id: \.identifier) { voice in
                                Text(voiceLabel(voice)).tag(Optional(voice.identifier))
                            }
                        }
                        .pickerStyle(.menu)
                        .onChange(of: speech.selectedVoiceIdentifier) { _ in
                            speech.applyVoiceChange()
                        }
                    }
                    Text("Safariと同じ音声にするには、設定 > アクセシビリティ > 読み上げコンテンツ > 声 で使っている音声をダウンロードしてから、ここで同じ音声を選んでください。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor.opacity(0.5))
                )
                }
                .padding()
            }
            .navigationTitle("読み上げプレイヤー")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                speech.load(text: inputText)
            }
            // 再生側の進捗をスライダーへ反映（ドラッグ中は除く）。
            .onReceive(speech.$progress) { p in
                if !isEditingSlider { sliderValue = p }
            }
            // プレイリストで次の文書へ進んだときなど、読み込まれた文章を入力欄にも表示する。
            .onChange(of: speech.fullText) { newText in
                inputText = newText
            }
        }
    }

    // MARK: - プレイリスト

    private var playlistSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Text("プレイリスト（\(speech.playlist.count)件）")
                    .font(.subheadline.bold())
                Spacer()
                Button {
                    speech.playPrevious()
                } label: {
                    Image(systemName: "backward.end.fill")
                }
                Button {
                    speech.playNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                }
                Button(playlistEditMode.isEditing ? "完了" : "並べ替え") {
                    playlistEditMode = playlistEditMode.isEditing ? .inactive : .active
                }
                .font(.subheadline)
            }

            // 左スワイプで削除、「並べ替え」中はドラッグで順番を入れ替え。
            List {
                ForEach(Array(speech.playlist.enumerated()), id: \.element.id) { entry in
                    playlistRow(number: entry.offset + 1, item: entry.element)
                }
                .onDelete { offsets in
                    speech.removeFromPlaylist(at: offsets)
                }
                .onMove { source, destination in
                    speech.movePlaylist(from: source, to: destination)
                }
            }
            .listStyle(.plain)
            .frame(height: CGFloat(min(speech.playlist.count, 6)) * 44)
            .environment(\.editMode, $playlistEditMode)

            Text("左にスワイプで1件削除できます。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Button(role: .destructive) {
                showingClearConfirm = true
            } label: {
                Label("プレイリストを全削除", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .confirmationDialog("プレイリストを全削除しますか？",
                                isPresented: $showingClearConfirm,
                                titleVisibility: .visible) {
                Button("全削除", role: .destructive) {
                    playlistEditMode = .inactive
                    speech.clearPlaylist()
                }
                Button("キャンセル", role: .cancel) {}
            }
        }
        .padding(10)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.3))
        )
    }

    private func playlistRow(number: Int, item: PlaylistItem) -> some View {
        let isCurrent = item.id == speech.currentItemID
        return HStack(spacing: 8) {
            Text("\(number).")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(item.title)
                .lineLimit(1)
            Spacer()
            if isCurrent {
                Image(systemName: "speaker.wave.2.fill")
            }
        }
        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
    }

    /// 速度ラベル（倍率と、標準を100%とした目安の％）。
    private var speedLabel: String {
        let percent = Int((speech.speedMultiplier * 100).rounded())
        return String(format: "読み上げ速度  %.2f×（約%d%%）", speech.speedMultiplier, percent)
    }

    /// 間の長さラベル。0 のときは「なし」。
    private var pauseLabel: String {
        if speech.pauseScale <= 0.001 {
            return "文末の間  なし"
        }
        return String(format: "文末の間  %.2f×", speech.pauseScale)
    }

    /// A: クリップボードの文字列を読み込む。
    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        inputText = text
        speech.load(text: text)
        sliderValue = 0
    }

    /// 取り込み可能なファイル形式（PDF / DOCX / テキスト / RTF）。
    private var importContentTypes: [UTType] {
        var types: [UTType] = [.pdf, .plainText, .text, .utf8PlainText, .rtf]
        if let docx = UTType("org.openxmlformats.wordprocessingml.document") {
            types.append(docx)
        }
        return types
    }

    /// C: 選択したファイル（PDF / DOCX / テキスト / RTF）から文章を取り出し、プレイリストの末尾に追加する。
    private func importFiles(_ urls: [URL]) {
        var items: [PlaylistItem] = []
        var failed: [String] = []
        for url in urls {
            // 他アプリ由来のURLはセキュリティスコープのアクセス開始が必要。
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            if let text = DocumentTextExtractor.text(from: url), !text.isEmpty {
                items.append(PlaylistItem(title: url.deletingPathExtension().lastPathComponent, text: text))
            } else {
                failed.append(url.lastPathComponent)
            }
        }
        speech.addToPlaylist(items)
        if !failed.isEmpty {
            importErrorMessage = failed.joined(separator: "\n")
            showingImportError = true
        }
    }

    /// 音声の表示名（名前・品質、Siri音声なら「Siri」表示）。
    private func voiceLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        let quality: String
        switch voice.quality {
        case .premium:  quality = "プレミアム"
        case .enhanced: quality = "高品質"
        default:        quality = "標準"
        }
        let siri = voice.identifier.lowercased().contains("siri") ? "・Siri" : ""
        return "\(voice.name)（\(quality)\(siri)）"
    }

    private func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

#Preview {
    ContentView()
        .environmentObject(SpeechManager())
}
