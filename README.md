# ExtendMac

![Illustration of a window stretching from a Mac onto an Android tablet connected by USB](assets/hero.png)

**Turn an Android tablet into a real second display for your Mac, over USB.**

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-black)
![Android 11+](https://img.shields.io/badge/Android-11%2B-3DDC84?logo=android&logoColor=white)
[![MIT license](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

ExtendMac is a small menu bar app. Plug in your tablet and it installs the companion app, creates a virtual monitor matching the tablet's resolution, and starts streaming. macOS treats it like any other display, so you can drag windows to it and arrange it in System Settings.

- **Automatic setup:** the Android app ships inside the Mac app and is installed and launched through `adb`.
- **Sharp picture:** the display runs in HiDPI (Retina) mode at the tablet's native resolution, with two extra modes that give you more workspace.
- **Low latency:** hardware HEVC at up to 60 fps. If the tablet falls behind, frames are skipped instead of queued.
- **USB only:** no Wi-Fi, account or cloud service. The Mac listens only on `127.0.0.1`.
- **Small:** plain Swift and Java, with no third-party libraries.

> [!NOTE]
> ExtendMac is display-only: touch and stylus input are not sent back to the Mac. The app's interface is currently in Portuguese.

## Requirements

**To run**

- An Apple silicon Mac with macOS 14 or later
- An Android **tablet** with Android 11 or later and [USB debugging](https://developer.android.com/studio/debug/dev-options) enabled
- `adb`, from Android Studio or `brew install android-platform-tools`
- A USB cable that carries data

**To build**, you also need:

- Xcode or its Command Line Tools
- JDK 21
- Android SDK Platform 36 and Build Tools

## Getting started

From the root of this repository:

```bash
./build.sh --install
open /Applications/ExtendMac.app
```

Then:

1. Allow **Screen Recording** when macOS asks. If it still says permission is missing, quit and reopen the app.
2. Connect the tablet by USB and accept the debugging prompt on its screen.
3. Arrange the new display, named "Tablet Android", in **System Settings → Displays**.

Run `./build.sh` without `--install` to leave the app in `build/ExtendMac.app`.

### Build options

| Variable | Purpose | Default |
| --- | --- | --- |
| `ANDROID_HOME` | Android SDK location | `~/Library/Android/sdk` |
| `EXTENDMAC_JAVA_HOME` | JDK used for the Android build | The installed JDK 21 |
| `EXTENDMAC_SIGN_ID` | Code-signing identity for the Mac app | Ad-hoc signing |

With ad-hoc signing, macOS may ask for Screen Recording permission again after each rebuild. To avoid that, set `EXTENDMAC_SIGN_ID` to one of the identities listed by `security find-identity -v -p codesigning`.

## How it works

```mermaid
flowchart LR
    subgraph Mac
        A[Virtual display] --> B[ScreenCaptureKit]
        B --> C[VideoToolbox<br/>HEVC encoder]
    end
    subgraph Tablet
        D[MediaCodec<br/>HEVC decoder] --> E[Screen]
    end
    C -- "video over USB (adb reverse)" --> D
    D -. "frame acknowledgements" .-> C
```

1. The Mac app looks for a USB device that identifies itself as a tablet. Phones are ignored, so a development phone can stay plugged in.
2. It opens an `adb reverse` tunnel on port 27321 and launches the Android app with a random token generated for that run. Connections without the token are rejected.
3. The tablet reports its panel size, and the Mac creates a matching virtual display.
4. The tablet acknowledges each frame it renders. At most four frames are in flight, and newer frames replace older ones that are still waiting.

### Latency

On the author's setup, the app logged a median of about 30–45 ms per frame, with mostly static content on screen. This runs from the start of encoding until the Mac receives the tablet's acknowledgement, so it excludes screen capture and the panel's own delay. Your results will depend on the tablet.

ExtendMac logs its frame rate, bitrate and latency during use:

```bash
tail -f ~/Library/Logs/ExtendMac.log
```

## Troubleshooting

| Menu bar status | What to do |
| --- | --- |
| `adb não encontrado` (adb not found) | Install `adb` with Homebrew or Android Studio. Other install locations are not searched. |
| `Falta permitir Gravação de Tela` (Screen Recording not allowed) | Allow ExtendMac under **System Settings → Privacy & Security**, then reopen it. |
| `Conecte o tablet no USB` (connect the tablet) | Check the cable, USB debugging and the authorization prompt. `adb devices -l` should list the tablet as `device`. |
| `Instalação bloqueada no tablet` (installation blocked) | Allow installs over USB on the tablet, then choose **Reconectar tablet** (Reconnect tablet). |
| `Porta 27321 ocupada` (port in use) | Quit any other copy of ExtendMac, or whatever is using the port. |

**Updating:** the companion app is only installed when it is missing. After changing the Android code, run `adb uninstall br.extendmac` and reconnect.

## Limitations

- The virtual display relies on `CGVirtualDisplay`, a **private macOS API**. A future macOS release could break it.
- One tablet at a time, in landscape only.
- Video only, with no audio.

## Project layout

```text
mac/main.swift          Menu bar app, adb, connection and virtual display
mac/Streamer.swift      Screen capture, HEVC encoding and frame pacing
mac/VirtualDisplay.h    Declarations for the private CoreGraphics API
android/                Companion app: receives, decodes and displays the video
assets/                 Icon and illustration sources, with a script to render them
build.sh                Builds the APK and the Mac app that contains it
```

## License

[MIT](LICENSE)
