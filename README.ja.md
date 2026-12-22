[English](README.md) | **日本語**

<p align="center">
  <img src="docs/app-icon.png" width="104" height="104" alt="AI Usageのアプリアイコン">
</p>

<h1 align="center">AI Usage</h1>

<p align="center"><strong>AIの使用率を、ひと目で。</strong></p>

<p align="center">
  Claude Code、Codex、Grok、Grok Bot、Cursorの使用率とリセット時刻を、macOSのメニューバーとウィジェットで確認できる無料のオープンソースアプリです。
</p>

<p align="center">
  <a href="https://moritouch.com/ai-usage"><strong>macOS版をダウンロード</strong></a>
  · <a href="https://github.com/moritouch/ai-usage/releases/latest">最新リリース</a>
  · <a href="SECURITY.md">セキュリティ</a>
</p>

<p align="center">macOS 14 Sonoma以降 · MIT License</p>

<p align="center">
  <a href="https://moritouch.com/ai-usage">
    <img src="https://moritouch.com/ai-usage/og-ja-v2.png" width="900" alt="AI Usageのメニューバーと使用率表示">
  </a>
</p>

## 主な機能

- **メニューバー** — 常駐アイコンとポップオーバーで、逼迫している使用枠をすぐ確認
- **ウィジェット** — デスクトップに使用率とリセット時刻を表示。小サイズは1エージェント、中サイズは4行まで（枠を複数持つエージェントは複数行を使うため、概ね3エージェント）、大サイズは5エージェントまでで、各バーの下に残りとリセットまでの時間も表示します。表示するエージェントはカード順で決まり、「ウィジェットを編集」から各サイズで表示できる数まで選ぶこともできます
- **複数の使用枠** — Claude Codeの5時間枠・週枠などをエージェントごとに整理
- **カスタマイズ** — 表示するエージェント、カード順、カード名、Dock表示を設定
- **日本語／英語** — アプリ本体とウィジェットで言語設定を共有
- **アプリ内アップデート** — 自動確認と手動の「アップデートを確認…」に対応
- **Staleの案内** — 現在値と確認できない場合に、理由と対処方法を表示

表示は一貫して使用済み割合（`used`）です。バーの伸びと色は、緑から黄・橙・赤へ同じ方向に変化します。

## 対応ツールと取得元

| ツール | 取得元 | 主な表示内容 |
|---|---|---|
| **Claude Code** | Anthropic OAuth usage API | 利用可能な5時間枠・週枠・モデル別枠、リセット時刻、プラン |
| **Codex** | Codex公式クライアント本体（`codex app-server`）。無い場合は`~/.codex/sessions/**/rollout-*.jsonl` | 利用可能なprimary／secondary枠、リセット時刻、プラン |
| **Grok** | `~/.grok/logs/unified.jsonl` | 現在の請求期間の使用率、期間終了時刻、契約種別 |
| **Grok Bot** | 設定からアプリ内でログインしたCursorアカウント | 現在の期間の使用率、リセット時刻、契約種別 |
| **Cursor** | 同じCursorアカウント（ログインは1回で両方に有効） | 現在の請求期間の使用率とリセット時刻 |

Codexは公式クライアントの`codex app-server`を起動し、`/status`と同じ値を尋ねます。`codex`はコマンドラインツールの一般的な配置先と`ChatGPT.app`の中から探すため、CLIと公式アプリのどちらか一方があれば取得できます。`~/.codex`へは何も書き込まず、モデルも動きません。クライアントが無い場合はセッションログを読みますが、こちらはターミナル版Codexを使ったときしか更新されません。Grokは従来どおりローカルログを読む受動的な方式で、Grokを利用してログが更新されるまで表示値も変わりません。

Grok BotとCursorは使用量をMac内に残さないため、共通のアカウントから読み取ります。ログインは1回で両方に有効です。Grok Botの枠はターミナル版Grokとは別です。これらとclaude.aiの予備手段は、いずれも提供元が公開していないエンドポイントに依存しており、仕様変更で取得できなくなることがあります。ターミナル版Claude Codeが使える環境では、そちらでのログインをおすすめします。

Claude Codeは、Claude CodeがmacOS Keychainへ保存した既存の認証情報を使って使用率を取得します。Keychainの読み書きはClaude Codeと同じく`/usr/bin/security`を通します。access tokenの期限が近い場合は、ターミナル版Claude Codeの有無にかかわらず、Claude Codeと同じOAuth token endpointとrefresh lockで安全に更新し、refresh tokenが回転した場合だけ同じKeychain項目へ書き戻します。AI Usage用のAPIキーを別途作成する必要はありません。

`CLAUDE_CONFIG_DIR`で複数のアカウントを使い分けている場合は、ホーム直下の`.claude`で始まるフォルダ（例：`~/.claude-work`）のうち、ターミナル版Claude Codeでログイン済みのものを自動で見つけ、「Claude Code · work」のようにアカウントごとに1枚のカードで表示します。同じアカウント・同じ組織でログインしたフォルダが複数あっても、カードは1枚にまとめます。Keychain項目（`Claude Code-credentials-<ハッシュ>`）、ログイン記録、更新時のロックはフォルダごとに分けて扱い、混ぜません。追加するには、ターミナルで`CLAUDE_CONFIG_DIR=~/.claude-work claude`を実行して一度ログインします。カードの名前は、設定のエージェント一覧で名前をダブルクリックすると変更できます。デスクトップ版アプリだけが使うフォルダにはClaudeのログイン情報が保存されないため、コネクタの認証が保存されていても表示されません。

> [!IMPORTANT]
> Claude CodeのOAuth usage APIは、公開された安定契約を確認できない実験的な依存先です。Claude Code側の変更により、予告なく取得できなくなる可能性があります。

Gemini CLIは、現在のところ必要な使用枠情報をローカルで安全かつ安定して取得できないため未対応です。取得方法を確認できたツールから順次追加する予定です。

## インストール

1. [製品ページ](https://moritouch.com/ai-usage)から、Developer ID署名・Apple公証済みの最新DMGをダウンロードします。
2. DMGを開き、`AI Usage.app`を`Applications`ショートカットへドラッグします。
3. ターミナルで`claude`を実行してClaude Codeへログインします。デスクトップ版アプリはセッションを別の場所に保持し、AI Usageが読む認証情報を作らないため、デスクトップ版だけではClaudeの使用量を取得できません。ログインは一度で済み、以後はAI Usageが自動更新します。Grokは少なくとも一度通常の応答を完了し、ローカルログを更新します。
4. AI Usageを起動します。Claude CodeのKeychain項目は、Claude Code自身と同じmacOSの`/usr/bin/security`を通して読むため、通常は確認ダイアログが出ません。旧版のAI Usageが最後に書き込んだ場合などに`security`名義の確認が出たときは、公証済みの正式版であることを確認してから一度だけ「常に許可」を選びます。拒否した場合は、再確認を押すまで自動では聞き直しません。
5. 設定で言語、エージェントの表示、カード順、アップデート確認を選びます。
6. 必要なら、デスクトップの「ウィジェットを編集」からAI Usageを追加します。カード順に先頭から、小サイズは1エージェント、中サイズは4行、大サイズは5エージェントまでを表示します。変えるには設定でカードを並べ替えるか、ウィジェットを右クリックして「ウィジェットを編集」から選びます。

AI Usageはメニューバーで起動している間に値を収集します。ウィジェットだけでは新しい値を収集できません。

## `Stale`について

`Stale`は、表示中の値が現在のものだとAI Usageで確認できない状態です。取得失敗、観測時刻の欠落・不正、最後の有効な観測から6時間以上経過した場合などに表示されます。

- Claude Code：ログイン状態とKeychainの許可を確認し、ヘルプ画面から再確認
- Codex：CLIか公式アプリのいずれかが入っていれば自動で最新値を取得します。どちらも無い場合はCodexで通常の応答を完了してローカルログを更新
- Grok：Grokで通常の応答を完了してローカルログを更新
- 共通：`Stale`バッジまたはヘッダーのヘルプから、エージェント別の対処方法を確認

## プライバシーと通信

- メニューバー本体は、GrokのローカルログとClaude CodeのKeychain認証情報を読み、Codex公式クライアントを起動するため非サンドボックスです。
- WidgetKit拡張はサンドボックス化され、App Group経由で必要最小限の表示用スナップショットだけを受け取ります。
- **AI Usage自身が外部通信するのは、Claude Code・Grok Bot・Cursorの取得時だけ**です。Claude Codeの認証情報はAnthropicのusage APIとOAuth token endpointにだけ送信し、Grok BotとCursorは設定で保存したセッションをcursor.comのダッシュボードAPIにだけ送信します。
- Codexへの問い合わせは公式クライアントが自身の認証情報で行います。AI Usageは通信せず、Codexの認証情報も読まず、`~/.codex`へ書き込みもしません。モデルは動かないためトークンも消費しません。Grokの収集では通信もトークン消費も発生しません。
- 会話本文、元のJSONLログ、認証情報のコピーをAI Usage運営のサーバーへ送信しません。
- 更新確認を有効にすると、Sparkleが`moritouch.com`の署名済みappcastと公証済みDMGへ接続します。
- OAuth tokenをスナップショット、設定、通常ログへ保存しません。Claudeのカードをアカウントごとにまとめるため、アカウントIDと組織IDから作ったハッシュだけを設定に保存します。ID自体は保存しません。

本体は60秒ごとに収集を試み、Claude CodeのAPI通信には180秒の最小間隔があります。ウィジェットは約10分後の更新をWidgetKitへ要求しますが、実際の更新時刻はmacOSが決定します。

AI UsageはOpenAI、Anthropic、xAI、Appleとは提携していない非公式アプリです。表示値は参考情報で、Appleの公証は機能やプライバシー設計に対する推奨を意味しません。

## アップデート

Sparkle 2.9.6を使用しています。既定では24時間ごとに更新を確認し、設定から自動確認の有効／無効を選ぶか、「アップデートを確認…」でいつでも手動確認できます。Sparkleは署名済みappcastを確認し、Developer ID署名・Apple公証済みのDMGだけを案内します。インストール前にはユーザーが確認します。

過去のバージョンと更新内容は[GitHub Releases](https://github.com/moritouch/ai-usage/releases)にあります。リリース作成・署名・公証・配布の手順は[リリースガイド](docs/RELEASE.md)を参照してください。

## 開発とテスト

Xcodeと[XcodeGen](https://github.com/yonaskolb/XcodeGen)が必要です。リポジトリの設定にはメンテナーのDeveloper Team、bundle identifier、App Groupが含まれています。外部コントリビューターは、それらの署名権限がなくてもCIと同じ署名なしテストを実行できます。

```bash
brew install xcodegen
xcodegen generate
xcodebuild -project AIUsage.xcodeproj -scheme AIUsage \
  -configuration Debug \
  -packageAuthorizationProvider netrc \
  -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGNING_ALLOWED=NO test
```

ローカルでアプリを起動する場合は、`project.yml`、本体とWidgetのentitlements、`Shared/SnapshotStore.swift`にあるDeveloper Team、bundle identifier、App Groupを自分の設定へ一貫して変更し、Xcodeプロジェクトを再生成してください。

開発ビルドは配布用ではありません。Apple Development署名やデバッグ用の`get-task-allow` entitlementを持つ場合があり、再署名・再インストール後にはKeychainの確認が再表示されることがあります。第三者へ配布する場合は、署名・公証済みの正式DMGを使用してください。

## 構成

```text
App/       メニューバー常駐アプリ
Widget/    サンドボックス化されたWidgetKit拡張
Shared/    モデル、収集処理、表示用スナップショット
Tests/     単体テスト
scripts/   開発・statusLine・リリース用スクリプト
```

## 制約

- CodexはCLIも公式アプリも無い場合、Grokは常に、ローカルログが更新されるまで値が変わりません。
- Claude Codeの認証情報を安全に更新できない場合は、最後の有効値を`Stale`として表示し、再ログインを案内します。
- 各サービスの非公開または変更可能なログ・API形式に依存するため、提供元の変更で取得できなくなる場合があります。
- ウィジェットの更新時刻はWidgetKitが決定するため保証されません。新しい値を収集するには本体を起動しておく必要があります。
- 表示値は参考情報です。重要な残量は各サービスの公式画面でも確認してください。

## Issue・Pull Request

バグ報告とPull Requestを歓迎します。公開IssueへOAuth token、Keychain内容、完全なJSONLログ、スナップショット、個人パスを投稿しないでください。

開発環境、Pull Request前の確認、プライバシー上の境界は[コントリビューションガイド](CONTRIBUTING.ja.md)を参照してください。

脆弱性はIssueではなく、[Security Policy](SECURITY.md)に記載したGitHub Private Vulnerability Reportingから非公開で報告してください。

## ライセンス

[MIT License](LICENSE)で提供します。第三者の名称・商標と依存関係には、それぞれの権利・ライセンスが適用されます。
