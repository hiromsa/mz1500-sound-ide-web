# MZ-1500 Sound IDE 開発進捗・ToDo (`PROGRESS.md`)

本書は、MZ-1500 Sound IDE の**現在のステータス概要**および**未完了の残タスク（ToDo）・引き継ぎメモ**を管理するドキュメントです。
※ 完了した作業の履歴は Git コミット履歴（`git log`）で管理するため、本ファイルへの作業ログ追記は行いません（初期開発期の過去アーカイブのみ [PROGRESS_HISTORY.md](./PROGRESS_HISTORY.md) に凍結保管しています）。

---

## 1. 現在のステータス概要
- **バージョン**: `v0.0.1-beta.166`（シンプルインクリメント方式）
- **テスト通過状況**: 全 57 テストファイル / 736 件パス + 1 skip（`npm test` / Vitest・`src/` 配下）。`tools/` 配下のプローブは `npm run test:probe` に分離（ローカル実行）
- **型検査状況**: エラー 0 件（`npx tsc -b`）
- **主要機能の稼働状況**:
  - Web ネイティブ MML コンパイラ（9ch / 17ch / ワークトラック W1〜W99 対応）
  - 内製 TypeScript Z80 CPU エミュレーションコア & Z80 サウンドドライバ実行環境
  - DCSG (SN76489) / OPM (YM2151) / 8253 BEEP 音源エミュレーション & Web Audio 再生
  - QuickDisk イメージ (`.qdf`) Studio / VFD メーター風 複数曲プレイヤー内包エクスポート（最大 32 曲プレイリスト / 17ch VFD メーター / 8255 キー操作対応）
  - MP4 動画エクスポート（アクティブ曲対象 / 横スクロールピアノロール＋オシロ＋17ch VFD＋48kHz 音声 / WebCodecs + `mp4-muxer`）
  - MIDI ROUTING STUDIO (SMF プレビュー & MML 変換 & 和音自動ボイス分離)
  - MML TRANSFORM (半音・オクターブ移調 & 音量スケーリング & チャンネル置換 / 他方言トラック A-Z 対応)
  - ローカルフォルダオープン (`OPEN LOCAL FOLDER...`) & IndexedDB / localStorage 自動永続化・次回アクセス時完全復元
  - ピッチスイープエディタ (`P-SW`) & 波形ジェネレーター（方向・カーブ曲率・ディレイ・期間・深度）

---

## 2. 残タスク・今後の ToDo 一覧 (Pending Tasks)

### 優先度: 高 (High Priority)
- [ ] **実機 / エミュレータでの試聴・起動確認**
  - 生成された QuickDisk イメージ (`.qdf`) の実機および各種エミュレータでの動作・演奏確認（C# 実装エミュレータ headless CLI でのロード・演奏は確認済み。実機 / GUI での確認が残務）。
  - 実機環境での AudioWorklet / Web Audio 再生挙動のクロスチェック。

### 優先度: 中 (Medium Priority)
- [ ] **ENV 系エディタ 3 兄弟の共通化 (リファクタリング)**
  - `VolEnvelopeEditor` (1,176 行) / `PitchEnvelopeEditor` (1,150 行) / `PitchSweepEditor` (1,129 行) は構造が酷似 (ID 入力 + 波形キャンバス + ループ点 + 試聴シーケンス + MML 反映)。
  - 共通部品 (`EnvelopeTableCanvas` + `useEnvelopePreviewPlayback`) の抽出と、`PITCH_RANGES` 等の定数・波形生成関数の共有化を検討する。
  - 大規模 UI リファクタリングのため**ブラウザでの動作検証 (MCP chrome-devtools-mcp) を伴って実施すること** (2026-09-12 判定)。
- [ ] **TRACK MONITOR の DCSG 出力定位 (左・右・中央) 選択機能 (ユーザー構想 2026-09-11)**
  - DCSG1 (P1-P3 / N1) / DCSG2 (P4-P6 / N2) それぞれの出力定位を左・右・中央から選択できるようにする (あくまでプレビュー用)。
  - **仮想キーボードの `OUT: L/R/C (MONO)` 定位バッジ・発音と連動**させる (ユーザー確定)。
  - 布石実装済み: `AudioFrameMixer.setPsgOutputPlacement(chipIndex, 'left' | 'right' | 'center')` (既定 = 実機配線どおり chip0 = L / chip1 = R)。演奏プレビュー (Player) と仮想キーボード (KeyboardSoundEngine) の双方のミキサーへ同一設定を反映する UI を新設する。
- [ ] **和音（Poly）トラックの複数独立スプリット管理 (別AIへの引継ぎタスク)**
  - 現状の `MidiRouterModal` は単一の `splitTargets: { [voice: number]: string }` を共有しているため、複数和音トラック存在時にスプリット先が同一になる。
  - `WorkTrack` 内部にトラック固有の `splitTargets`（または個別ボイスアサインマップ）を内包化し、トラックごとに独立したスプリット先へ振り分けられるよう内部データ構造を拡張する。
- [ ] **`lkesteloot/trs80` の `z80-test` (1356 テスト) による命令セット全数検証**
  - 実現可能性調査完了済み。テストデータ取り込み + Delegate 実装に加え、**MEMPTR 実装 (コア大規模変更)** が前提要件（詳細は [`docs/specification/web_core_port.md`](./specification/web_core_port.md) §4.5 参照）。

### 優先度: 低 / 環境・運用 (Low Priority / Operations)
- [ ] **MML エディタへの専用コード補完プロバイダー実装 (辞書ベース)** ※優先度: 低 (2026-09-07 ユーザー確定)
  - 不自然な候補の原因だった Monaco 既定ワードベースサジェストは無効化済み (`MmlEditor.tsx` の `options.wordBasedSuggestions: 'off'`)。ただし現状 Ctrl+Space でも何も候補が出ない状態。
  - **実装方針 (2026-09-07 調査・確定済み)**:
    1. `src/utils/mmlCompletion.ts` (新規・ロジック層): MML コマンド辞書 (静的データ: トラック指定子 / ディレクティブ / 音符・休符 / コマンド `o`,`l`,`v`,`t`,`q`,`K`,`D`,`^`,`[`,`]`,`@`系 等 + 説明文) とプレフィックス・文脈フィルタの純粋関数。規模感 約 200〜300 行。
    2. `src/utils/mmlLanguage.ts` へ `monaco.languages.registerCompletionItemProvider` の登録を追加 (約 50 行)。
    3. 文脈判定は既存 `src/utils/mmlCaretParser.ts` (`MmlCaretContext.engine`) を流用。FM トラック内では `@v` (0-127) を優先提示、DCSG トラックでは `v` (0-15) を提示、等の絞り込み。
    4. 候補出し分け: 行頭=トラック指定子 (`P1`-`P6` / `N1`-`N2` / `B1` / `F1`-`F8` / `W1`-`W99`)、`#` 入力=ディレクティブ (`#TITLE` / `#COMPOSER` / `#OCTAVE` / `#OPM` / `#FM`)、`@` 入力=マクロ (`@1` / `@VE1` / `@PE1` / `@v` / `@q` / `@t` / `@WN` / `@IN` / `@PS`)、英字入力=MML コマンド。
    5. 辞書の元ネタ: Monarch トークン定義 (`src/utils/mmlLanguage.ts`) と `docs/specification/mml_reference.md`。
    6. テスト: `src/utils/__tests__/mmlCompletion.test.ts` を `mmlCaretParser.test.ts` のパターンに準拠して新設 (ロジック層は Monaco 非依存でテスト可能に設計)。
- [ ] **GitHub Pages 自動デプロイの設定切替 (ユーザー操作)**
  - GitHub リポジトリの Settings → Pages の Source を `Deploy from a branch` から `GitHub Actions` へ切り替える。
  - 切替後は main ブランチへの push に連動して自動ビルド・デプロイが実行されます（仕様詳細は [`docs/specification/ci_deploy.md`](./specification/ci_deploy.md) 参照）。
- [ ] **MCP `chrome-devtools-mcp` の初回動作確認**
  - 設定済み・未検証（詳細は [`docs/specification/mcp-browser-debug.md`](./specification/mcp-browser-debug.md) 参照）。次回ブラウザデバッグ時に Chrome 接続〜ログ・スクリーンショット取得の流れを検証。

---

## 3. 変更履歴・過去アーカイブの参照先
- **直近〜最新の変更履歴**: Git コミット履歴（`git log`）を参照してください。
- **初期開発期の履歴アーカイブ（凍結済み）**: [PROGRESS_HISTORY.md](./PROGRESS_HISTORY.md)
