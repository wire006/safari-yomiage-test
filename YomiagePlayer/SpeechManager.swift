import Foundation
import AVFoundation
import MediaPlayer
import Combine

/// 読み上げ全体を管理するクラス。
///
/// `AVSpeechSynthesizer` をベースに、以下を実現する:
///  - 文単位に分割して読み上げ（途中からの再開＝シークを可能にするため）
///  - `AVAudioSession`（.playback / .spokenAudio）でバックグラウンド再生
///  - `MPNowPlayingInfoCenter` でロック画面・コントロールセンターへ情報表示
///  - `MPRemoteCommandCenter` で再生/一時停止/スキップ/シークバー操作
final class SpeechManager: NSObject, ObservableObject {

    // MARK: - 公開状態（UIバインド用）

    /// 再生中かどうか。
    @Published private(set) var isPlaying = false
    /// 読み上げ進捗（0.0〜1.0）。シークバーにバインドする。
    @Published private(set) var progress: Double = 0
    /// 現在読み上げ対象のテキスト。
    @Published private(set) var fullText: String = ""
    /// プレイリスト（「ファイルから読み込む」で選んだ順）。アプリを閉じると空になる。
    @Published private(set) var playlist: [PlaylistItem] = []
    /// 再生中のプレイリスト項目の ID（プレイリスト外の文章なら nil）。
    @Published private(set) var currentItemID: UUID?
    /// 速度倍率を保存する UserDefaults キー。
    private static let speedKey = "yomiage.speedMultiplier"
    /// 間の長さを保存する UserDefaults キー。
    private static let pauseKey = "yomiage.pauseScale"

    /// ユーザー向けの読み上げ速度の倍率。1.0×＝標準（100%）。範囲は 1.0×〜2.0×。
    /// 変更のたびに UserDefaults へ保存し、次回起動時に復元する。
    @Published var speedMultiplier: Double {
        didSet {
            UserDefaults.standard.set(speedMultiplier, forKey: Self.speedKey)
        }
    }

    /// 文末・段落の「間」の長さ倍率。1＝標準、0＝間なし。範囲は 0〜100（刻み1）。
    /// 変更のたびに UserDefaults へ保存し、次回起動時に復元する。
    @Published var pauseScale: Double {
        didSet {
            UserDefaults.standard.set(pauseScale, forKey: Self.pauseKey)
        }
    }

    /// 実際に AVSpeechUtterance.rate へ渡す値。
    /// 標準(1.0×)で 0.5（＝AVSpeechUtteranceDefaultSpeechRate 相当）になるよう倍率を写像する。
    /// rate と発話速度の関係は非線形なので、％はあくまで目安。
    private var utteranceRate: Float {
        let raw = Float(0.5 * speedMultiplier)
        return min(max(raw, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    /// 端末で利用できる音声の一覧（日本語・高品質を優先して並べ替え済み）。
    @Published private(set) var availableVoices: [AVSpeechSynthesisVoice] = []
    /// 選択中の音声の識別子。nil の場合は日本語の既定音声を使う。
    @Published var selectedVoiceIdentifier: String?

    // MARK: - 内部状態

    /// 読み上げ用シンセサイザー。シーク等のときは作り直して状態をクリーンに保つ。
    private var synthesizer = AVSpeechSynthesizer()

    /// 文（区切り文字を含む）の配列。連結すると元テキストと一致する。
    private var sentences: [String] = []
    /// 各文の先頭が、テキスト全体の何文字目（UTF-16）から始まるか。
    private var startOffsets: [Int] = []
    /// テキスト全体の長さ（UTF-16 単位）。
    private var totalChars = 0

    /// 現在読み上げ中の文インデックス。
    private var currentSentenceIndex = 0
    /// これまでに読み上げた位置（テキスト全体での UTF-16 オフセット）。
    private var spokenGlobalOffset = 0

    /// キューに入れた発話ごとの情報（どの文か・全体の何文字目から始まるか）。
    private struct QueuedUtterance {
        let utterance: AVSpeechUtterance
        let sentenceIndex: Int
        let baseOffset: Int
    }
    private var queued: [ObjectIdentifier: QueuedUtterance] = [:]

    /// 文末の「間」を待ってから次の文を読み始めるための予約。
    /// （iOS の postUtteranceDelay は実機で無視されることがあるため、間はアプリ側で作る）
    private var pendingAdvance: DispatchWorkItem?

    /// 再生中に無音を流し続けるためのエンジン。
    /// 文と文の間（無音）の間もアプリがバックグラウンドで止められないようにする。
    private let silenceEngine = AVAudioEngine()
    private let silencePlayer = AVAudioPlayerNode()
    private var silenceBuffer: AVAudioPCMBuffer?

    /// 1文字あたりの想定秒数。Now Playing の擬似的な総時間・経過時間に使う。
    private let secondsPerChar: Double = 0.13

    /// 擬似的な総再生時間（秒）。
    var duration: Double { Double(totalChars) * secondsPerChar }
    /// 擬似的な経過時間（秒）。
    var elapsedTime: Double { progress * duration }

    // MARK: - 初期化

    override init() {
        // 保存済みの速度倍率を復元（無ければ 1.0×）。範囲外の値は丸める。
        let saved = UserDefaults.standard.object(forKey: Self.speedKey) as? Double
        speedMultiplier = saved.map { min(max($0, 1.0), 2.0) } ?? 1.0
        // 保存済みの間の長さを復元（無ければ 1.0）。範囲外の値は丸める。
        let savedPause = UserDefaults.standard.object(forKey: Self.pauseKey) as? Double
        // 刻み1に合わせて整数に丸める（以前の小数の保存値にも対応）。
        pauseScale = savedPause.map { min(max($0.rounded(), 0.0), 100.0) } ?? 1.0
        super.init()
        synthesizer.delegate = self
        configureAudioSession()
        setupRemoteCommands()
        loadVoices()
    }

    // MARK: - 音声（ボイス）

    /// 端末にある音声のうち**日本語のみ**を読み込む（日本語の Siri 音声も含まれる）。
    /// 高品質なものを上位に並べ、未選択／選択が無効なら最良の日本語音声を既定にする。
    func loadVoices() {
        let japanese = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("ja") }
            .sorted { a, b in
                if a.quality.rawValue != b.quality.rawValue {
                    return a.quality.rawValue > b.quality.rawValue  // 高品質を先に
                }
                return a.name < b.name
            }
        availableVoices = japanese

        // 選択が未設定、または一覧に無い識別子なら、最良（先頭）の音声を既定にする。
        let isValid = selectedVoiceIdentifier.map { id in
            japanese.contains { $0.identifier == id }
        } ?? false
        if !isValid {
            selectedVoiceIdentifier = japanese.first?.identifier
        }
    }

    /// 再生中に音声を切り替えたとき、現在位置で読み直して新しい音声を反映する。
    func applyVoiceChange() {
        if isPlaying {
            seek(toFraction: progress)
        }
    }

    /// 再生中に速度を変えたとき、現在位置で読み直して新しい速度を反映する。
    func applySpeedChange() {
        if isPlaying {
            seek(toFraction: progress)
        }
    }

    /// 現在選択中の音声（なければ日本語の既定音声）。
    private var currentVoice: AVSpeechSynthesisVoice? {
        if let id = selectedVoiceIdentifier,
           let voice = AVSpeechSynthesisVoice(identifier: id) {
            return voice
        }
        return AVSpeechSynthesisVoice(language: "ja-JP")
    }

    // MARK: - テキスト読み込み

    /// 読み上げるテキストを設定する（ペースト等、プレイリスト外の単発の文章）。
    func load(text: String) {
        currentItemID = nil
        loadText(text)
        updatePlaylistCommands()
    }

    /// 文章を読み込んで、先頭・停止状態にする。
    private func loadText(_ text: String) {
        // 進行中の読み上げがあれば、シンセサイザーごと作り直して止める。
        resetSynthesizer()

        fullText = text
        sentences = Self.splitIntoSentences(text)
        startOffsets = []
        var acc = 0
        for s in sentences {
            startOffsets.append(acc)
            acc += (s as NSString).length
        }
        totalChars = acc

        currentSentenceIndex = 0
        spokenGlobalOffset = 0
        stopSilenceKeepAlive()
        isPlaying = false
        progress = 0
        updateNowPlaying()
    }

    // MARK: - プレイリスト

    /// 再生中のプレイリスト項目の位置（プレイリスト外の文章なら nil）。
    var currentItemIndex: Int? {
        guard let id = currentItemID else { return nil }
        return playlist.firstIndex { $0.id == id }
    }

    /// 末尾に追加する。プレイリストの文書を再生していなければ、追加した最初の文書を読み込む。
    func addToPlaylist(_ items: [PlaylistItem]) {
        guard !items.isEmpty else { return }
        let firstNewIndex = playlist.count
        playlist.append(contentsOf: items)
        if currentItemIndex == nil {
            loadItem(at: firstNewIndex, autoplay: false)
        }
        updatePlaylistCommands()
        updateNowPlaying()
    }

    /// 次の文書へ（再生中なら続けて再生、停止中なら読み込みだけ）。
    func playNext() {
        guard !playlist.isEmpty else { return }
        let target = currentItemIndex.map { $0 + 1 } ?? 0
        guard target < playlist.count else { return }
        loadItem(at: target, autoplay: isPlaying)
    }

    /// 前の文書へ。先頭の文書なら、その文書の頭に戻る。
    func playPrevious() {
        guard !playlist.isEmpty else { return }
        guard let index = currentItemIndex else {
            loadItem(at: 0, autoplay: isPlaying)
            return
        }
        if index > 0 {
            loadItem(at: index - 1, autoplay: isPlaying)
        } else {
            seek(toFraction: 0)
        }
    }

    /// 指定位置の項目を削除する。再生中の文書を消した場合は、その位置に来た次の文書を読み込む。
    func removeFromPlaylist(at offsets: IndexSet) {
        let oldIndex = currentItemIndex
        let wasPlaying = isPlaying
        let removingCurrent = oldIndex.map { offsets.contains($0) } ?? false

        for i in offsets.sorted(by: >) where i < playlist.count {
            playlist.remove(at: i)
        }

        if removingCurrent, let old = oldIndex {
            let newIndex = old - offsets.filter { $0 < old }.count
            if newIndex < playlist.count {
                loadItem(at: newIndex, autoplay: wasPlaying)
            } else {
                stopPlaylistPlayback()
            }
        }
        updatePlaylistCommands()
        updateNowPlaying()
    }

    /// 並べ替え（SwiftUI の onMove と同じ指定方法）。
    func movePlaylist(from source: IndexSet, to destination: Int) {
        let moving = source.sorted().map { playlist[$0] }
        var items = playlist
        for i in source.sorted(by: >) { items.remove(at: i) }
        let insertAt = destination - source.filter { $0 < destination }.count
        items.insert(contentsOf: moving, at: min(max(insertAt, 0), items.count))
        playlist = items
        updateNowPlaying()
    }

    /// プレイリストを全削除する。プレイリストの文書を再生中なら停止する。
    func clearPlaylist() {
        let playingFromPlaylist = currentItemID != nil
        playlist.removeAll()
        if playingFromPlaylist {
            stopPlaylistPlayback()
        }
        updatePlaylistCommands()
        updateNowPlaying()
    }

    private func loadItem(at index: Int, autoplay: Bool) {
        guard playlist.indices.contains(index) else { return }
        let item = playlist[index]
        currentItemID = item.id
        loadText(item.text)
        if autoplay {
            play()
        }
    }

    /// プレイリストの再生をやめる（文章は残し、先頭・停止状態にする）。
    private func stopPlaylistPlayback() {
        resetSynthesizer()
        stopSilenceKeepAlive()
        currentItemID = nil
        isPlaying = false
        spokenGlobalOffset = 0
        progress = 0
        updateNowPlaying()
    }

    /// ロック画面の左右ボタン。2件以上あるときは「前/次の文書」、それ以外は「15秒戻る/進む」。
    /// （iOS は左右に1組しか出さず、15秒ボタンが有効だとそちらが優先されるため切り替える）
    private func updatePlaylistCommands() {
        let center = MPRemoteCommandCenter.shared()
        let usePlaylistButtons = playlist.count >= 2
        center.nextTrackCommand.isEnabled = usePlaylistButtons
        center.previousTrackCommand.isEnabled = usePlaylistButtons
        center.skipForwardCommand.isEnabled = !usePlaylistButtons
        center.skipBackwardCommand.isEnabled = !usePlaylistButtons
    }

    // MARK: - 再生コントロール

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard totalChars > 0 else { return }
        try? AVAudioSession.sharedInstance().setActive(true)

        if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            startSilenceKeepAlive()
        } else if !synthesizer.isSpeaking {
            // 最後まで読み終わっている場合は先頭から。
            let from = spokenGlobalOffset >= totalChars ? 0 : spokenGlobalOffset
            beginSpeaking(fromGlobalOffset: from)
        }
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        cancelPendingAdvance()   // 文と文の間（待ち時間中）に止めた場合も確実に止める
        if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        }
        stopSilenceKeepAlive()
        isPlaying = false
        updateNowPlaying()
    }

    /// 指定の割合（0.0〜1.0）へシークする。シークバー・ロック画面スクラブ共通の入口。
    func seek(toFraction fraction: Double) {
        guard totalChars > 0 else { return }
        let clamped = min(max(fraction, 0), 1)
        let target = Int((clamped * Double(totalChars)).rounded())

        let shouldResume = isPlaying

        // 現在の読み上げを確実に止めるため、シンセサイザーを作り直す。
        // （stop→即再生はシンセが固まることがあるため、毎回クリーンな状態にする）
        resetSynthesizer()

        spokenGlobalOffset = target
        progress = clamped

        if shouldResume {
            beginSpeaking(fromGlobalOffset: target)
        } else {
            updateNowPlaying()
        }
    }

    /// 秒数ぶんスキップ（ロック画面の早送り/巻き戻し用）。
    func skip(by seconds: Double) {
        guard duration > 0 else { return }
        let newElapsed = min(max(elapsedTime + seconds, 0), duration)
        seek(toFraction: newElapsed / duration)
    }

    // MARK: - 内部: 発話の開始

    /// シンセサイザーを作り直して、確実に停止＆クリーンな状態にする。
    /// 古いインスタンスはデリゲートを外して破棄するので、遅れて届くコールバックの影響を受けない。
    private func resetSynthesizer() {
        cancelPendingAdvance()
        synthesizer.delegate = nil
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        queued.removeAll()
    }

    private func beginSpeaking(fromGlobalOffset offset: Int) {
        guard totalChars > 0 else { return }
        cancelPendingAdvance()
        try? AVAudioSession.sharedInstance().setActive(true)
        startSilenceKeepAlive()
        let clamped = min(max(offset, 0), totalChars)
        let idx = sentenceIndex(forGlobalOffset: clamped)
        currentSentenceIndex = idx
        let local = clamped - startOffsets[idx]
        isPlaying = true
        enqueueSentence(idx, fromLocalOffset: local)
        updateNowPlaying()
    }

    private func cancelPendingAdvance() {
        pendingAdvance?.cancel()
        pendingAdvance = nil
    }

    // MARK: - 無音の再生（バックグラウンドで止められないようにする）

    private func startSilenceKeepAlive() {
        if silenceBuffer == nil {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410) else { return }
            buffer.frameLength = buffer.frameCapacity
            // 0.1秒分の完全な無音データを用意する。
            if let channels = buffer.floatChannelData {
                for ch in 0..<Int(format.channelCount) {
                    channels[ch].initialize(repeating: 0, count: Int(buffer.frameLength))
                }
            }
            silenceEngine.attach(silencePlayer)
            silenceEngine.connect(silencePlayer, to: silenceEngine.mainMixerNode, format: format)
            silenceBuffer = buffer
        }
        guard !silenceEngine.isRunning, let buffer = silenceBuffer else { return }
        do {
            try silenceEngine.start()
        } catch {
            return
        }
        silencePlayer.scheduleBuffer(buffer, at: nil, options: .loops)
        silencePlayer.play()
    }

    private func stopSilenceKeepAlive() {
        guard silenceBuffer != nil else { return }   // まだ一度も開始していない
        silencePlayer.stop()
        if silenceEngine.isRunning { silenceEngine.stop() }
    }

    private func enqueueSentence(_ index: Int, fromLocalOffset local: Int) {
        guard index >= 0, index < sentences.count else { return }
        let ns = sentences[index] as NSString
        let safeLocal = min(max(local, 0), ns.length)
        let sub = safeLocal < ns.length ? ns.substring(from: safeLocal) : ""

        // 記号や空白だけの断片は無音にする（「！」を“感嘆符”と読まないための保険）。
        // 文字（かな・漢字・英数字）を含むものだけ読み上げる。
        let speakable = !sub.isEmpty && sub.rangeOfCharacter(from: .alphanumerics) != nil
        let utterance = AVSpeechUtterance(string: speakable ? sub : " ")
        utterance.voice = currentVoice
        utterance.rate = utteranceRate
        // 文末の「間」は didFinish 後にアプリ側で待つので、ここでは設定しない。

        queued[ObjectIdentifier(utterance)] = QueuedUtterance(
            utterance: utterance,
            sentenceIndex: index,
            baseOffset: startOffsets[index] + safeLocal)
        synthesizer.speak(utterance)
    }

    /// 文の終わり方に応じた標準の「間」（秒）。pauseScale を掛けて使う。
    private func basePause(for sentence: String) -> Double {
        guard let last = sentence.last else { return 0 }
        if last == "\n" { return 0.015 }               // 段落（改行）
        if "。！？!?．.".contains(last) { return 0.01 }  // 句点・文末
        return 0                                       // 区切りで終わらない（最終文など）
    }

    private func finishPlayback() {
        cancelPendingAdvance()

        // プレイリストの文書を読み終えたら、次の文書を続けて再生する。
        // （読み上げ完了の通知の最中にシンセサイザーを作り直さないよう、次のループで行う）
        if let index = currentItemIndex, index + 1 < playlist.count {
            let nextID = playlist[index + 1].id
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let next = self.playlist.firstIndex(where: { $0.id == nextID }) {
                    self.loadItem(at: next, autoplay: self.isPlaying)
                } else {
                    self.endPlayback()   // 待っている間に次の文書が削除された
                }
            }
            return
        }

        endPlayback()
    }

    /// 最後まで読み終えた状態にして止める。
    private func endPlayback() {
        stopSilenceKeepAlive()
        isPlaying = false
        spokenGlobalOffset = totalChars
        progress = 1
        updateNowPlaying()
    }

    /// グローバルオフセットを含む文のインデックスを返す。
    private func sentenceIndex(forGlobalOffset offset: Int) -> Int {
        guard !startOffsets.isEmpty else { return 0 }
        if offset >= totalChars { return sentences.count - 1 }
        var lo = 0
        var hi = startOffsets.count - 1
        var result = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if startOffsets[mid] <= offset {
                result = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return result
    }

    // MARK: - オーディオセッション

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        // .playback でロック・バックグラウンドでも音を出す。.spokenAudio は読み上げ向け。
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
    }

    // MARK: - リモートコマンド（ロック画面 / コントロールセンター）

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak self] _ in
            self?.play(); return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause(); return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause(); return .success
        }

        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            self?.skip(by: 15); return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            self?.skip(by: -15); return .success
        }

        // プレイリストの前/次の文書（2件以上のときだけ有効にする）
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.playNext(); return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.playPrevious(); return .success
        }
        updatePlaylistCommands()

        // ★ ロック画面のシークバー（スクラブ）を有効化する。
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self,
                  let e = event as? MPChangePlaybackPositionCommandEvent,
                  self.duration > 0 else { return .commandFailed }
            self.seek(toFraction: e.positionTime / self.duration)
            return .success
        }
    }

    // MARK: - Now Playing 情報の更新

    private func updateNowPlaying() {
        var info: [String: Any] = [:]
        if let index = currentItemIndex {
            info[MPMediaItemPropertyTitle] = playlist[index].title
            info[MPMediaItemPropertyArtist] = "プレイリスト \(index + 1)/\(playlist.count)"
        } else {
            info[MPMediaItemPropertyTitle] = "ページの読み上げ"
            info[MPMediaItemPropertyArtist] = "Yomiage Player"
        }
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - 文分割

    /// テキストを文（区切り文字を含む）に分割する。連結すると元テキストに一致する。
    static func splitIntoSentences(_ text: String) -> [String] {
        let delimiters: Set<Character> = ["。", "！", "？", "!", "?", "\n", "．", "."]
        let chars = Array(text)
        var result: [String] = []
        var current = ""
        for (i, ch) in chars.enumerated() {
            current.append(ch)
            if delimiters.contains(ch) {
                // 「！？」など区切りが連続する場合は同じ文にまとめる。
                // こうしないと記号だけが単独の文になり、「感嘆符」「疑問符」と
                // 記号名で読み上げられてしまう。
                let nextIsDelimiter = i + 1 < chars.count && delimiters.contains(chars[i + 1])
                if !nextIsDelimiter {
                    result.append(current)
                    current = ""
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result.isEmpty ? [text] : result
    }
}

// MARK: - AVSpeechSynthesizerDelegate

extension SpeechManager: AVSpeechSynthesizerDelegate {

    /// 発話を読み始めたときに呼ばれる。現在の文を更新する。
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didStart utterance: AVSpeechUtterance) {
        guard let info = queued[ObjectIdentifier(utterance)] else { return }
        currentSentenceIndex = info.sentenceIndex
    }

    /// 読み上げ位置が進むたびに呼ばれる。進捗の追従に使う。
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           willSpeakRangeOfSpeechString characterRange: NSRange,
                           utterance: AVSpeechUtterance) {
        guard let info = queued[ObjectIdentifier(utterance)] else { return }
        spokenGlobalOffset = info.baseOffset + characterRange.location + characterRange.length
        progress = totalChars > 0
            ? min(1, Double(spokenGlobalOffset) / Double(totalChars))
            : 0
        updateNowPlaying()
    }

    /// 1文を読み終えたときに呼ばれる。文末の「間」だけ待ってから次の文を読み始める。
    /// シーク・読み込み時は古いシンセサイザーのデリゲートを外してあるため、
    /// 中断由来の通知がここへ届くことはない。
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        guard let info = queued.removeValue(forKey: ObjectIdentifier(utterance)) else { return }
        let next = info.sentenceIndex + 1
        guard next < sentences.count else {
            finishPlayback()
            return
        }

        // 位置を次の文の先頭に合わせる（間の途中で一時停止しても、次の文から再開できる）。
        spokenGlobalOffset = startOffsets[next]
        progress = totalChars > 0 ? Double(spokenGlobalOffset) / Double(totalChars) : 0
        updateNowPlaying()

        let delay = basePause(for: sentences[info.sentenceIndex]) * pauseScale
        guard delay > 0 else {
            enqueueSentence(next, fromLocalOffset: 0)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isPlaying else { return }
            self.pendingAdvance = nil
            self.enqueueSentence(next, fromLocalOffset: 0)
        }
        pendingAdvance = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
