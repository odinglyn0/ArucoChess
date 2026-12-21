# Aruco Chess

An iPhone detects four ArUco corner markers, estimates the grid and recognises unmarked chess pieces on the device. A React dashboard on the Mac changes modes and displays results. Both devices connect independently to a hosted Supabase project.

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
python3 tools/prepare_chessq.py
xcodegen generate
open ArucoChess.xcodeproj
```

The preparation script downloads a pinned [ChessQ Lite V6 Core ML model](https://huggingface.co/joelseytre/chessq-lite/blob/main/COREML.md), checks its SHA-256 and extracts it into Models. The weights by Joël Seytre are licensed for noncommercial use under [PolyForm Noncommercial 1.0.0](Camera/Licenses/ChessQ-LICENSE.txt). The app bundles the [required notice](Camera/Licenses/ChessQ-NOTICE.txt) and [DINOv2 licence](Camera/Licenses/ChessQ-LICENSE-DINOv2.txt).

Choose the ArucoChess target, enable automatic signing and select your Apple team. Pick a unique bundle identifier if needed. For first-time wireless pairing, use Xcode 27 and an iPhone on iOS 27 or later. Open Device Hub, choose **+ → Pair Nearby Device → iPhone** and follow the prompts on both devices on the same Wi-Fi. See [Apple’s pairing instructions](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/). Once paired, select the iPhone as the run destination and run the app.

1. Open the dashboard and allow the phone camera and motion permissions. The dashboard automatically displays a single-use pairing code whenever the project is connected and awaiting a phone.
2. The app immediately scans with the message **Point at QR code.** A valid previous lease resumes automatically. Otherwise, point the camera at the dashboard. Capture starts as soon as the pairing succeeds. Only scan codes from your own dashboard and keep the code private. Anyone with a copy can read that session’s broadcast.
3. Choose **Calibrate → Top left**. Centre one tag in the dashed rectangle. Hold it there for at least 650 ms and the automatically selected stable frame count, or press **Done** on the phone or dashboard to accept a fresh detection sooner. Each beep advances to the next corner. From White’s side the order is top left (a8, default 90), top right (h8, 91), bottom left (a1, 93), bottom right (h1, 92). The default dictionary is DICT_4X4_100. Duplicate and reused corner IDs are excluded. All four IDs are committed together to the phone’s SQLite database. Cancelling leaves the last saved set intact.
4. Bring the entire board into view and choose **Live board**. The four marker centres supply an initial estimate. For precision, the camera needs a clear view of the checker pattern at least once. The phone measures 49 inner intersections in the background to learn the offsets of all 16 marker corners. It can also learn tag shapes directly from four visible corners. With three markers visible it reuses those shapes, or estimates the board pose from camera intrinsics and the three centres. It checks candidate poses against the shape and size of the three rectified marker squares. After seeing all four markers together, it can recover a two-marker pose using eight measured marker corners and planar pose estimation. That recovery requires image support from the grid. Motion from ARKit, the gyro and the accelerometer triggers refinement. Optical flow can bridge brief gaps. The app can only estimate the playing area from marker centres when the actual grid has never been visible.
5. Point the camera at the pieces with the entire playing area in frame. The camera overlay labels files A–H and ranks 1–8 and marks the projected centre of every square. The digital board uses the same coordinates. Hover over a square for its label, classification and available measurements.
6. The app keeps the display awake in the foreground. Backgrounding pauses capture. Returning while the lease is valid resumes automatically. **End Session** deletes the local ticket and requests revocation. The phone returns to the scanner and a fresh code appears automatically on the dashboard.

Use diffuse light and flat corner markers with white margins. Keep all four markers fixed in the board plane. View the playing surface from above or at an angle that separates the piece profiles. No piece tags or registration are needed.

## Piece recognition

The iPhone uses camera intrinsics and grid geometry to estimate the viewing angle, orient the board and leave more room around tall pieces at lower elevations. A background worker processes a 644 × 644 RGB crop from the original camera buffer. The crop preserves perspective. The network predicts an empty square or one of twelve pieces at each of 64 positions, ordered from a8 to h1. The dashboard receives classifications even when the preview is blank or masked.

The phone weights up to six recent readings by grid support, motion and tracking method. Initial display requires at least 1.15 seconds of observations and agreement on 40 or more squares. The four corner IDs define the axes. To resist flips, the phone compares four orientations against local contrast and texture measured inside each projected square and the previously confirmed piece locations. Flat areas can veto spurious detections. In overhead views a clear discrepancy between local contrast and the predicted piece colour can flag a square as uncertain. Ordinary moves with consistent piece geometry can update both squares together. Other changes need 2.5 seconds of sustained agreement, increasing to four seconds for a larger rearrangement. Unknown squares use question marks. Disputed pieces retain their last confirmed values briefly. After 2.4 seconds of sustained disagreement within a visible board they can revert to uncertain. If tracking is lost, the dashboard marks the board as held until reacquisition. The position is scoped to the current session and calibration. The phone discards stale results after large movements and throttles inference under thermal pressure. Inference is serial. A system memory warning triggers model release and a cooldown. The reader also checks for at least 600 MB of available process memory before starting inference. This reduces risk but cannot guarantee the OS will keep the app alive. A confidence score is a model estimate. Reflections, occlusion, extreme angles, unusual pieces and ambiguous orientation can all produce wrong positions. The app does not infer legal move history.

## Camera and stream

**Blank** hides the entire preview and stops sending JPEGs. This choice persists until you select a different feed. Otherwise, **Tags only** is the initial feed on connection. The phone masks the image outside freshly detected tag polygons before JPEG encoding. **Grayscale** and **Colour** show the whole scene. The phone controls the torch and exposure using brightness, contrast, highlights, tag detection, measured edge coverage and thermal state. The phone prioritises tag focus, retries the last location and falls back to continuous autofocus. The iPhone 14 has fixed lens apertures. The app adjusts exposure time limits using motion and focal length. The detector adjusts tag retention, minimum marker size, corner refinement and read stability as conditions change. It checks all three 100-marker dictionaries (4×4, 5×5 and 6×6), switching after three consistent observations with no current-family detections. Keep the markers on a single board in the same family. Processing time, thermal state, delivery rate, drops and server acknowledgements govern frame pacing, image size and compression. Held positions never expose pixels or qualify for a new corner read.

Above **End Session** the phone plots a scrolling 20-second graph of Supabase Realtime acknowledgement latency, process CPU as a percentage of available cores, and physical memory footprint in decimal MB. The resource timer targets 16 ms. Each trace uses the matching colour on the left, with a shared zero. Network metrics update every 100 ms. RTT averages acknowledged broadcasts over the last second. Video fps and Mbps count acknowledged video messages in that window, including their encoded envelope. Dropped counts video frames lost to backpressure, encoding, size limits or transport failure in the current connection. Intentional frame pacing and disabled video are excluded. These figures measure the phone-to-server path. Browser rendering adds further delay.

## Detection sounds

The phone plays a short high beep at full app gain when it accepts a corner or recognises a new piece on a square. A lower buzz sounds once after two seconds of uncertain readings. A high descending chirp indicates dropped video at most once per clock minute. The allowance resets at the next minute boundary. The log and drop counter still record every drop. A five-note motor-like startup cue plays after all corners are visible and the first mesh correction has been stable for three observations. It suppresses drop chirps during playback. Use the iPhone media volume to set loudness. Playback follows the active output route, including headphones.

## Transport and data lifetime

- The Mac uses HTTPS Data API calls to manage one row per session. The phone uses restricted RPCs. The table denies direct access to anonymous and authenticated users. The current report includes the mode, automatic settings, corner calibration, recent logs and latest observation. One command can be outstanding, with a revision and acknowledgement guarding concurrent changes.
- Pairing is a custom proof-of-possession exchange inspired by PKCE. The QR invite lasts two minutes. An atomic claim consumes it and binds a 30-second ticket to a SHA-256 challenge. The verifier lives in memory. The phone saves a resume ticket with the device token, session key, last command revision and mode in its unlocked, device-only Keychain. Expired tickets are discarded when checked. This flow has no OAuth identity provider or refresh token.
- A heartbeat renews a 20-second lease. Explicit session termination requests deletion. Lost connectivity or process termination leaves the row to expire. A minute-based cleanup job deletes expired rows. Project backups and platform logs follow the operator’s retention policies.
- The iPhone sends individual JPEGs and matching metadata via Realtime Broadcast over WSS, encrypted with a per-session AES-GCM key. The public topic transports ciphertext. The session row stores the latest observation without the JPEG. Live video has no recording or playback path. The phone limits outstanding frames to two, adapts JPEG quality toward the adaptive bitrate target and omits oversized images. FPS and bitrate are targets. Realtime message and egress quotas apply even when the browser is closed. End the phone session when finished.
- Telemetry includes the frame sequence, estimated UTC milliseconds, monotonic capture time, source resolution, intrinsics in pixels (fx, fy, cx, cy), camera-to-world transform in column-major order, ARKit tracking state, exposure, light estimate, and available motion data. Rotation is in radians per second, acceleration and gravity in g. Pose is relative to the AR session origin and may drift with poor visual features. Board mapping uses the marker plane independently.
- **Blank** keeps telemetry and the selected detector mode active. With Realtime unavailable, the dashboard falls back to the latest observation from the Data API.

## Square geometry and scale

The iPhone rectifies the marker region into a 288 × 288 grayscale input. The bundled convolutional network predicts horizontal and vertical boundary likelihoods. Local luminance gradients add contrast information. The detector masks decoded markers, searches for grid spacing on both axes, then measures 144 boundary segments. A robust fit downweights outliers and estimates nine straight lines in each direction with spacing, tilt and temporal constraints. The 81 intersections are projected back into the camera image. Diagonal intersections locate the centres of all 64 projected squares. Solid lines indicate image support and dashed lines indicate estimated locations. A whole-grid estimate can be provisional when there is little visible contrast.

ARKit supplies camera poses, intrinsics and sparse world points. With the whole board visible, a small sideways camera movement relative to a stationary board can supply enough parallax for 3D triangulation. A consistent cluster of ARKit features can alternatively estimate a common plane. The dashboard shows approximate playing-area dimensions and individual square estimates on hover. These estimates exclude any frame around the playing area. Reflections, transparent surfaces, incorrect depth, board movement during triangulation and occlusion can bias results. The plane estimate cannot recover individual bumps. No physical dimensions are assumed.

The separate BoardEdges Core ML model was trained on synthetic checker patches with warped geometry, contrast changes, clear and striped regions, simulated marker occlusions, noise, blur and negative examples. Its accuracy on a particular physical board needs independent measurement. To retrain from the repository root, create a Python 3.11 environment with torch 2.7.1, numpy 1.26.4, opencv-python-headless 4.11.0.86 and coremltools 9.0. Create the .build directory and run `python training/board_edges.py`. The app uses the exported model for grid fitting.

## Device trace

The live trace combines phone capture, ARKit pose quality, detector decisions, network acknowledgements and Mac relay events. It excludes credentials and frame data. The Mac keeps a per-session in-memory queue of up to 2 MiB of UTF-8 text. Its budget adjusts to available system memory and relay resident size. Search examines the retained backlog and shows the latest 180 matches. Pause freezes the view. Save downloads the retained log. Individual trace events may be lost during outages or overload. Ending the session removes access to the trace.

## Verification

The pull request workflow builds for iPhone, runs simulator tests with generated markers, builds the dashboard, exercises frame authentication and runs the migration against a disposable Supabase stack. Physical focus, network latency, camera pose and signing still require device verification.
