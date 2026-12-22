# AudioRouting

アプリごとの音声出力先を、メニューバーから切り替える macOS アプリです。
システム全体の出力先はそのままに、「Spotify はヘッドホン、Zoom はスピーカー」のようにアプリ単位で振り分けます。

- macOS 14.2 以上 / Apple Silicon（arm64）
- メニューバー常駐（Dock には出ません）
- Core Audio の Process Tap → Aggregate Device → IOProc で、アプリの音を指定デバイスへ流します（元の出力はミュート）

## 使い方

1. メニューバーのスピーカーアイコンを開く
2. 初回は「アクセスを許可…」から「システム音声の録音」を許可する
3. 「音を出しているアプリ」の各アプリで、出力先（「既定の出力」または接続中のデバイス）を選ぶ

- 一覧に出るのは、いま音を出しているアプリと、出力先か音量を保存済みで起動中のアプリです。
- ブラウザなどのヘルパープロセス（Safari の `com.apple.WebKit.GPU`、Chrome Helper など）は親アプリにまとめて扱います。
- 出力先のデバイスが外れると既定の出力に戻り、再接続すると保存した設定どおりに戻ります。未接続のデバイスは最後に見た名前で表示します。
- ヘルパープロセスが増減しても Tap を作り直さず、対象プロセスだけ更新します（音切れ・元スピーカーへの音漏れを防ぐ）。出力先を変えるときは新しいルートを作ってから古いルートを止めます。
- ルートの開始に失敗したときは 2・5・15・30 秒後に自動で再試行し、それでも駄目なら出力先を選び直すまで待ちます。
- 一覧に出ていても実際には動かない出力デバイス（音声の通信が始まらないモニターなど）は「切り替えに失敗」と表示し、同じ間隔で再試行します（0.4.2〜）。
- 出力デバイスをつなぎ直すと、そのデバイスへのルートだけを作り直し、止まっていた再試行もやり直します。
- ルートの停止は裏で行うので、反応しないデバイスがあってもメニューは固まりません。
- 動作中のルートの IO が止まったら作り直します。スリープ復帰後はすべてのルートを、新しいものが動いてから古いものと入れ替えます。
- 出力デバイスの推奨ステレオチャンネル（Audio MIDI 設定の「スピーカーを構成」）に書き込みます。
- 「保存済みの設定」サブメニューで、起動していないアプリの設定も確認・削除できます。
- メニューバーのアイコン: 通常はスピーカー、振り分け中は塗りつぶし、失敗や許可不足があると警告マークになります。
- 選んだデバイスがシステムの既定出力と同じときは、アプリの音量が 100% なら Tap を作りません（そのまま既定出力で鳴ります）。
- 「ログイン時に起動」はメニューで切り替えます（初期値はオフ）。
- 設定は UserDefaults の `AppRoutingSettings` に JSON で保存されます（`routes`: バンドルID → デバイスUID、`deviceNames`: デバイスUID → 名前。`deviceNames` のない古い設定もそのまま読めます）。

## アプリごとの音量（0.5.0〜）

各アプリのメニューの「音量」で、そのアプリだけの音量（100〜0%、10% 刻み）と消音を選べます。

- 出力先とは別に設定でき、既定の出力で鳴っているアプリにも、別のデバイスへ振り分けたアプリにも効きます。
- 既定の出力で鳴っているアプリの音量を下げると、そのアプリだけを Tap して既定の出力へ流します。100% で消音でなければ Tap は作りません。
- Mac 全体の音量（下記）とは掛け合わせになります（全体 50% × アプリ 50%）。アプリの音量を元より大きくすることはできません。
- 音量の変更では Tap を作り直しません。目盛りは Mac 全体の音量と同じ 2 乗です。
- 設定は `AppRoutingSettings` の `appVolumes`（バンドルID → `volume`・`muted`）に保存し、アプリの再起動後も残ります。
- 「システム音声の録音」の許可が必要です。リモート操作からはまだ変えられません。

## Mac 全体の音量（ソフトウェア、0.4.0〜）

HDMI（テレビ・キャプチャー機器など）のように音量を変えられない出力では、macOS の音量を動かしても何も変わりません。
メニューの「Mac 全体の音量（ソフトウェア）」で音量（100〜0%）と消音を選ぶと、AudioRouting がほかのアプリの音をまとめて
（グローバルな Process Tap、元の出力はミュート）その音量にして既定の出力へ流します。

- 100% で消音でないときは Tap を作りません（音の経路に何も足しません）。
- 音量の変更では Tap を作り直さず、IOProc の中で音量だけ変えます（バッファーの間で徐々に変えるのでプツッと鳴りません）。
- 既定の出力が変わったら、新しい出力へのルートを作ってから古いものを止めます。
- 別のデバイスへ振り分けたアプリ（例: 既定の出力が HDMI のとき Mac 本体のスピーカーへ振り分けたミュージック）にも、同じ音量がかかります（0.4.1〜。そのアプリのルートの IOProc で音量を変えます）。AudioRouting 自身の音は対象外です。
- 音量の目盛りは 2 乗（50% ≒ -12 dB）です。設定は `AppRoutingSettings` の `softwareVolume`・`softwareMuted` に保存します。
- 「システム音声の録音」の許可が必要です。

### 音量キー（0.6.0〜）

メニューの「音量キーで Mac 全体の音量を変える」をオンにすると、キーボードの音量キーと消音キーで上の音量を 5% ずつ変えられます（初期値はオフ）。

- 既定の出力が音量を変えられないデバイス（HDMI・DisplayPort）のときだけ働きます。振り分けたアプリにも同じ音量がかかります。
- 既定の出力が音量を変えられるデバイス（Mac 本体のスピーカーやヘッドフォン）のときは、キーをそのまま macOS に渡します。この音量は、別のデバイスへ振り分けたアプリにはかかりません。
- キーを macOS より先に受け取るため、「アクセシビリティ」の許可が必要です。
- コントロールセンターの音量スライダーは、音量を変えられない出力では使えないままです。

## ディスプレイの音声を止めない（0.7.0〜）

macOS 27 では、HDMI・DisplayPort の音声は同時に 1 台しか鳴りません。2 台目をつなぐと、先に鳴っていたほうの音声が止まります（27.3 / M1 で確認）。

2 台が一瞬でも同時に動くと、先に動いていたほうの転送が途中で固まり、「ジジッ」という雑音になります。そのため切り替えるときは、元のディスプレイを完全に止めてから次を動かします。そのあいだ（約 0.1 秒）は、アプリの音を消したまま、既定の出力を Mac 本体に移して待たせます。macOS のサウンド設定で切り替えたときは、macOS が先に動かすため、わずかに重なることがあります。

出力を切り替えるときは、今の音をフェードアウトさせ、切り替え先のディスプレイが音声信号を受け取れる状態になるまで（0.8 秒）無音にしてから、フェードインします。そのため、ディスプレイを 2 台つないでいて、既定の出力がディスプレイのときは、音量が 100 でも音声を AudioRouting に通しておきます（音が鳴っていないあいだは動きません）。

- 使っているディスプレイの音声が止まると、数秒以内に自動で復旧します。音声の形式（ビット数）を一瞬変えて戻すだけなので、画面は消えません。ドライバーの転送カウンター（`DCPAVAudioDriver` の `TransferCount`）で動いているかを見ます。
- 2 台のディスプレイを同時に使う設定になっているときは、最後に選んだほうを鳴らします。鳴らせないほうへ振り分けたアプリは、メニューに「同時に鳴らせないため…」と表示し、既定の出力で鳴らします。
- 鳴らせないほうが Mac の既定の出力だったときは、鳴らすほうを一時的に既定の出力にします。不要になったとき（振り分けをやめた、ディスプレイを外した、AudioRouting を終了した）に元へ戻します。
- 通知音などの効果音の出力先が鳴らせないほうになっているときも、同じように一時的に移します（そのままだと、通知音が鳴るたびに、鳴っているほうの音声が止まります）。
- 使っていないほうのディスプレイは、音声をすぐ始められるように前もって準備しておきます（しないと、切り替えたときに約 10 秒無音になります）。

## リモート操作（MacRemoteViewer などから）

ネットワークの待ち受けは作らず、ファイルで受け渡しします。SSH でログインできる相手（自分の PC の MacRemoteViewer など）が使えます。

```
~/Library/Application Support/AudioRouting/Remote/status.json      アプリが書く（変化したときだけ）
~/Library/Application Support/AudioRouting/Remote/requests/*.json   ほかのプログラムが置く（置かれるとすぐに読んで削除）
```

- `status.json`: `devices`（`uid`・`name`）、`apps`（`bundleID`・`name`・`running`・`playing`・`deviceUID`・`state`・`message`）、
  `defaultOutputUID`、`permission`、`pid`、`softwareVolume`（`volume`・`muted`・`state`（off/on/needsPermission/noDevice/failed）・`message`、0.4.0〜）。`apps` は音声クライアントを持つ起動中のアプリと、出力先を保存済みのアプリです。終了時に削除します。
- 依頼: `{"bundleID":"com.spotify.client","deviceUID":"<uid>"}`。`deviceUID` が `null` か空なら「既定の出力」に戻します。
  Mac 全体の音量は `{"volume":40,"muted":false}`（どちらか片方でも可、0.4.0〜）。
  ファイル名の順に適用します。書きかけを読まないよう、`.` で始まる名前で書いてから `*.json` に名前を変えてください。
- フォルダーは所有者だけが読み書きできます（0700）。

## ビルドとインストール

必要なもの: Xcode（Swift 6）、XcodeGen 2.46 以上、署名用の証明書（下記）

XcodeGen は次のどちらかで用意します（`scripts/xcodegen.sh` は `tools/xcodegen/` → PATH の順に探します）。

- [XcodeGen のリリース](https://github.com/yonaskolb/XcodeGen/releases) から `xcodegen.zip`（2.46.0 で確認）を落として展開し、
  `tools/xcodegen/bin/xcodegen` になるように置く（`tools/` は `.gitignore` 済み）
- または `brew install xcodegen`

```bash
scripts/build-app.sh            # Release ビルド → /Applications/AudioRouting.app に入れ替え
scripts/build-app.sh ~/Applications   # 入れる場所を変える場合
```

ビルドしたアプリは一度インストール先の一時名にコピーし、署名を確認してから、起動中のアプリを終了して入れ替えます。

`project.yml` が正で、`AudioRouting.xcodeproj` は生成物です（`scripts/xcodegen.sh generate`）。

### 署名

「システム音声の録音」の許可はアプリの署名に結びつきます。ad-hoc 署名だとビルドのたびに許可が外れるため、
ログインキーチェーンの自己署名証明書 **AudioRouting Local Signing**（種類: コード署名、コード署名を「常に信頼」）で署名しています。
証明書は `/System/Library/CoreServices/Certificate Assistant.app` で作れます。確認:

```bash
security find-identity -v -p codesigning
```

## テスト

```bash
scripts/test.sh
```

`scripts/test.sh` はプロジェクトを生成（`xcodegen generate`）してから次を実行します。`xcodebuild` を直接使う場合も、
`project.yml` やファイル構成を変えたあとは先に `scripts/xcodegen.sh generate` が必要です。

```bash
xcodebuild test -project AudioRouting.xcodeproj -scheme AudioRouting -destination 'platform=macOS,arch=arm64' -derivedDataPath build
```

単体テストだけなら `scripts/test.sh -skip-testing:AudioRoutingTests/IntegrationTests -skip-testing:AudioRoutingTests/EndToEndTests`。
GitHub Actions（`.github/workflows/test.yml`）は macOS ランナーでこの単体テストを ad-hoc 署名で実行します。
テストホストとして起動したアプリは、保存済みの設定でルートを作ったり監視を始めたりしません（セルフテスト時も同じ）。

同じフォルダで複数の xcodebuild を同時に走らせないでください（`build/` と Tap の数が衝突します）。

- 単体テスト: Core Audio を `AudioSystem` プロトコルの裏に隠し、モックで RoutingManager・設定保存・デバイス切断/再接続・アプリ終了・権限・IOProc のバッファコピーなどを検証
- 結合テスト（`IntegrationTests`・`EndToEndTests`）: 実 Core Audio で `afplay` の音を Tap → Aggregate → 出力へ流し、音が届くことと Tap/Aggregate が残らないこと、
  Tap の対象プロセスをその場で更新しても IO が止まらないこと、既定以外の出力デバイスへのルート、2つの音を2台へ同時に分けても混ざらないこと、素早い連続切り替えを確認。権限や出力デバイスがない環境では `XCTSkip`

### セルフテスト（インストール済みアプリで実行）

```bash
open -W -n -a /Applications/AudioRouting.app --args --self-test /tmp/audiorouting-self-test.txt
cat /tmp/audiorouting-self-test.txt
```

インストール済みアプリ自身の許可で、`afplay` の検出、ルーティング、音が届くこと、Tap のその場更新、後始末を確認します。
つながっているすべての出力デバイスへのルーティングを確認します。

## 既知の制約

- 権限の確認・要求に非公開 API（TCC の `TCCAccessPreflight` / `TCCAccessRequest`）、ヘルパーの親アプリ判定に
  `responsibility_get_pid_responsible_for_pid` を使っています。自分の Mac で使う前提で、App Store には出せません。
- 出力デバイス側の入力（ヘッドセットのマイクなど）は IOProc で使わない設定にしていますが、Bluetooth ヘッドセットでの通話モード切り替えへの効果は実機で未確認です。
- ログは `log stream --predicate 'subsystem == "local.audiorouting"'` で見られます。
- 1つのアプリは1つの出力デバイスにのみ流せます。入力（マイク）のルーティングはありません。
- バンドルIDのないコマンドラインツール（`afplay` など）はメニューに出ません。
- 停止直後は Core Audio の一覧に Tap/Aggregate が少し残って見えます（削除自体は成功しており、すぐ消えます）。
