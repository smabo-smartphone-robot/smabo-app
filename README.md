# smabo-app

*[English](./README_en.md) / 日本語*

> **smabo（スマボ）** は、手のひらサイズのスマホロボット（スマートフォンロボット）です。手持ちのスマホが顔とセンサーになり、工具なしでブロックのように組み立てられます。
> このリポジトリは smabo のスマホアプリ（Flutter）です。使い方は [製作ガイド](https://smabo-smartphone-robot.github.io/guides/smabo-app/)、ほかのリポジトリは [smabo-smartphone-robot](https://github.com/smabo-smartphone-robot) を見てください。
>
> *smabo is a palm-sized smartphone robot: your phone becomes its face and sensors, and it snaps together without tools. This repository is the smartphone app (Flutter). Guides: [smabo-smartphone-robot.github.io](https://smabo-smartphone-robot.github.io/)*

ESP32ロボット用スマートフォンアプリ（Flutter製）。

スマートフォンがロボットの「顔」になり、センサ（IMU・GPS・カメラ）と音声のインタフェースを担います。
アプリの中でサーバー（`packages/smabo_hub`）も動かすので、smabo-app と smabo-esp32 だけでロボットが動きます。
ESP32 とブラウザ（smabo-web）はこのスマホにつなぎます。smabo-web もアプリに入っていて、スマホから配ります。
走行・サーボの操作や ESP32 の設定は smabo-web で行います。

---

## 全体の中での位置

オレンジの枠がこのリポジトリです。ESP32・smabo-web・外部のプログラムは、スマホの中のサーバーにつなぎます。

```mermaid
flowchart LR
  subgraph phone["📱 スマホ"]
    app["📱 smabo-app<br/>顔・センサー・音声認識・画像処理"]
    hub["サーバー :9090<br/>（アプリの中）"]
  end
  web["🖥️ smabo-web<br/>ブラウザ"]
  esp["🔌 smabo-esp32<br/>モータ・サーボ・LiDAR"]
  ext["🤖 機能拡張（PC のプログラム）<br/>smabo-ros など"]
  app <-->|WebSocket| hub
  web <-->|WebSocket| hub
  esp <-->|WebSocket| hub
  ext <-->|WebSocket| hub
  app -.->|"カメラ映像（WebRTC）"| web
  classDef here fill:#fde7c8,stroke:#d9822b,stroke-width:3px,color:#222
  class app here
```


## 機能概要

| 機能 | 説明 |
|------|------|
| **サーバー** | ESP32・smabo-web・外部のプログラムがつなぐ WebSocket（`:9090`、rosbridge v2.0 互換）。smabo-web の画面も同じポートで配る。`smabo-app.local` という名前で見つかる（mDNS）。スリープするとサーバーも止まるので、アプリを前面に出している間は画面を消さない |
| **顔表示** | カスタマイズ可能な2Dアニメーション顔（表情・色・形・まぶた・回転）。`/expression`（id と表情の名前の JSON。結果は `/expression/result`）で表情、`/look_at`（PoseStamped）で視線を切替 |
| **センサ送信** | IMU（`/imu/data`）・GPS（`/gps/fix`）を送信 |
| **カメラ映像** | WebRTC で smabo-web へ映像を送信。画像処理（顔・色・ArUco・QR）もスマホで行い、結果を `/vision/detections`・`/vision/markers` で送る |
| **音声入力** | ウェイクワード「smabo」（または画面タップ）のあとの発話をスマホで文字にして `/speech/recognized` で送る |
| **発話** | `/speech/say`（id と文章の JSON）を受信して TTS で読み上げ、吹き出しを表示。結果（話し終えた・話さなかったなど）を `/speech/say/result` に返す |
| **オドメトリ** | ESP32 の車輪の速さ（`/wheel_vel`）から位置と向きを計算して `/odom` で送る。設定の「オドメトリを計算する」でオフにできる（smabo-web にオドメトリが出なくなる） |
| **外部に送信するデータ** | PC などで動く外部のプログラム（例: smabo-ros）がつながっているとき、認識した文字・画像処理の結果・映像・音声データ・オドメトリ・車輪の速さのうち、設定で選んだものを送る。スマホで処理した結果の代わりに元のデータ（音声・映像・車輪の速さ）を送れば、外部のプログラムが自分で処理できる |

---

## アーキテクチャ

```
スマートフォン (smabo-app)
│
├── UI層
│   ├── 顔画面        — 表情アニメーション（全画面）
│   ├── ステータスバー — ESP32・外部のプログラムの接続状態・音声状態
│   ├── センサ切替    — Voice / Camera / IMU / GPS の ON/OFF
│   ├── 顔の設定      — 目の形・色・表情の編集
│   └── 設定画面      — 言語・接続・カメラ・IMU・音声・表示
│
├── State層
│   └── AppState (Provider)
│
├── Services
│   ├── hub_service.dart     — サーバー（packages/smabo_hub）と mDNS
│   ├── sensor_service.dart  — IMU / GPS
│   ├── webrtc_service.dart  — カメラ映像（WebRTC）
│   ├── vision_service.dart  — 画像処理
│   ├── speech_service.dart  — ウェイクワード検出・音声認識・録音
│   └── tts_service.dart     — 読み上げ
│
├── Core層
│   ├── connection/connection_manager.dart — サーバーへの接続（アプリの中の 127.0.0.1）
│   ├── wire/ws_client.dart     — ROS非依存WebSocketクライアント
│   ├── wire/ros_compat.dart    — rosbridgeフォーマット互換レイヤ（ここだけ）
│   └── models/                 — FaceConfig, FaceExpression など
│
└── packages/smabo_hub     — サーバー（純粋な Dart。PC でも `dart run smabo_hub` で動く）
```

### 通信プロトコル

アプリの各部分は、アプリの中のサーバー（`ws://127.0.0.1:9090`）に WebSocket（rosbridge v2.0 互換 JSON）でつなぎます。
ESP32・smabo-web・外部のプログラムは、同じサーバーにスマホのアドレス（`smabo-app.local:9090` など）でつなぎます。

送信するトピックには送信元 prefix `/app` が付きます（サーバーが剥がして再配信）。

- 送信: `/imu/data`, `/gps/fix`, `/speech/recognized`, `/speech/audio`, `/vision/detections`, `/vision/markers`, `/webrtc/offer`, `/webrtc/app_ice`, `/phone/config`, `/phone/config_url`, `/speech/say/result`, `/expression/result`
- 受信: `/look_at`, `/expression`, `/speech/say`, `/webrtc/answer`
- 接続のたびに、送信トピックを `advertise`、受信トピックを `subscribe` します（表は `lib/core/wire/ros_compat.dart` の `RosProtocol`）

カメラ映像は WebSocket ではなく WebRTC で送ります（シグナリングだけサーバーを通る）。

つないでからのやり取りは次のとおりです。

```mermaid
sequenceDiagram
  participant C as クライアント（ESP32・smabo-web・アプリの各部分など）
  participant S as サーバー（smabo_hub :9090）
  participant O as ほかのクライアント
  C->>S: advertise（送るトピック）・subscribe（受けるトピック）
  C->>S: /hello（プロトコル番号）
  S-->>C: /server/info
  C->>S: publish /app/imu/data など（送信元 prefix 付き）
  S->>O: prefix を外した /imu/data を、subscribe している相手へ
```


### 設定の REST API（ポート 8081）

ESP32 と同じく、設定は REST で読み書きできます。smabo-web の Config タブ（Phone 欄）はこれを使います。smabo-sim のスマホも同じ API を持つので、実機とシミュレータを同じ画面で設定できます。

| | |
|---|---|
| `GET /config` | 設定全体（JSON） |
| `POST /config` | 一部だけの JSON を送ると、その項目だけ変える。返事は `{"ok": true, "ignored": [...]}`（知らない項目・読み取り専用の項目・型の違う値は無視して返す） |
| `/app/phone/config_url` | `http://<スマホのIP>:8081`。接続時と 5 秒ごと |
| `/app/phone/config` | 設定全体（JSON 文字列）。接続時と、変わるたび（アプリの設定画面で変えても、REST で変えても） |

```json
{
  "http":    {"port": 8081},
  "sensors": {"imu": {"enabled": false, "rate_hz": 20}, "gps": {"enabled": false},
              "camera": {"enabled": false, "front": true, "send_results": true, "send_video": false}},
  "voice":   {"enabled": true, "wake_word": "smabo", "stt_locale": "ja_JP",
              "send_text": true, "send_audio": false},
  "odometry": {"enabled": true, "send_odom": true, "send_wheel_vel": false},
  "speech":  {"tts": true, "tts_language": "ja-JP", "bubble": true, "ignore_repeated": true},
  "face":    {"auto_hide": true, "auto_hide_seconds": 5, "expression": "Normal",
              "expressions": ["Normal", "Sleepy", "Angry", "..."]},
  "app":     {"name": "smabo-app", "version": "0.1.3+4", "schema": 1}
}
```

`http`・`app` と表情の一覧は読み取り専用です。`send_*` は外部のプログラムに送るものです（`send_text` と `send_audio` は同時にはオンにできません。録音と音声認識はマイクを同時に使えないため）。中身は `lib/core/models/phone_config.dart`、サーバーは `lib/services/config_server.dart`。

#### 表情は名前で選ぶ

表情は**名前**で指定します（`/expression` の JSON の `name`、設定の `face.expression`）。名前は大文字小文字と前後の空白を区別せずに照らし合わせ、同じ名前は付けられません（追加・複製では「Angry (copy) 2」のように番号が付きます）。知らない名前が届いたときは表示を変えず、ログに残します。番号（id）はアプリの中だけで使い、画面には出さず変更もできません（下の `/face/expressions/<id>` の URL でだけ使います）。表情の名前を変えたら、その名前で呼んでいる外部のプログラムなども合わせて直してください。

#### 表情（`/face/...`）

表情も同じポートで編集できます。smabo-web の「Edit expressions」は `GET /face/schema` の内容（項目・型・範囲・どの目の形で使うか）から画面を組み立てるので、アプリに項目を足せば web は変えなくても表示されます。

| | |
|---|---|
| `GET /face/schema` | 編集できる項目の一覧（`test/face_schema.json` と同じ。smabo-sim のテストもこれと比べる） |
| `GET /face/expressions` | `{"active": id, "expressions": [...]}`。色は `"#RRGGBB"`、目の形は名前（`round` など） |
| `POST /face/expressions/<id>` | 一部だけ変える。`{"ok": true, "ignored": [...]}` |
| `POST /face/expressions` | 追加（`{"copy_of": id}` で複製）。`{"ok": true, "id": 新しい id}` |
| `DELETE /face/expressions/<id>` | 削除（最後の 1 つは消せない） |
| `GET /face/preview.png?id=<id>&w=<px>&h=<px>` | その表情をアプリの描画で PNG にしたもの（目は正面・開いた状態。辺は最大 1024px）。smabo-web のプレビュー用 |

アプリの編集画面と同じく、左右共通（`per_eye: false`）のときは右目は左目のコピーになり、`per_eye` をオンにすると左目のコピーから始まります。スキーマを変えたら `UPDATE_FACE_SCHEMA=1 flutter test test/face_schema_test.dart` で `test/face_schema.json` を作り直します。

### 接続の制限

サーバーにはペアリングやパスワードはありません。同じ Wi-Fi にいる機器なら、どれでもつなげます。
知らない人がいるネットワークでは使わないでください。

---

## セットアップ

### 前提条件

| 項目 | バージョン |
|------|------------|
| Flutter SDK | 3.44.1（`~/development/flutter`） |
| Dart SDK | `>=3.2.0 <4.0.0` |
| 対象プラットフォーム | Android / iOS |

> Homebrew の Flutter は古い場合があります。`~/development/flutter/bin/flutter` を使ってください。

### 1. 環境確認

```bash
~/development/flutter/bin/flutter doctor
```

Android・iOS の欄に問題がないことを確認します。

### 2. 依存パッケージのインストール

```bash
~/development/flutter/bin/flutter pub get
```

### 3. デバイスの準備

**Android**

1. 開発者オプションを有効化（設定 → ビルド番号を 7 回タップ）
2. USB デバッグを ON
3. USB でPCに接続

**iOS**

1. Xcode をインストール済みであること
2. iPhone の「開発者モード」を ON（設定 → プライバシーとセキュリティ）
3. `open ios/Runner.xcworkspace` → Signing & Capabilities で Bundle ID・チームを設定
4. USB でPCに接続

### 4. 実行

```bash
# 接続済みデバイスの確認
~/development/flutter/bin/flutter devices

# 実行（デバイスが1台の場合はそのまま、複数台は -d <device-id>）
~/development/flutter/bin/flutter run
```

### 5. リリースビルド

```bash
# Android APK
~/development/flutter/bin/flutter build apk --release

# iOS（Xcode でのアーカイブ・署名が別途必要）
~/development/flutter/bin/flutter build ios --release
```

---

## 主要な依存パッケージ

| パッケージ | 用途 |
|-----------|------|
| `provider` | 状態管理 |
| `web_socket_channel` | WebSocket通信 |
| `shared_preferences` | 設定の永続化 |
| `speech_to_text` | ウェイクワード検出 |
| `flutter_tts` | テキスト読み上げ（TTS） |
| `flutter_webrtc` | カメラ映像の送信（WebRTC） |
| `record` | 発話の録音 |
| `sensors_plus` | IMUセンサ |
| `geolocator` | GPS |
| `permission_handler` | カメラ・マイク・位置情報パーミッション |
| `vector_math` | クォータニオン計算（IMU/Pose） |
| `flutter_colorpicker` | 顔カスタマイズ用カラーピッカー |

---

## バージョンと互換性

ほかの smabo リポジトリとは、同じ minor 番号（`0.2.x` など）どうしで組み合わせます。対応表は
[smabo-protocol の README](https://github.com/smabo-smartphone-robot/smabo-protocol#バージョンと互換性) にあります。
