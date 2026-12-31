# smabo-app

*[English](./README.md) / 日本語*

<p align="center">
  <img src="docs/images/real.gif" alt="目で物を追いかけ、表情を変えるスマホ" width="880"><br>
  <b>いつものスマホが、ロボットの顔になる。目で追い、表情を変え、話しかけると答える</b>
</p>

> **smabo（スマボ）** は、手のひらサイズのスマホロボット（スマートフォンロボット）です。手持ちのスマホが顔とセンサーになり、工具なしでブロックのように組み立てられます。
> このリポジトリは smabo のスマホアプリ（Flutter）です。使い方は [製作ガイド](https://smabo-smartphone-robot.github.io/ja/guides/smabo-app/)、ほかのリポジトリは [smabo-smartphone-robot](https://github.com/smabo-smartphone-robot) を見てください。
>
> *smabo is a palm-sized smartphone robot: your phone becomes its face and sensors, and it snaps together without tools. This repository is the smartphone app (Flutter). Guides: [smabo-smartphone-robot.github.io](https://smabo-smartphone-robot.github.io/ja/)*

マイコンロボット用スマートフォンアプリ（Flutter製）。

スマートフォンがロボットの「顔」になり、センサ（IMU・GPS・カメラ）と音声のインタフェースを担います。
アプリの中でサーバー（`packages/smabo_server`）も動かすので、smabo-app と smabo-mcu だけでロボットが動きます。
マイコンとブラウザ（smabo-web）はこのスマホにつなぎます。smabo-web もアプリに入っていて、スマホから配ります。
走行・サーボの操作やマイコンの設定は smabo-web で行います。

---

## 全体の中での位置

オレンジの枠がこのリポジトリです。マイコン・smabo-web・外部のプログラムは、スマホの中のサーバーにつなぎます。

```mermaid
flowchart LR
  subgraph phone["📱 スマホ"]
    app["📱 smabo-app<br/>顔・センサー・音声認識・画像処理"]
    server["サーバー :9090<br/>（アプリの中）"]
  end
  web["🖥️ smabo-web<br/>ブラウザ"]
  esp["🔌 smabo-mcu<br/>モータ・サーボ・LiDAR"]
  ext["🤖 機能拡張（PC のプログラム）<br/>smabo-ros など"]
  app <-->|WebSocket| server
  web <-->|WebSocket| server
  esp <-->|WebSocket| server
  ext <-->|WebSocket| server
  app -.->|"カメラ映像（WebRTC）"| web
  classDef here fill:#fde7c8,stroke:#d9822b,stroke-width:3px,color:#222
  class app here
```


## 機能概要

| 表情と発話 | 顔の画面 | 顔の設定 |
|---|---|---|
| ![表情と発話](docs/images/face.gif) | ![顔の画面](docs/images/face_ja.webp) | ![顔の設定](docs/images/face_settings_ja.webp) |

| 機能 | 説明 |
|------|------|
| **サーバー** | マイコン・smabo-web・外部のプログラムがつなぐ WebSocket（`:9090`、rosbridge v2.0 互換）。smabo-web の画面も同じポートで配る。`smabo-app.local` という名前で見つかる（mDNS）。スリープするとサーバーも止まるので、アプリを前面に出している間は画面を消さない |
| **顔表示** | カスタマイズ可能な2Dアニメーション顔（表情・色・形・まぶた・回転）。`/robot_face/expression`（id と表情の名前。結果は `/robot_face/expression/result`）で表情、`/robot_face/look_at`（PoseStamped）で視線を切替 |
| **センサ送信** | IMU（`/imu/data`）・GPS（`/gps/fix`）を送信 |
| **カメラ映像** | WebRTC で smabo-web へ映像を送信。画像処理（顔・色・ArUco・QR）もスマホで行い、結果を `/vision/detections`・`/vision/markers` で送る |
| **音声入力** | ウェイクワード「smabo」（または顔の画面の「話しかける」ボタン）のあとの発話をスマホで文字にして `/speech_to_text` で送る |
| **発話** | `/speech/say`（id と文章）を受信して TTS で読み上げ、吹き出しを表示。結果（話し終えた・話さなかったなど）を `/speech/say/result` に返す |
| **オドメトリ** | 計算はしない。機器が積分した `/odom`（smabo-mcu は自分で積分して送る）を配り、LLM のツールの走った距離に使う |
| **外部に送信するデータ** | PC などで動く外部のプログラム（例: smabo-ros）がつながっているとき、認識した文字・画像処理の結果・映像・音声データ・オドメトリのうち、設定で選んだものを送る。スマホで処理した結果の代わりに元のデータ（音声・映像）を送れば、外部のプログラムが自分で処理できる |

---

## アーキテクチャ

```
スマートフォン (smabo-app)
│
├── UI層
│   ├── 顔画面        — 表情アニメーション（全画面）
│   ├── ステータスバー — マイコン・外部のプログラムの接続状態・音声状態
│   ├── センサ切替    — Voice / Camera / IMU / GPS の ON/OFF
│   ├── 顔の設定      — 目の形・色・表情の編集
│   ├── 設定画面      — 言語・接続・カメラ・IMU・音声・表示
│   └── ChromeViewModel — 顔のまわりの表示を、触らなければ隠す（画面だけの状態）
│
├── State層
│   └── AppState (Provider)
│
├── Services
│   ├── server_service.dart     — サーバー（packages/smabo_server）と mDNS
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
└── packages/smabo_server     — サーバー（純粋な Dart。PC でも `dart run smabo_server` で動く）
```

### 通信プロトコル

アプリの各部分は、アプリの中のサーバー（`ws://127.0.0.1:9090`）に WebSocket（rosbridge v2.0 互換 JSON）でつなぎます。
マイコン・smabo-web・自分で作ったプログラムは、同じサーバーにスマホのアドレスでつなぎます（`ws://smabo-app.local:9090`）。

サーバーは、届いたトピックを、`subscribe` で申し込んだ相手に配ります。トピック名は、送るときも受け取るときも同じです。

- 送信: `/cameras`, `/battery_state`, `/imu/data`, `/gps/fix`, `/speech_to_text`, `/speech/audio`, `/vision/detections`, `/vision/markers`, `/webrtc/offer`, `/webrtc/ice_candidate`, `/phone/config`, `/vision/config`, `/speech/say/result`, `/robot_face/expression/result`
- 受信: `/camera/snapshot`（`camera` が空か `phone` のときだけ答える）, `/robot_face/look_at`, `/robot_face/expression`, `/speech/say`, `/vision/config/set`, `/webrtc/answer`
- 接続のたびに、送信トピックを `advertise`、受信トピックを `subscribe` します（表は `lib/core/wire/ros_compat.dart` の `RosProtocol`）

カメラ映像は WebSocket ではなく WebRTC で送ります（シグナリングだけサーバーを通る）。

つないでからのやり取りは次のとおりです。

```mermaid
sequenceDiagram
  participant C as クライアント（マイコン・smabo-web・アプリの各部分など）
  participant S as サーバー（smabo_server :9090）
  participant O as ほかのクライアント
  S-->>C: /server/info（プロトコル番号）
  C->>S: advertise（送るトピック）・subscribe（受けるトピック）
  C->>S: /hello（名前・版・プロトコル番号）
  C->>S: publish /imu/data など
  S->>O: /imu/data を、受け取りを申し込んだ相手へ
```


### 設定の REST API（ポート 8081）

マイコンと同じく、設定は REST で読み書きできます。smabo-web の Config タブ（Phone 欄）はこれを使います。smabo-sim のスマホも同じ API を持つので、実機とシミュレータを同じ画面で設定できます。

| | |
|---|---|
| `GET /config` | 設定全体（JSON） |
| `POST /config` | 一部だけの JSON を送ると、その項目だけ変える。返事は `{"ok": true, "ignored": [...]}`（知らない項目・読み取り専用の項目・型の違う値は無視して返す） |
| `/hello` の `http_port` | この API の番号（8081）。サーバーの `/devices/smabo-app/…` から、この API に届く |
| `/phone/config` | 設定全体（JSON 文字列）。接続時と、変わるたび（アプリの設定画面で変えても、REST で変えても） |

```json
{
  "http":    {"port": 8081},
  "sensors": {"imu": {"enabled": false, "rate_hz": 20}, "gps": {"enabled": false},
              "camera": {"enabled": false, "front": true, "send_results": true, "send_video": false}},
  "voice":   {"enabled": true, "wake_word": "smabo", "stt_locale": "ja_JP",
              "send_text": true, "send_audio": false},
  "odometry": {"send_odom": true},
  "speech":  {"tts": true, "tts_language": "ja-JP", "bubble": true, "ignore_repeated": true},
  "face":    {"auto_hide": true, "auto_hide_seconds": 5, "expression": "Normal",
              "expressions": ["Normal", "Sleepy", "Angry", "..."]},
  "app":     {"name": "smabo-app", "version": "0.1.3+4", "schema": 1}
}
```

`http`・`app` と表情の一覧は読み取り専用です。`send_*` は外部のプログラムに送るものです（スマホで音声認識をするときに `send_audio` も使えるのは、録音を文字にできる Android 13 以上だけです。iPhone と Android 12 以前では、文字を優先して音声は送りません）。音声認識をする場所だけは、サーバーの `/speech/config` にあります（下の「音声認識」）。中身は `lib/core/models/phone_config.dart`、サーバーは `lib/services/config_server.dart`。

#### 音声認識

話した言葉を文字にする場所を、smabo-web の「設定」タブの「スマホ (smabo-app)」→「音声」で選べます（サーバーの `GET/POST /speech/config`）。LLM のオン・オフに関係なく動きます。

| 場所（`source`） | 流れ |
|---|---|
| スマホ（`phone`、既定） | OS の音声認識で文字にします（無料） |
| 外部サービス（`api`） | ウェイクワードのあとの言葉をスマホが録音し、サーバーが OpenAI の `/audio/transcriptions` と同じ形の API に送ります（`url`・`model`・`api_key`）。有料のサービスでは、LLM がオフでも、話しかけるたびに料金がかかります |
| 機能拡張に送る（`extension`） | 録音を `/speech/audio` で `id` を付けて機能拡張に送り、機能拡張が同じ `id` で `/speech_to_text` に返します（60 秒以内に 1 回。失敗は `error`）。機能拡張がつながっていない間はスマホで認識し、その文字は LLM に渡しません |

- 文字になったら、サーバーが 2 つに分けます: `/speech_to_text`（smabo-web と機能拡張へのお知らせ）と、LLM の会話（LLM がオンのとき）。機能拡張が `/speech_to_text` を `/llm/prompt` に送り直すと、LLM が 2 回答えます
- LLM に渡すのは、選んだ場所で認識した文字だけです
- 言語は、どの場所でも `voice.stt_locale` です。API キーの扱いは、LLM のキーと同じです

#### 表情は名前で選ぶ

表情は**名前**で指定します（`/robot_face/expression` の `name`、設定の `face.expression`）。名前は大文字小文字と前後の空白を区別せずに照らし合わせ、同じ名前は付けられません（追加・複製では「Angry (copy) 2」のように番号が付きます）。知らない名前が届いたときは表示を変えず、ログに残します。番号（id）はアプリの中だけで使い、画面には出さず変更もできません（下の `/face/expressions/<id>` の URL でだけ使います）。表情の名前を変えたら、その名前で呼んでいる外部のプログラムなども合わせて直してください。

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

### LLM と MCP

サーバー（`packages/smabo_server`）には、LLM を使うための 3 つの部品があります。スマホの中のサーバーでも、PC で動かすサーバー（`dart run smabo_server`）でも同じです。

- **ツールの層**: LLM に使わせるツールは、すべてここを通ります。ツールがあるか・引数が形に合うかを確かめ、記録してから実行し、結果を返します。smabo 自身のツールは、下の一覧のとおりです。機能拡張が足したツールも、同じ層を通ります。機能拡張のツールは結果に画像を付けられ、サーバーは「カメラを見る」の許可があるときだけ、それを LLM に渡します
- **会話ホスト**: 聞いたことや文字で送られたことを LLM に渡し、LLM が選んだツールをツールの層で実行し、返事を読み上げます。毎回の答えは `/llm/response` で smabo-web と機能拡張に届きます。既定はオフです。呼びすぎを防ぐため、答えるのは 1 分に 10 回までで、順番待ちは 3 つまでです（超えた分は `ok: false` で返します）
- **MCP サーバー**: smabo のサーバーと同じポートの `/mcp`（Streamable HTTP）。Claude Code・Gemini CLI・LM Studio などの外の LLM のホストから、同じツールを使えます

**MCP のツールの一覧**（サーバーが持つもの。会話ホストの LLM も、`say` のほかは同じツールを使います。LLM の返事はそのまま読み上げるので、`say` は見せません）

| ツール | 引数 | 内容 | 使えるとき |
|---|---|---|---|
| `say` | `text` | 話す | アプリの接続中 |
| `set_expression` | `name` | 表情を変える | アプリの接続中 |
| `get_status` | なし | 接続・部品・サーボの角度・手先の位置・オドメトリ・カメラ・センサーの値・電池・部品の問題・停止中かを読む | いつでも |
| `get_distances` | なし | まわりの 8 方向の距離と、距離センサーの値を読む | LiDAR か距離センサーのデータが来ている |
| `get_posture` | なし | スマホの傾きと、動かされているかを読む | アプリの IMU がオン |
| `look` | なし（カメラが 2 台以上なら `camera`） | カメラで写真を撮る | 「カメラを見る」を許可し、カメラがオン |
| `get_detections` | なし | 画像処理の結果を読む | 同上で、画像処理もオン |
| `get_location` | なし | GPS の位置を読む | 「位置を知る」を許可し、GPS の位置が来ている |
| `move` | `distance_m` | まっすぐ走る | 「ロボットを動かす」を許可し、走行の機能がオン |
| `turn` | `angle_deg` | その場で回る（その場で回れない台車にはない） | 同上 |
| `move_sideways` | `distance_m` | 向きを変えずに横へ動く（`/mobile_robot_info` に `max_lateral` がある台車だけ） | 同上 |
| `move_servo` | `joint`・`angle_deg` | サーボを 1 つ動かす（位置で動かす関節だけ） | 「ロボットを動かす」を許可し、サーボの機能がオン |
| `spin_joint` | `joint`・`speed_percent`・`seconds` | 速さで動かす関節（360° サーボなど）を、決めた秒数（10 秒まで）回して止める | 同上で、そうした関節がある |
| `move_arm` | `forward_m`・`left_m`・`up_m`・`photo`（関節が 4 つ以上なら `point`、6 つ以上なら `twist_deg` も） | アームの手先を、今の位置から動かす | 同上で、アームの形がわかる |
| `move_arm_to` | `forward_m`・`left_m`・`up_m`・`photo`（同上） | アームの手先を、ロボットから見た位置へ動かす | 同上 |
| `set_gripper` | `open_percent`・`photo` | グリッパーを開閉する | 同上 |
| `stop` | なし | すぐに止める | 動かすツールが使えるとき |

アームが 2 つ以上あるときは、`move_arm`・`move_arm_to`・`set_gripper` に `arm`（どのアームか）も要ります。`/emergency_stop` で止めている間は、動かすツールを断ります。smabo-ros をつなぐと増えるツールは、[smabo-ros の README](https://github.com/smabo-smartphone-robot/smabo-ros/blob/main/README.ja.md) の「LLM のツール」にあります。

設定は smabo-web の「設定」タブの「LLM（会話と MCP）」で変えます（サーバーの `GET/POST /llm/config`）。項目のまとまりごとに「保存」で確定し、必須項目が空なら保存できません。オン・オフは、smabo-app の顔の画面の「LLM」ボタンでも切り替えられます。

| 項目 | 内容 |
|---|---|
| 種類 | OpenAI 互換（OpenAI、Gemini の OpenAI 互換のアドレス、Ollama、LM Studio など）か Claude（Messages API） |
| アドレス・モデル・API キー | 例: Ollama なら `http://<PC>:11434/v1`。API キーはサーバーに保存し、読み出しでは返しません（設定済みかどうか `api_key_set` と、どのキーかを見分けるための末尾 4 文字 `api_key_hint` だけ。12 文字未満のキーでは末尾も出しません）。接続先のアドレスを別のものに変えると、保存済みのキーは消えます（別の相手にキーを送らないため） |
| 試す | `POST /llm/test`。短い会話と `get_status` の呼び出しを試します |

**ツールに許可すること**: 「設定」タブの「LLM・MCP に許可すること」で変えます（サーバーの `GET/POST /tools/config`）。LLM と MCP サーバーの両方に効き、LLM をオフにしても変わりません。

| 項目 | 内容 |
|---|---|
| ロボットを動かす（`allow_motion`） | 既定はオフ。オンの間だけ、体を動かすツール（機能拡張のものも）を使えます |
| カメラを見る（`allow_camera`） | 既定はオフ。オンで、アプリのカメラもオンの間だけ `look` を使えます。画像処理もオンなら `get_detections` も使えます |
| 位置を知る（`allow_location`） | 既定はオフ。オンで、アプリの GPS もオンの間だけ `get_location` を使えます |

**体を動かすときの決まり**（LLM の外、サーバーの中で守ります）

- 1 回に 1 m・360° まで。速さは 0.15 m/s・1.0 rad/s、サーボは 60°/s と関節の範囲まで。動かすツールは一度に 1 つだけです
- 距離と角度は車輪のエンコーダーで測ります。なければ時間から見積もり、結果にもそう書きます
- 次のときに止まります: 「止まって」「ストップ」など（LLM を通さずにすぐ止める）、ブラウザからの操作、許可をオフにしたとき、マイコンとの接続が切れたとき、車輪が回らないとき、時間切れ
- LLM をオフにすると、LLM が始めた動きは止まります。MCP サーバーから始めた動きは続きます（「止まって」は LLM がオフでも効きます）
- `move_arm` は、アームの手先を、今の位置から前・左・上に何 m と指定して動かします（1 回に各 20 cm まで、手先は 10 cm/s まで）。届かないときは動かず、いちばん近い所を返します。自分の体に入る動きもしません。`move_arm_to` は、手先をロボットから見た位置（ロボットの真ん中から前・左、底から上に何 m。今の位置から各 20 cm まで）へ動かします。`set_gripper` は、グリッパーを何 % 開くかです。物をつかめたかはわかりません
- `move_arm` に要るアームの形は、アームを動かす機器が `/joint_info` の `arms` で知らせます。マイコンで、アームの関節が `arm_joint_1`〜`arm_joint_4` だけのときは、smabo のアームの形を使います。同じ名前で別の形のアームを動かすと、手先の位置がずれます
- 手先の向きは、アームの関節（グリッパーを除く）の数で決まります。3 つ以下（smabo のアーム）は選べません。4・5 つなら `point`（down・forward・left・right・up）で指す向きを選べ、その場所でその向きにできないとき（3° より大きくずれるとき）は動きません。6 つ以上なら `twist_deg` で、指す向きのまわりのひねりも選べます。`get_status` の `tip_points` は、今の指す向きです
- `move_arm` と `set_gripper` は、`photo` を付けると、動いたあとの写真も返します（「カメラを見る」の許可が要ります）。smabo の標準の取り付けでは、手先がスマホのカメラに写らないことがあります
- `move` と `move_sideways` は、LiDAR か距離センサーがあれば、進む向きの障害物の約 10 cm 手前で止まります。センサーがなければ止まらず、結果で「見ていない」と伝えます。見えるのは、センサーの高さと向きにある物だけです。`turn` は、体の角が通る円より 3 cm 外までに何かが見えると止まります。`move_arm` は障害物を見ません。距離センサーは自分で足せます（[smabo-mcu の README](https://github.com/smabo-smartphone-robot/smabo-mcu/blob/main/README.ja.md#センサーを足す)）
- 障害物はよけません。smabo-ros の `go_to_place` などは Nav2 がよけます

**カメラの画像**: LLM が `look` を呼んだときだけ、カメラの今のフレームを縮めて（長い辺 768px まで）渡します。画像はそのやりとりの間だけ持ち、保存しません。

**センサーを読むツール**（読むだけで、センサーや設定は変えません）

- `get_detections`: 画像処理（「画像処理」タブ）が今見つけているもの。AR マーカーの番号・QR コードの文・色・顔のうち、人が選んだ 1 種類だけです。写真の中の位置と、カメラから見た角度（左がプラス。`turn` と同じ）を返します。距離はわかりません
- `get_distances`: LiDAR から見た、いちばん近い物までの距離。前・左前・左・左後ろ・後ろ・右後ろ・右・右前の 8 方向（45° ずつ）です。LiDAR の高さにある物しかわからず、段差やガラスは見落とします。距離センサーの値は、センサーごとに付きます
- `get_posture`: スマホの画面が向いている方向（前・天井・床など）、上になっている辺、横の傾き、静止しているか動かされているか。直前の 1 秒の IMU から求めます。わかるのは体ではなくスマホの傾きで、方角はわかりません
- `get_location`: GPS の緯度・経度、誤差の目安、測ってからの秒数。60 秒より古い位置は返しません。位置は LLM のサービスに送られ、会話の履歴が消えるまで残ります
- 位置のほかは、2.5 秒より古いデータは使わず、読めない理由を返します
- 小さな LLM（例: Ollama の `qwen2.5:7b`）は、ツールを呼ばずに、調べたような距離や場所を答えることがあります。答えを安全の判断に使わないでください

**接続状態**: `get_status` は、LiDAR とエンコーダーの状態も返します。サーバーに届いているデータから判断するので、マイコン以外のロボットでも使えます。サーボの基板の状態は、マイコンに `GET /status` があるときだけわかります（ないときは「わからない」と返します）。サーボとモーターは信号を返さないので、つながっているかはわかりません。

**API キーの保存**: スマホでは Android の Keystore・iOS の Keychain で暗号化して保存します。PC のサーバーではファイル（持ち主だけが読める権限）です。

外の LLM のホストのつなぎ方（Claude Code の例）:

```bash
claude mcp add --transport http smabo http://<サーバーのアドレス>:9090/mcp
```

Claude Desktop・claude.ai のカスタムコネクタは Anthropic のクラウドからつなぐので、LAN の中のサーバーには直接は届きません。

**文字で話しかける**: 声を通さずに、文字を会話ホストに送れます。答えは声で話すのと同じ会話の続きになります。

- smabo-web: 「LLM」タブ
- HTTP: `POST /llm/chat` に `{"text": "…", "speak": true}`（`speak` を false にすると読み上げない）。答え `{"input", "via", "text", "ok", "error"?}` が返ります
- 機能拡張（smabo-ros など）: `/llm/prompt` に `id` と `text`（`text` だけでもよい）を送り、答えを `/llm/response` で、同じ `id` で受け取ります。同じ `id` をもう一度送っても 2 回は処理せず、同じ答えを送ります（答えてから 60 秒まで）。もう一度頼むときは新しい `id` にします

**機能拡張のツール**: スマホの外のプログラム（smabo-ros など）は、`/tools/list` にツールの一覧（`smabo_interfaces/ToolList`。中身は MCP のツールの定義と同じ）を送って、ツールを足せます。結果は `/tools/status` に、一覧に付けた `id` と一緒に届きます。呼ばれると `/tools/call` が届くので、同じ id で `/tools/result` に結果を返します。切れると、そのツールは消えます。途中でやめるときは `/tools/cancel` が届きます。くわしくは smabo-protocol の README を見てください。

PC でサーバーを動かすときは、`--llm-config <ファイル>` で設定を保存する場所を指定します（持ち主だけが読める権限で作ります）。

### 接続の制限

サーバーにはペアリングやパスワードはありません。同じ Wi-Fi にいる機器なら、どれでもつなげます。
LLM の設定（API キーの書き込みを含む）と MCP サーバーも同じで、同じ Wi-Fi にいる機器から使えます。
知らない人がいるネットワークでは使わないでください。

### 画面の前に出して使う（バックグラウンドには対応しない）

smabo-app は、顔の画面を前に出したまま使います。ほかのアプリを前にしたとき（バックグラウンド）の動作には、今は意図して対応していません。

- 裏に回っても動き続ける仕組み（Android のフォアグラウンドサービス、アプリの状態の変化の処理）は入れていません。
- 顔の画面は消えないようにしています（Android は `MainActivity.kt` の `FLAG_KEEP_SCREEN_ON`、iOS は `AppDelegate.swift` の `isIdleTimerDisabled`）。
- Android の実機では、ほかのアプリを前にしている間、ほかの機器からサーバー（`:9090`）と設定の REST API（`:8081`）につながりませんでした。smabo-app を前に戻すと、またつながります。
- iOS の `Info.plist` には `UIBackgroundModes` の `audio` がありますが、裏でのサーバーの動作は確かめていません。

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

#### 配布用の APK に署名する（Android）

人に渡す APK は、自分の鍵で署名します。鍵がないとデバッグ用の鍵で署名されます（自分のスマホで試すときだけ使ってください。デバッグ用の鍵は誰でも持っているので、渡した APK を偽物で上書きできてしまいます）。

1. 鍵を 1 回だけ作ります（パスワードは自分で決めます）。

   ```bash
   keytool -genkey -v -keystore ~/smabo-release.jks -keyalg RSA -keysize 2048 -validity 10000 -alias smabo
   ```

2. `android/key.properties` を作ります（git には入りません）。

   ```properties
   storePassword=<パスワード>
   keyPassword=<パスワード>
   keyAlias=smabo
   storeFile=<ホームフォルダ>/smabo-release.jks
   ```

3. `flutter build apk --release` を実行します。

- 鍵とパスワードは、なくさないように別の場所にも保管してください。なくすと、入れてあるアプリを更新できなくなります。
- 署名の鍵が違う APK は上書きできません。鍵を替えたときは、アプリを一度消してから入れます（アプリの設定も消えます）。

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
| `battery_plus` | スマホの電池（`/battery_state`、`location` は `phone`。つないだとき・1 分ごと・充電の状態が変わったときに送る） |
| `permission_handler` | カメラ・マイク・位置情報パーミッション |
| `vector_math` | クォータニオン計算（IMU/Pose） |
| `flutter_colorpicker` | 顔カスタマイズ用カラーピッカー |

---

## バージョンと互換性

ほかの smabo リポジトリとは、プロトコル番号が同じものどうしで組み合わせます。版の番号がそろっている必要はありません。決まりは
[smabo-protocol の README](https://github.com/smabo-smartphone-robot/smabo-protocol/blob/main/README.ja.md#バージョンと互換性) にあります。
