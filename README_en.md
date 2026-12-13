# smabo-app

*English / [日本語](./README.md)*

> **smabo** is a palm-sized smartphone robot: your phone becomes its face and sensors, and it snaps together like blocks without tools.
> This repository is the smartphone app (Flutter). How to use it: [build guide](https://smabo-smartphone-robot.github.io/en/guides/smabo-app/). Other repositories: [smabo-smartphone-robot](https://github.com/smabo-smartphone-robot).

A smartphone app for the ESP32 robot (Flutter).

The phone becomes the robot's "face" and handles the sensors (IMU, GPS, camera) and the voice interface.
The app also runs the server (`packages/smabo_hub`), so smabo-app and smabo-esp32 are all the robot needs.
The ESP32 and browsers (smabo-web) connect to this phone. smabo-web is bundled in the app and served from the phone.
Driving, servo control and ESP32 settings are done in smabo-web.

---

## Where it fits

The orange box is this repository. The ESP32, smabo-web and outside programs connect to the server inside the phone.

```mermaid
flowchart LR
  subgraph phone["📱 phone"]
    app["📱 smabo-app<br/>face, sensors, speech, vision"]
    hub["server :9090<br/>(inside the app)"]
  end
  web["🖥️ smabo-web<br/>browser"]
  esp["🔌 smabo-esp32<br/>motors, servos, LiDAR"]
  ext["🤖 extensions (programs on a PC)<br/>smabo-ros etc."]
  app <-->|WebSocket| hub
  web <-->|WebSocket| hub
  esp <-->|WebSocket| hub
  ext <-->|WebSocket| hub
  app -.->|"camera (WebRTC)"| web
  classDef here fill:#fde7c8,stroke:#d9822b,stroke-width:3px,color:#222
  class app here
```


## Features

| Feature | Description |
|---------|-------------|
| **Server** | The WebSocket (`:9090`, rosbridge v2.0 compatible) that the ESP32, smabo-web and programs outside the phone connect to. smabo-web's pages are served on the same port. Found as `smabo-app.local` (mDNS). The server stops when the phone sleeps, so the screen stays on while the app is in front |
| **Face** | A customizable animated 2D face (expressions, colors, shapes, eyelids, rotation). `/expression` (JSON with an id and the expression's name; the result on `/expression/result`) switches the expression; `/look_at` (PoseStamped) moves the gaze |
| **Sensors** | Sends the IMU (`/imu/data`) and GPS (`/gps/fix`) |
| **Camera** | Sends video to smabo-web over WebRTC. Image processing (faces, colors, ArUco, QR) also runs on the phone; results go out on `/vision/detections` and `/vision/markers` |
| **Voice input** | After the wake word "smabo" (or tapping the screen), the phone turns what is said into text and sends it on `/speech/recognized` |
| **Speech** | Receives `/speech/say` (JSON with an id and the text), reads it aloud with TTS and shows a speech bubble. The result (finished, not spoken …) goes to `/speech/say/result` |
| **Odometry** | Works out the pose and heading from the ESP32's wheel speeds (`/wheel_vel`) and sends it on `/odom`. "Compute odometry" in the settings turns it off (smabo-web then shows no odometry) |
| **Sent outside** | While a program outside the phone (on a PC, say; e.g. smabo-ros) is connected, sends what the settings choose: the recognised text, image processing results, video, audio, odometry, wheel speeds. Sending the raw data (audio, video, wheel speeds) instead of the phone's results lets the program outside process it itself |

---

## Architecture

```
Smartphone (smabo-app)
│
├── UI layer
│   ├── Face screen     — animated expressions (full screen)
│   ├── Status bar      — ESP32 / outside program connection and voice state
│   ├── Sensor toggles  — Voice / Camera / IMU / GPS on/off
│   ├── Face settings   — editing eye shapes, colors and expressions
│   └── Settings screen — language, connections, camera, IMU, voice, display
│
├── State layer
│   └── AppState (Provider)
│
├── Services
│   ├── hub_service.dart     — the server (packages/smabo_hub) and mDNS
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
└── packages/smabo_hub     — the server (pure Dart; also runs on a PC with `dart run smabo_hub`)
```

### Protocol

The parts of the app connect to the server inside the app (`ws://127.0.0.1:9090`) over WebSocket (rosbridge v2.0 compatible JSON).
The ESP32, smabo-web and programs outside the phone connect to the same server at the phone's address (`smabo-app.local:9090`, for one).

Topics it sends carry the source prefix `/app` (the server strips it and re-broadcasts).

- Sends: `/imu/data`, `/gps/fix`, `/speech/recognized`, `/speech/audio`, `/vision/detections`, `/vision/markers`, `/webrtc/offer`, `/webrtc/app_ice`, `/phone/config`, `/phone/config_url`, `/speech/say/result`, `/expression/result`
- Receives: `/look_at`, `/expression`, `/speech/say`, `/webrtc/answer`
- On every connection it `advertise`s the topics it sends and `subscribe`s to the topics it receives (the table is `RosProtocol` in `lib/core/wire/ros_compat.dart`)

Camera video goes over WebRTC, not WebSocket (only the signaling goes through the server).

After connecting, the messages go like this:

```mermaid
sequenceDiagram
  participant C as client (ESP32, smabo-web, parts of the app, …)
  participant S as server (smabo_hub :9090)
  participant O as other clients
  C->>S: advertise (topics it sends), subscribe (topics it takes)
  C->>S: /hello (protocol number)
  S-->>C: /server/info
  C->>S: publish /app/imu/data etc. (with the source prefix)
  S->>O: /imu/data without the prefix, to those who subscribed
```


### Settings REST API (port 8081)

As with the ESP32, settings can be read and written over REST. smabo-web's Config tab (Phone section) uses it. The phone in smabo-sim has the same API, so the real phone and the simulator can be set up from the same screen.

| | |
|---|---|
| `GET /config` | All settings (JSON) |
| `POST /config` | Send partial JSON to change only those items. The reply is `{"ok": true, "ignored": [...]}` (unknown items, read-only items and values of the wrong type are ignored and listed) |
| `/app/phone/config_url` | `http://<phone IP>:8081`. On connecting and every 5 seconds |
| `/app/phone/config` | All settings (JSON string). On connecting and on every change (from the app's settings screen or over REST) |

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

`http`, `app` and the list of expressions are read-only. `send_*` are what goes to programs outside the phone (`send_text` and `send_audio` cannot both be on: recording and speech recognition cannot use the mic at the same time). The model is `lib/core/models/phone_config.dart`; the server is `lib/services/config_server.dart`.

#### Expressions are chosen by name

Expressions are given by **name** (`name` in the JSON on `/expression`, `face.expression` in the settings). Names are matched ignoring case and surrounding spaces, and two expressions cannot share a name (adding or duplicating appends a number, like "Angry (copy) 2"). When an unknown name arrives, the display does not change and the name is logged. The number (id) is used only inside the app; it is not shown and cannot be changed (it appears only in the `/face/expressions/<id>` URLs below). If you rename an expression, also update programs outside the phone and anything else that calls it by that name.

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

### Who can connect

The server has no pairing or password: any device on the same Wi-Fi can connect.
Do not use it on a network shared with people you do not know.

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
| `permission_handler` | Camera, microphone and location permissions |
| `vector_math` | Quaternion math (IMU/Pose) |
| `flutter_colorpicker` | Color picker for customizing the face |

---

## Versions and compatibility

Combine smabo repositories with the same minor number (`0.2.x`, etc.). The table is in
[smabo-protocol's README](https://github.com/smabo-smartphone-robot/smabo-protocol/blob/main/README_en.md#versions-and-compatibility).
