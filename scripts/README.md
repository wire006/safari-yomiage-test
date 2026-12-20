# scripts

## rebuild.command — 最新版のダウンロード＆再ビルド＆実機インストール（ダブルクリック）

デスクトップに置いてダブルクリックすると、次をまとめて行います。

1. GitHub から最新のプログラムをダウンロード（初回は clone、以降は pull）
2. ビルド（署名の自動更新つき）
3. 接続中の iPhone へインストールして起動

無料アカウントで約7日ごとに切れる署名の貼り直しにも使えます。

### 準備（最初の1回）

1. 先頭の「設定」を確認します（通常はそのままで動きます）。
   - `REPO_URL` … 取得元の GitHub リポジトリ
   - `BRANCH` … 取得するブランチ（既定 `claude/festive-brahmagupta-5qAvQ`）
   - `PROJECT_DIR` … ダウンロード先（既定 `~/safari-yomiage-test`。無ければ自動で clone）
   - `TEAM_ID` / `BUNDLE_ID` … 空欄なら自動検出
2. デスクトップにコピーして実行権限を付けます:

   ```bash
   cp ~/safari-yomiage-test/scripts/rebuild.command ~/Desktop/YomiagePlayer再ビルド.command
   chmod +x ~/Desktop/YomiagePlayer再ビルド.command
   ```

### 使い方

1. iPhone をケーブルで接続し、ロック解除（必要なら「信頼」）
2. デスクトップの **`YomiagePlayer再ビルド.command`** をダブルクリック
   - 初回のみ Gatekeeper でブロックされたら、**右クリック > 開く** で許可
3. ターミナルが開き、ダウンロード〜ビルド〜インストール〜起動まで自動で進みます

### Team ID / Bundle ID の自動検出

- **Team ID**：プロジェクトの設定 → 前回の値 → キーチェーンの開発証明書 の順に探します。
- **Bundle ID**：プロジェクトの設定 → 前回の値 → `com.example.YomiagePlayer` の順に決めます。
  共有拡張の Bundle ID は自動で「本体の ID`.ShareExtension`」になります。
- 決まった値はリポジトリ内の `.yomiage-signing`（git 管理外）に保存され、次回も使われます。

### 手元の変更について

Xcode で Team などを設定すると、プロジェクトファイルが書き換わってダウンロードの邪魔になります。
スクリプトは、その値を先に読み取ってビルド時に渡したうえで、変更を `git stash` で退避してから
最新版を取り込みます（戻すには `git stash pop`）。

### うまくいかないとき

- 「iPhone が見つかりません」→ 接続・ロック解除・「信頼」・デベロッパモードを確認
- 署名エラー → Xcode > Settings > Accounts に Apple ID があるか確認。
  Bundle ID が他の人と重複している場合は、`BUNDLE_ID` を `com.自分の名前.YomiagePlayer` などに変更
- 「最新版を反映できませんでした」→ 手元に独自のコミットがあります。不要なら表示されたコマンドで消せます
- `devicectl` が無い → Xcode 15 以降が必要。だめなら Xcode から **Run（⌘R）**

> 前提: Xcode 15 以降（`xcrun devicectl` を使用）と git。
> デスクトップの `.command` はコピーなので、スクリプト自体が更新されたときはもう一度コピーしてください。
