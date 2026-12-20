import Foundation

/// プレイリストの1項目。ファイルから取り出した文章をそのまま持つ。
/// （元ファイルへのアクセス権を持ち続けなくてよいよう、文章ごと保持する）
struct PlaylistItem: Identifiable, Equatable {
    let id = UUID()
    /// 表示名（拡張子を除いたファイル名）
    let title: String
    /// 読み上げる文章
    let text: String
}
