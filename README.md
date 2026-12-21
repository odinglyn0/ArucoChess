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

1. Click **Generate pair code**. Open the app and allow the camera and motion permissions.
2. Scan the code inside the app. Check the project identifier before pressing **Start Session**. Anyone with a copy of the QR can read that session’s broadcast, so keep it private.
3. Use **Register tag** with one non-corner marker in view. The default is DICT_4X4_100. The phone waits for three consecutive detections, captures the marker and returns the dictionary bytes in canonical orientation. Choose a colour and piece, then save. The phone confirms after committing to SQLite. Each dictionary has its own assignments.
4. Use **Calibrate** to enter corner IDs and dimensions. Defaults are 96 at a8, 97 at h8, 98 at h1 and 99 at a1. Place marker centres exactly at the outer corners for zero offset. For markers 15 mm outside both adjacent edges, set the offset to 15. Use negative values for inset centres.
5. Use **Live board** to track. The phone computes a projective transform on every detection frame. The corner labels handle rotations and the view from below. Missing, duplicate or invalid corners suppress square reporting. Duplicate piece IDs stay unplaced. A square with multiple detections shows an exclamation mark.
6. Press **End Session** or leave the foreground to stop capture and discard pairing. The phone keeps assignments and settings. The dashboard can also delete the session. A new connection requires a fresh code.

Use a transparent playing surface, diffuse light, flat markers with white margins and an unobstructed view of all four corners. Mount the camera far enough away to focus across the board. Keep the corner and piece markers coplanar to minimise parallax. The calibrated coordinates measure tag centres in square widths from a8 toward h1.

## Detection sounds

The phone plays a short high beep at full app gain when it captures a tag or confirms a newly visible registered piece. A lower buzz sounds once after two seconds without a registration capture or after 750 ms of lost, unknown or duplicate IDs in tracking mode. A missed frame stays quiet. Use the iPhone media volume to set loudness, or disable **Detection sounds** in dashboard settings. Playback follows the active output route, including headphones.

## Transport and data lifetime

- The Mac uses HTTPS Data API calls to manage one row per session. The phone uses restricted RPCs. The table denies direct access to anonymous and authenticated users. The current report includes the active capture, configuration, library, recent logs and latest observation. One command can be outstanding, with a revision and acknowledgement guarding concurrent changes.
- Pairing is a custom proof-of-possession exchange inspired by PKCE. The QR invite lasts two minutes. An atomic claim consumes it and binds a 30-second ticket to a SHA-256 challenge. The verifier and subsequent device token live in phone memory. This flow has no OAuth identity provider or refresh token.
- A heartbeat renews a 20-second lease. Normal shutdown requests deletion. Lost connectivity or process termination leaves the row to expire. A minute-based cleanup job deletes expired rows. Project backups and platform logs follow the operator’s retention policies.
- The iPhone sends individual JPEGs and matching metadata via Realtime Broadcast over WSS, encrypted with a per-session AES-GCM key. The public topic transports ciphertext. Only the latest observation and registration crop go into the session row. Live video has no recording or playback path. The phone limits outstanding frames to two, adapts JPEG quality toward the requested bitrate and omits oversized images. FPS and bitrate are targets. Realtime message and egress quotas apply even when the browser is closed. End the phone session when finished.
- Telemetry includes the frame sequence, estimated UTC milliseconds, monotonic capture time, source resolution, intrinsics in pixels (fx, fy, cx, cy), camera-to-world transform in column-major order, ARKit tracking state, exposure, light estimate, and available motion data. Rotation is in radians per second, acceleration and gravity in g. Pose is relative to the AR session origin and may drift with poor visual features. Board mapping uses the marker plane independently.
- **Camera only** disables detection. **Settings → Stream video** can suppress preview JPEGs while keeping telemetry and detection active. With Realtime unavailable, the dashboard falls back to the latest observation from the Data API.

## Verification

The pull request workflow builds for iPhone, runs simulator tests with generated markers, builds the dashboard, exercises frame authentication and runs the migration against a disposable Supabase stack. Physical focus, network latency, camera pose and signing still require device verification.
