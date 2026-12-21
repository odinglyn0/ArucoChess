# Aruco Chess

An iPhone runs the camera, detects ArUco markers, captures rectified tag images, maps piece positions and owns the piece library. A React dashboard on the Mac changes modes and displays results. Both devices connect independently to a hosted Supabase project.

## Run the dashboard

On macOS, install Node 22 or later, uv and Python 3.12 or later. Run these commands in the repository.

```sh
npm --prefix web ci
npm --prefix web run build
uv run --locked --python 3.13 python relay.py
```

Open [the console](http://127.0.0.1:8787). Use a dedicated Supabase project with the Data API, public Realtime channels and pg_cron available. Run [the session migration](supabase/migrations/20261221000000_camera.sql) once in its SQL editor. Copy the project URL, publishable key and secret key from project settings into the dashboard. Legacy anon and service_role keys are supported.

The Mac service binds only to loopback. Run it on a trusted machine. The browser wraps the credentials with a per-process public key before submission. The service stores them in macOS Keychain. The secret key has administrative privileges across the project. It stays out of QR codes, application bundles and browser responses. To remove the saved keys, stop the service and delete the ArucoChess item in Keychain Access.

## Build and pair the phone

Install Xcode 26 or newer and XcodeGen. The minimum deployment target is iOS 17. Generate the project once before choosing a signing team. Regenerating replaces project-editor changes.

```sh
brew install xcodegen
xcodegen generate
open ArucoChess.xcodeproj
```

Choose the ArucoChess target, enable automatic signing and select your Apple team. Pick a unique bundle identifier if needed. For first-time wireless pairing, use Xcode 27 and an iPhone on iOS 27 or later. Open Device Hub, choose **+ → Pair Nearby Device → iPhone** and follow the prompts on both devices on the same Wi-Fi. See [Apple’s pairing instructions](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/). Once paired, select the iPhone as the run destination and run the app.

1. Open the dashboard and allow the phone camera and motion permissions. The dashboard automatically displays a single-use pairing code whenever the project is connected and awaiting a phone.
2. Scan the code inside the app. Capture starts immediately. Only scan codes from your own dashboard and keep the code private. Anyone with a copy can read that session’s broadcast.
3. Choose **Calibrate → Top left**. Centre one tag in the dashed rectangle. Hold it there for at least 650 ms and the configured stable frame count, or press **Done** on the phone or dashboard to accept a fresh detection sooner. Each beep advances to the next corner. From White’s side the order is top left (a8, default 90), top right (h8, 91), bottom left (a1, 93), bottom right (h1, 92). The default dictionary is DICT_4X4_100. Duplicate, reused and assigned piece IDs are excluded. All four IDs are committed together to the phone’s SQLite database. Cancelling leaves the last saved set intact.
4. Bring the entire board into view and choose **Live board**. The four marker centres supply an initial estimate. For precision, the camera needs a clear view of the checker pattern at least once. The phone measures 49 inner intersections in the background to learn the offsets of all 16 marker corners. It then uses the learned geometry with at least three markers. Motion from ARKit, the gyro and the accelerometer triggers refinement. Optical flow can bridge brief gaps. The app can only estimate the playing area from marker centres when the actual grid has never been visible.
5. Use **Register tag** with one non-corner marker in view. The phone waits for stable detections, captures the marker and returns the dictionary bytes in canonical orientation. Choose a colour and piece, then save. Each dictionary has its own assignments. In tracking mode duplicate piece IDs stay unplaced. A square with multiple detections shows an exclamation mark.
6. The app keeps the display awake in the foreground. Backgrounding pauses capture. Returning while the lease is valid resumes automatically. **End Session** deletes the local ticket and requests revocation. A fresh code appears automatically on the dashboard.

Use a transparent playing surface, diffuse light, flat markers with white margins and an unobstructed view of all four corners. Mount the camera far enough away to focus across the board. Keep the corner and piece markers coplanar to minimise parallax. The calibrated coordinates measure tag centres in square widths from a8 toward h1.

## Camera and stream

**Blank** hides the entire preview and stops sending JPEGs and registration crops. This choice persists until you select a different feed. Otherwise, **Tags only** is the initial feed on connection. The phone masks the image outside freshly detected tag polygons before JPEG encoding. **Grayscale** and **Colour** show the whole scene. The dashboard can adjust the torch and exposure compensation where available. The phone prioritises tag focus, retries the last location and falls back to continuous autofocus. The iPhone 14 has fixed lens apertures. The app adjusts exposure time limits using motion and focal length. The detector holds missing tags for 450 ms by default. Held positions never expose pixels or qualify for a new corner read.

Above **End Session** the phone plots a scrolling 20-second graph of Supabase Realtime acknowledgement latency. RTT averages acknowledged broadcasts over the last second. Video fps and Mbps count acknowledged video messages in that window, including their encoded envelope. Dropped counts video frames lost to backpressure, encoding, size limits or transport failure in the current connection. Intentional frame pacing and disabled video are excluded. These figures measure the phone-to-server path. Browser rendering adds further delay.

## Detection sounds

The phone plays a short high beep at full app gain when it captures a tag or confirms a newly visible registered piece. A lower buzz sounds once after two seconds without a registration capture or after 750 ms of lost, unknown or duplicate IDs in tracking mode. A missed frame stays quiet. Use the iPhone media volume to set loudness, or disable **Detection sounds** in dashboard settings. Playback follows the active output route, including headphones.

## Transport and data lifetime

- The Mac uses HTTPS Data API calls to manage one row per session. The phone uses restricted RPCs. The table denies direct access to anonymous and authenticated users. The current report includes the active capture, configuration, library, recent logs and latest observation. One command can be outstanding, with a revision and acknowledgement guarding concurrent changes.
- Pairing is a custom proof-of-possession exchange inspired by PKCE. The QR invite lasts two minutes. An atomic claim consumes it and binds a 30-second ticket to a SHA-256 challenge. The verifier lives in memory. The phone saves a resume ticket with the device token, session key, last command revision and mode in its unlocked, device-only Keychain. Expired tickets are discarded when checked. This flow has no OAuth identity provider or refresh token.
- A heartbeat renews a 20-second lease. Explicit session termination requests deletion. Lost connectivity or process termination leaves the row to expire. A minute-based cleanup job deletes expired rows. Project backups and platform logs follow the operator’s retention policies.
- The iPhone sends individual JPEGs and matching metadata via Realtime Broadcast over WSS, encrypted with a per-session AES-GCM key. The public topic transports ciphertext. Only the latest observation and registration crop go into the session row. Live video has no recording or playback path. The phone limits outstanding frames to two, adapts JPEG quality toward the requested bitrate and omits oversized images. FPS and bitrate are targets. Realtime message and egress quotas apply even when the browser is closed. End the phone session when finished.
- Telemetry includes the frame sequence, estimated UTC milliseconds, monotonic capture time, source resolution, intrinsics in pixels (fx, fy, cx, cy), camera-to-world transform in column-major order, ARKit tracking state, exposure, light estimate, and available motion data. Rotation is in radians per second, acceleration and gravity in g. Pose is relative to the AR session origin and may drift with poor visual features. Board mapping uses the marker plane independently.
- **Camera only** disables detection. **Blank** keeps telemetry and the selected detector mode active. With Realtime unavailable, the dashboard falls back to the latest observation from the Data API.

## Verification

The pull request workflow builds for iPhone, runs simulator tests with generated markers, builds the dashboard, exercises frame authentication and runs the migration against a disposable Supabase stack. Physical focus, network latency, camera pose and signing still require device verification.
