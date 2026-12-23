# smabo-app

*English / [日本語](./README.md)*

<p align="center">
  <img src="docs/images/real.gif" alt="A phone that follows an object with its eyes and changes its expression" width="880"><br>
  <b>Your phone becomes the robot's face: it follows things with its eyes, changes expression and answers you</b>
</p>

> **smabo** is a palm-sized smartphone robot: your phone becomes its face and sensors, and it snaps together like blocks without tools.
> This repository is the smartphone app (Flutter). How to use it: [build guide](https://smabo-smartphone-robot.github.io/en/guides/smabo-app/). Other repositories: [smabo-smartphone-robot](https://github.com/smabo-smartphone-robot).

A smartphone app for smabo-mcu robot (Flutter).

The phone becomes the robot's "face" and handles the sensors (IMU, GPS, camera) and the voice interface.
The app also runs the server (`packages/smabo_server`), so smabo-app and smabo-mcu are all the robot needs.
smabo-mcu and browsers (smabo-web) connect to this phone. smabo-web is bundled in the app and served from the phone.
Driving, servo control and smabo-mcu settings are done in smabo-web.

---

## Where it fits

The orange box is this repository. smabo-mcu, smabo-web and outside programs connect to the server inside the phone.

```mermaid
flowchart LR
  subgraph phone["📱 phone"]
    app["📱 smabo-app<br/>face, sensors, speech, vision"]
    server["server :9090<br/>(inside the app)"]
  end
  web["🖥️ smabo-web<br/>browser"]
  esp["🔌 smabo-mcu<br/>motors, servos, LiDAR"]
  ext["🤖 extensions (programs on a PC)<br/>smabo-ros etc."]
  app <-->|WebSocket| server
  web <-->|WebSocket| server
  esp <-->|WebSocket| server
  ext <-->|WebSocket| server
  app -.->|"camera (WebRTC)"| web
  classDef here fill:#fde7c8,stroke:#d9822b,stroke-width:3px,color:#222
  class app here
```


## Features

| Expressions and speech | The face screen | Face settings |
|---|---|---|
| ![Expressions and speech](docs/images/face.gif) | ![The face screen](docs/images/face_en.webp) | ![Face settings](docs/images/face_settings_en.webp) |

| Feature | Description |
|---------|-------------|
| **Server** | The WebSocket (`:9090`, rosbridge v2.0 compatible) that smabo-mcu, smabo-web and programs outside the phone connect to. smabo-web's pages are served on the same port. Found as `smabo-app.local` (mDNS). The server stops when the phone sleeps, so the screen stays on while the app is in front |
| **Face** | A customizable animated 2D face (expressions, colors, shapes, eyelids, rotation). `/robot_face/expression` (an id and the expression's name; the result on `/robot_face/expression/result`) switches the expression; `/robot_face/look_at` (PoseStamped) moves the gaze |
| **Sensors** | Sends the IMU (`/imu/data`) and GPS (`/gps/fix`) |
| **Camera** | Sends video to smabo-web over WebRTC. Image processing (faces, colors, ArUco, QR) also runs on the phone; results go out on `/vision/detections` and `/vision/markers` |
| **Voice input** | After the wake word "smabo" (or the Talk button on the face screen), the phone turns what is said into text and sends it on `/speech_to_text` |
| **Speech** | Receives `/speech/say` (an id and the text), reads it aloud with TTS and shows a speech bubble. The result (finished, not spoken …) goes to `/speech/say/result` |
| **Odometry** | Computes none. Hands out the `/odom` a device integrated (smabo-mcu integrates its own) and uses it for the distances of the LLM's tools |
| **Sent outside** | While a program outside the phone (on a PC, say; e.g. smabo-ros) is connected, sends what the settings choose: the recognised text, image processing results, video, audio, odometry. Sending the raw data (audio, video) instead of the phone's results lets the program outside process it itself |

---

## Architecture

```
Smartphone (smabo-app)
│
├── UI layer
│   ├── Face screen     — animated expressions (full screen)
│   ├── Status bar      — smabo-mcu / outside program connection and voice state
│   ├── Sensor toggles  — Voice / Camera / IMU / GPS on/off
│   ├── Face settings   — editing eye shapes, colors and expressions
│   ├── Settings screen — language, connections, camera, IMU, voice, display
│   └── ChromeViewModel — hides the overlays around the face when untouched (screen-only state)
│
├── State layer
│   └── AppState (Provider)
│
├── Services
│   ├── server_service.dart     — the server (packages/smabo_server) and mDNS
│   ├── sensor_service.dart  — IMU / GPS
│   ├── webrtc_service.dart  — camera video (WebRTC)
│   ├── vision_service.dart  — image processing
│   ├── speech_service.dart  — wake word detection, recognition, recording
│   └── tts_service.dart     — reading aloud
│
├── Core layer
│   ├── connection/connection_manager.dart — connection to the server (127.0.0.1, inside the app)
│   ├── wire/ws_client.dart     — WebSocket client with no ROS dependency
│   ├── wire/ros_compat.dart    — rosbridge format compatibility layer (only here)
│   └── models/                 — FaceConfig, FaceExpression, etc.
│
└── packages/smabo_server     — the server (pure Dart; also runs on a PC with `dart run smabo_server`)
```

### Protocol

The parts of the app connect to the server inside the app (`ws://127.0.0.1:9090`) over WebSocket (rosbridge v2.0 compatible JSON).
smabo-mcu, smabo-web and programs of your own connect to the same server at the phone's address (`smabo-app.local:9090`, for one).

The server hands each topic to those who `subscribe`d to it. Topic names are the same when sent and when received.

- Sends: `/cameras`, `/battery_state`, `/imu/data`, `/gps/fix`, `/speech_to_text`, `/speech/audio`, `/vision/detections`, `/vision/markers`, `/webrtc/offer`, `/webrtc/ice_candidate`, `/phone/config`, `/vision/config`, `/speech/say/result`, `/robot_face/expression/result`
- Receives: `/camera/snapshot` (answers only when `camera` is empty or `phone`), `/robot_face/look_at`, `/robot_face/expression`, `/speech/say`, `/vision/config/set`, `/webrtc/answer`
- On every connection it `advertise`s the topics it sends and `subscribe`s to the topics it receives (the table is `RosProtocol` in `lib/core/wire/ros_compat.dart`)

Camera video goes over WebRTC, not WebSocket (only the signaling goes through the server).

After connecting, the messages go like this:

```mermaid
sequenceDiagram
  participant C as client (smabo-mcu, smabo-web, parts of the app, …)
  participant S as server (smabo_server :9090)
  participant O as other clients
  S-->>C: /server/info (protocol number)
  C->>S: advertise (topics it sends), subscribe (topics it takes)
  C->>S: /hello (name, version, protocol number)
  C->>S: publish /imu/data etc.
  S->>O: /imu/data, to those who asked for it
```


### Settings REST API (port 8081)

As with smabo-mcu, settings can be read and written over REST. smabo-web's Config tab (Phone section) uses it. The phone in smabo-sim has the same API, so the real phone and the simulator can be set up from the same screen.

| | |
|---|---|
| `GET /config` | All settings (JSON) |
| `POST /config` | Send partial JSON to change only those items. The reply is `{"ok": true, "ignored": [...]}` (unknown items, read-only items and values of the wrong type are ignored and listed) |
| `http_port` in `/hello` | The port of this API (8081). The server's `/devices/smabo-app/…` reaches it |
| `/phone/config` | All settings (JSON string). On connecting and on every change (from the app's settings screen or over REST) |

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

`http`, `app` and the list of expressions are read-only. `send_*` are what goes to programs outside the phone (while the phone recognizes speech, `send_audio` works only on Android 13 or later, which can turn a recording into text; an iPhone or an older Android sends the text and no audio). Only where speech is recognized is kept in the server, at `/speech/config` ("Speech recognition" below). The model is `lib/core/models/phone_config.dart`; the server is `lib/services/config_server.dart`.

#### Speech recognition

Choose where speech becomes text in smabo-web's Config tab, under "Phone (smabo-app)" → "Voice" (the server's `GET/POST /speech/config`). It works whether the LLM is on or off.

| Where (`source`) | What happens |
|---|---|
| The phone (`phone`, default) | The OS's recogniser turns it into text (free) |
| An outside service (`api`) | The phone records what follows the wake word and the server sends it to an API shaped like OpenAI's `/audio/transcriptions` (`url`, `model`, `api_key`). A paid service charges each time you talk, even while the LLM is off |
| Send to an extension (`extension`) | The recording goes to the extension on `/speech/audio` with an `id`; it answers on `/speech_to_text` with the same `id` (once, within 60 seconds, or with an `error`). While no extension is connected, the phone recognizes speech, and that text does not go to the LLM |

- The server sends the text two ways: `/speech_to_text` (to show it in smabo-web and tell extensions) and, while the LLM is on, its conversation. An extension that passes `/speech_to_text` on to `/llm/prompt` makes the LLM answer twice
- Only text from the chosen place goes to the LLM
- The language is `voice.stt_locale` wherever it is recognized. The API key is handled like the LLM's

#### Expressions are chosen by name

Expressions are given by **name** (`name` in `/robot_face/expression`, `face.expression` in the settings). Names are matched ignoring case and surrounding spaces, and two expressions cannot share a name (adding or duplicating appends a number, like "Angry (copy) 2"). When an unknown name arrives, the display does not change and the name is logged. The number (id) is used only inside the app; it is not shown and cannot be changed (it appears only in the `/face/expressions/<id>` URLs below). If you rename an expression, also update programs outside the phone and anything else that calls it by that name.

#### Expressions (`/face/...`)

Expressions can also be edited on the same port. smabo-web's "Edit expressions" builds its screen from `GET /face/schema` (items, types, ranges, and which eye shapes use them), so items added to the app show up without changing the web.

| | |
|---|---|
| `GET /face/schema` | The editable items (same as `test/face_schema.json`; smabo-sim's tests compare against it too) |
| `GET /face/expressions` | `{"active": id, "expressions": [...]}`. Colors are `"#RRGGBB"`, eye shapes are names (`round`, etc.) |
| `POST /face/expressions/<id>` | Change part of one. `{"ok": true, "ignored": [...]}` |
| `POST /face/expressions` | Add one (`{"copy_of": id}` duplicates). `{"ok": true, "id": new id}` |
| `DELETE /face/expressions/<id>` | Delete (the last one cannot be deleted) |
| `GET /face/preview.png?id=<id>&w=<px>&h=<px>` | The expression rendered by the app as a PNG (eyes forward and open; up to 1024px per side). For smabo-web's preview |

As in the app's editor, when both eyes are shared (`per_eye: false`) the right eye is a copy of the left; turning `per_eye` on starts from a copy of the left eye. When you change the schema, regenerate `test/face_schema.json` with `UPDATE_FACE_SCHEMA=1 flutter test test/face_schema_test.dart`.

### LLM and MCP

The server (`packages/smabo_server`) has three parts for LLMs, the same in the phone's server and in one on a PC (`dart run smabo_server`):

- **The tool layer**: every tool an LLM uses goes through it. It checks that the tool exists and that the arguments fit, logs the call, runs it and returns the result. smabo's own tools are listed below; tools added by extensions go through the same layer. An extension's tool can put a picture in its result; the server passes it to the LLM only while "See the camera" is allowed
- **The conversation host**: it gives what it heard, or text sent to it, to the LLM, runs the tools the LLM picks through the tool layer, and reads the answer aloud. Each answer goes to smabo-web and extensions on `/llm/response`. Off by default. So that a paid LLM is not called without end, it answers at most 10 times a minute with at most 3 waiting (the rest come back with `ok: false`)
- **The MCP server**: `/mcp` on the smabo server's port (Streamable HTTP). LLM hosts outside (Claude Code, Gemini CLI, LM Studio …) can use the same tools

**The MCP tools** (the server's own. The conversation host's LLM uses the same ones except `say`: its answer is read aloud anyway)

| Tool | Arguments | What it does | When it can be used |
|---|---|---|---|
| `say` | `text` | Speak | The app is connected |
| `set_expression` | `name` | Change the expression | The app is connected |
| `get_status` | none | Read the connections, parts, servo angles, the arm's tip, the odometry, the cameras, sensor values, batteries, problems with parts and whether it is stopped | Always |
| `get_distances` | none | Read the distances in eight directions, and the distance sensors | A LiDAR or a distance sensor sends data |
| `get_posture` | none | Read how the phone is held and whether it is being moved | The app's IMU is on |
| `look` | none (`camera` with two or more cameras) | Take a photo with the camera | "See the camera" is allowed and the camera is on |
| `get_detections` | none | Read what the image processing finds | Same, with the image processing on too |
| `get_location` | none | Read the GPS position | "Know the position" is allowed and the GPS has sent one |
| `move` | `distance_m` | Drive straight | "Move the robot" is allowed and the drive is on |
| `turn` | `angle_deg` | Turn on the spot (not for a base that cannot) | Same |
| `move_sideways` | `distance_m` | Move sideways without turning (only a base whose `/mobile_robot_info` tells `max_lateral`) | Same |
| `move_servo` | `joint`, `angle_deg` | Move one servo (joints moved by position only) | "Move the robot" is allowed and the servos are on |
| `spin_joint` | `joint`, `speed_percent`, `seconds` | Turn a joint moved by its speed (a 360° servo, say) for the given seconds (up to 10) and stop | Same, with such a joint |
| `move_arm` | `forward_m`, `left_m`, `up_m`, `photo` (also `point` with 4 joints or more, and `twist_deg` with 6 or more) | Move the tip of the arm from where it is | Same, and the arm's shape is known |
| `move_arm_to` | `forward_m`, `left_m`, `up_m`, `photo` (the same) | Move the tip of the arm to a place, as the robot sees it | Same |
| `set_gripper` | `open_percent`, `photo` | Open and close the gripper | Same |
| `stop` | none | Stop at once | A tool that moves the robot can be used |

With two or more arms, `move_arm`, `move_arm_to` and `set_gripper` also need `arm` (which one). While `/emergency_stop` stops the robot, the moving tools are refused. The tools smabo-ros adds are in [smabo-ros's README](https://github.com/smabo-smartphone-robot/smabo-ros#readme), under "Tools for the LLM".

Change the settings in smabo-web's Config tab under "LLM (conversation and MCP)" (the server's `GET/POST /llm/config`). Each section takes effect with its Save button and cannot be saved while a required field is empty. The LLM button on smabo-app's face screen also turns it on and off.

| Setting | What it is |
|---|---|
| Kind | OpenAI-compatible (OpenAI, Gemini's OpenAI-compatible address, Ollama, LM Studio …) or Claude (Messages API) |
| Address, model, API key | e.g. `http://<PC>:11434/v1` for Ollama. The API key is kept in the server and never sent back (only whether one is set, `api_key_set`, and its last 4 characters to tell keys apart, `api_key_hint`; none for keys under 12 characters). Changing the address to another server removes the saved key, so a key is never sent to another server |
| Test | `POST /llm/test`: a short exchange that calls `get_status` |

**What the tools may do**: set under "What the LLM and MCP may do" in the Config tab (the server's `GET/POST /tools/config`). It applies to the LLM and the MCP server alike, and turning the LLM off does not change it.

| Setting | What it is |
|---|---|
| Move the robot (`allow_motion`) | Off by default. Tools that move the robot, extensions' too, can be used only while it is on |
| See the camera (`allow_camera`) | Off by default. `look` can be used while it is on and the app's camera is on, and `get_detections` while the image processing is on too |
| Know the position (`allow_location`) | Off by default. `get_location` can be used while it is on and the app's GPS is on |

**Rules for moving** (kept in the server, outside the LLM)

- Up to 1 m or 360° at a time, at 0.15 m/s and 1.0 rad/s; servos at 60°/s within the joints' limits. One moving tool at a time
- Distance and angle are measured by the wheel encoders. Without them they are estimated from the time, and the result says so
- It stops on "stop" and the like (at once, without the LLM), when someone drives from the browser, when the permission is turned off, when smabo-mcu is gone, when the wheels do not turn, and on a timeout
- Turning the LLM off stops a move the LLM started. A move started through the MCP server goes on ("stop" still works while the LLM is off)
- `move_arm` moves the tip of the arm by metres forward, left and up from where it is (up to 20 cm each way at a time, the tip at 10 cm/s at most). When the tip cannot get there the arm does not move, and the nearest place is told. It does not go into the robot's own body either. `move_arm_to` moves the tip to a place as the robot sees it (metres forward and left of the middle of the robot and up from its bottom; up to 20 cm each way from where the tip is). `set_gripper` takes how many percent to open; whether it holds something cannot be told
- The arm's shape that `move_arm` needs is told by the device that drives the arm, in `arms` of `/joint_info`. With a microcontroller whose arm joints are just `arm_joint_1` to `arm_joint_4`, the shape of smabo's arm is used. Another arm with the same names would end up somewhere else
- Which way the gripper points depends on how many joints the arm has (not counting the gripper). With 3 or fewer (the smabo arm) it cannot be chosen. With 4 or 5, `point` (down, forward, left, right, up) chooses where it points; when it cannot point that way at that place (more than 3° off) the arm does not move. With 6 or more, `twist_deg` also chooses the twist about the pointing direction. `tip_points` in `get_status` is where it points now
- With `photo`, `move_arm` and `set_gripper` also give a photo taken after the move (needs "See the camera"). As smabo is normally put together, the phone's camera may not see the tip
- With a LiDAR or a distance sensor, `move` and `move_sideways` stop about 10 cm before an obstacle in the way they go. Without one it does not, and the result says that nothing looked. Only things at a sensor's height and in its direction are seen. `turn` stops when something is seen within 3 cm outside the circle the robot's corners sweep. `move_arm` does not look for obstacles. You can add distance sensors yourself ([smabo-mcu's README](https://github.com/smabo-smartphone-robot/smabo-mcu/blob/main/README_en.md#adding-a-sensor))
- It does not go around obstacles. Nav2 does for smabo-ros's `go_to_place` and the like

**Camera**: only when the LLM calls `look`, the camera's current frame is scaled down (768px at most) and given to it. The picture is kept for that exchange only and not saved.

**Tools that read the sensors** (they change no sensor and no setting)

- `get_detections`: what the image processing (the Vision tab) finds now: AR marker numbers, QR texts, a colour or faces, whichever one kind a person chose. It gives the place in the picture and the angle from the camera (positive is left, as in `turn`), not the distance
- `get_distances`: the nearest thing the LiDAR sees in eight directions, 45° each (front, front left, left, back left, back, back right, right, front right). It sees only at the LiDAR's height and misses steps and glass. Each distance sensor's reading is added
- `get_posture`: which way the phone's screen faces (ahead, the ceiling, the floor …), which edge is up, how far it leans sideways, and whether it is still or being moved, from the last second of the IMU. It tells how the phone is held, not the body, and not the compass direction
- `get_location`: the GPS latitude and longitude, how far off they may be and how long ago they were measured. A position older than 60 seconds is not given. It goes to the LLM's service and stays in the conversation until its history is cleared
- Except for the position, none uses data older than 2.5 seconds; they say why they cannot read instead
- A small LLM (such as Ollama's `qwen2.5:7b`) may answer with a made-up distance or place without calling the tool. Do not rely on its answers for safety

**What is connected**: `get_status` also tells the state of the LiDAR and the encoders. It goes by the data that reaches the server, so it works with robots without a microcontroller too. The state of the servo board is known only when smabo-mcu has `GET /status` (otherwise it says unknown). Servos and motors send nothing back, so whether they are plugged in cannot be told.

**Where the API key is kept**: on the phone, encrypted with Android's Keystore or iOS's Keychain. In a server on a PC, in the file, readable by its owner only.

Connecting an LLM host outside (Claude Code, for example):

```bash
claude mcp add --transport http smabo http://<server address>:9090/mcp
```

Claude Desktop's and claude.ai's custom connectors connect from Anthropic's cloud, so they cannot reach a server inside your LAN directly.

**Talking in text**: text can go to the conversation host without speech; it continues the same conversation.

- smabo-web: the LLM tab
- HTTP: `POST /llm/chat` with `{"text": "…", "speak": true}` (`speak` false: not read aloud); the answer `{"input", "via", "text", "ok", "error"?}` comes back
- Extensions (such as smabo-ros): send an `id` and a `text` (or the `text` alone) on `/llm/prompt` and read the answer on `/llm/response` with the same `id`. The same `id` sent again is not answered twice; the same answer is sent once more (until 60 seconds after it). To ask again, use a new `id`

**Extensions' tools**: a program outside the phone (such as smabo-ros) can add tools by sending a list of tools (`smabo_interfaces/ToolList`, with what an MCP tool definition has) on `/tools/list`. The result comes on `/tools/status` with the `id` of the list. A call arrives on `/tools/call`; answer on `/tools/result` with the same id. The tools go away when the program disconnects. `/tools/cancel` arrives when a call must end early. See smabo-protocol's README.

When the server runs on a PC, `--llm-config <file>` says where the settings are kept (the file is made readable by its owner only).

### Who can connect

The server has no pairing or password: any device on the same Wi-Fi can connect.
The same goes for the LLM settings (writing the API key included) and the MCP server.
Do not use it on a network shared with people you do not know.

### Keep it in front (no background support)

smabo-app is used with its face screen in front. Running while another app is in front (in the background) is not supported, on purpose for now.

- Nothing keeps it running in the background (no Android foreground service, no handling of app state changes).
- The face screen is kept on (Android: `FLAG_KEEP_SCREEN_ON` in `MainActivity.kt`; iOS: `isIdleTimerDisabled` in `AppDelegate.swift`).
- On an Android phone, while another app was in front, other devices could not reach the server (`:9090`) or the settings REST API (`:8081`). With smabo-app in front again, they could.
- iOS's `Info.plist` has `UIBackgroundModes` with `audio`, but the server in the background has not been tested.

---

## Setup

### Requirements

| Item | Version |
|------|---------|
| Flutter SDK | 3.44.1 (`~/development/flutter` in the examples below) |
| Dart SDK | `>=3.2.0 <4.0.0` |
| Platforms | Android / iOS |

> Homebrew's Flutter may be old. The examples use `~/development/flutter/bin/flutter`.

### 1. Check the environment

```bash
~/development/flutter/bin/flutter doctor
```

Check that the Android and iOS sections show no problems.

### 2. Install dependencies

```bash
~/development/flutter/bin/flutter pub get
```

### 3. Prepare the device

**Android**

1. Enable developer options (Settings → tap the build number 7 times)
2. Turn on USB debugging
3. Connect to the PC by USB

**iOS**

1. Xcode must be installed
2. Turn on "Developer Mode" on the iPhone (Settings → Privacy & Security)
3. `open ios/Runner.xcworkspace` → set the Bundle ID and team in Signing & Capabilities
4. Connect to the PC by USB

### 4. Run

```bash
# list connected devices
~/development/flutter/bin/flutter devices

# run (with one device as is; with several, add -d <device-id>)
~/development/flutter/bin/flutter run
```

### 5. Release build

```bash
# Android APK
~/development/flutter/bin/flutter build apk --release

# iOS (archiving and signing in Xcode are needed separately)
~/development/flutter/bin/flutter build ios --release
```

#### Signing the APK you distribute (Android)

Sign an APK you give to others with your own key. Without one it is signed with the debug key: use that only to try it on your own phone (everybody has the debug key, so somebody could replace your app with a fake one).

1. Make the key, once (you choose the password).

   ```bash
   keytool -genkey -v -keystore ~/smabo-release.jks -keyalg RSA -keysize 2048 -validity 10000 -alias smabo
   ```

2. Write `android/key.properties` (it stays out of git).

   ```properties
   storePassword=<password>
   keyPassword=<password>
   keyAlias=smabo
   storeFile=<your home folder>/smabo-release.jks
   ```

3. Run `flutter build apk --release`.

- Keep a copy of the key and the password somewhere else: without them the installed app cannot be updated.
- An APK signed with another key does not install over the app. After changing the key, remove the app first (its settings go too).

---

## Main dependencies

| Package | Purpose |
|---------|---------|
| `provider` | State management |
| `web_socket_channel` | WebSocket communication |
| `shared_preferences` | Saving settings |
| `speech_to_text` | Wake word detection |
| `flutter_tts` | Text to speech (TTS) |
| `flutter_webrtc` | Sending camera video (WebRTC) |
| `record` | Recording speech |
| `sensors_plus` | IMU sensors |
| `geolocator` | GPS |
| `battery_plus` | The phone's battery (`/battery_state` with `location` `phone`, sent on connecting, every minute and when charging changes) |
| `permission_handler` | Camera, microphone and location permissions |
| `vector_math` | Quaternion math (IMU/Pose) |
| `flutter_colorpicker` | Color picker for customizing the face |

---

## Versions and compatibility

Combine smabo repositories that speak the same protocol number; their version numbers need not match. The rule is in
[smabo-protocol's README](https://github.com/smabo-smartphone-robot/smabo-protocol/blob/main/README_en.md#versions-and-compatibility).
