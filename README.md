# Aruco Chess

The iPhone detects board markers, estimates a grid and follows untagged pieces by comparing changes in square occupancy against legal chess moves. The React dashboard displays a fixed Three.js board with the live iPhone camera pose. Both devices connect independently to a hosted Supabase project.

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
2. The app immediately scans with the message **Point at QR code.** A valid previous lease resumes automatically. Otherwise, point the camera at the dashboard. Capture starts as soon as the pairing succeeds. Only scan codes from your own dashboard and keep the code private. Anyone with a copy can read that session’s broadcast.
3. Choose **Calibrate → Top left**. Centre one tag in the dashed rectangle. Hold it there for at least 650 ms and the automatically selected stable frame count, or press **Done** on the phone or dashboard to accept a fresh detection sooner. Each beep advances to the next corner. From White’s side the order is top left (a8, default 90), top right (h8, 91), bottom left (a1, 93), bottom right (h1, 92). The default dictionary is DICT_4X4_100. Duplicate and reused corner IDs are excluded. All four IDs are committed together to the phone’s SQLite database. Cancelling leaves the last saved set intact.
4. Bring the entire board into view and choose **Live board**. The four marker centres supply an initial estimate. For precision, the camera needs a clear view of the checker pattern at least once. The phone measures 49 inner intersections in the background to learn the offsets of all 16 marker corners. It can also learn tag shapes directly from four visible corners. With three markers visible it reuses those shapes, or estimates the board pose from camera intrinsics and the three centres. It checks candidate poses against the shape and size of the three rectified marker squares. After seeing all four markers together, it can recover a two-marker pose using eight measured marker corners and planar pose estimation. That recovery requires image support from the grid. Motion from ARKit, the gyro and the accelerometer triggers refinement. Optical flow can bridge brief gaps. The app can only estimate the playing area from marker centres when the actual grid has never been visible.
5. Place up to eight extra unique markers in the same family on the same plane, preferably outside the squares. Spread them out on different sides. Show the four corners and the references together for several frames. Each reference needs four consistent measurements. Moving the phone is fine. If you reposition markers, restart tracking by reconnecting or recalibrating.
6. The app keeps the display awake in the foreground. Backgrounding pauses capture. Returning while the lease is valid resumes automatically. **End Session** deletes the local ticket and requests revocation. The phone returns to the scanner and a fresh code appears automatically on the dashboard.

## Following a game

Use diffuse light and start with the standard position, White to move. Keep the board in view for best coverage. Wait for **Starting position detected** or **Tracking**. Lift your hand clear after each move. The phone listens for the reply as soon as it confirms a move. The model recognises occupancy. The game record supplies identities. A saved position can be displayed before visual confirmation. **New game** clears the saved record. **Undo** reverts the most recent move. The record persists locally on the phone across reconnects and app launches.

The phone checks for a sustained return to the initial layout. If the recorded occupancy differs, the phone keeps the previous move list and outcome in SQLite and begins a fresh game. A reset without a terminal result is recorded as **Board reset**. Checkmate, stalemate, basic insufficient material, fivefold repetition and the automatic 75-move draw stop play. Repetition of the initial position during play preserves the game. A single persistent displacement with no legal explanation can show **Illegal move** or **Wrong turn**. Return the piece to clear the warning. The phone cannot infer resignation, agreed draws, clock expiry or every illegal capture from a board image.

The tracker learns a local brightness pattern for each square from two confident readings that agree with the saved position or five stable views of that square. It checks each legal move against its source and destination, including both rook squares for castling and the removed pawn for en passant. Both endpoints must visibly change. For an ordinary move to an empty square, strong changes at both ends can compensate for a mistaken occupancy prediction at one end. A detected lift can support a clear arrival for 2.5 seconds while the source still looks changed. Several neighbouring changes indicate a possible hand over the move. Uncertain or clipped squares elsewhere do not block it. Confirmation needs at least three consistent readings spanning 120 ms. A brief gap in board lock retains the candidate for up to 850 ms. Captures also need a change in the expected direction of brightness on the occupied destination. Ambiguous captures and promotions can require a choice. A lifted piece alone should not advance the game. Occlusions, glare, similar piece colours and missed moves can cause mistakes. Occupancy cannot distinguish two pieces swapped on occupied squares or reconstruct an arbitrary midgame position.

The 3D view uses square widths as units. Drag to orbit, right-drag to pan and scroll to zoom. **Fit** includes the current camera and **Top** centres the board. The orange frame represents camera orientation and field of view. If the square fit fails, the viewport estimates a level plane from the four corner rays and ARKit gravity. ARKit motion bridges up to eight seconds of missing corners. Relative mode displays device motion from a provisional origin before board lock. Translation uses the measured pitch when available and a 50 mm display estimate otherwise. Stale telemetry hides the camera. The green marks are learned reference centres. Grey marks are unavailable or inconsistent. The RMS statistic measures reprojection error against the fitted grid, not absolute positioning accuracy.

### Design and model provenance

[Chen and Wang](https://www.mdpi.com/2073-431x/8/1/14) discuss chessboard localisation and occupancy detection. [Chesscog](https://georg.woelflein.eu/blog/2021/chesscog/) separates occupancy estimation from classification. Here the phone runs only the [CrispChess occupancy network](https://huggingface.co/cstr/chess-board-photo-onnx) on 64 overlapping crops. A single worker handles eight squares per batch. While the worker is busy, the newest usable frame replaces the waiting frame. The trace shows the age of completed observations. Live metadata carries 64 occupancy percentages and 64 change scores in board order. The small brightness patterns stay on the phone. The phone retains references for unchanged squares across turns. It can miss moves if it never sees the relevant squares clearly or if a reply obscures the first move before confirmation. Validate on a labelled recording of the specific set before relying on accuracy. Count false moves, misses, capture precision, time to confirmation and pose drift separately across viewing angles.

The [MIT licence](Models/LICENSE) accompanies the converted model. Download [the source ONNX file](https://huggingface.co/cstr/chess-board-photo-onnx/resolve/4690fd5418ff7c405a76d1c156077ecd865ac053/board_photo_occupancy.onnx) to .build/occupancy.onnx. To regenerate, run `uv run --python 3.12 --no-project --with onnx --with torch==2.7.0 --with coremltools --with 'numpy<2.3' python training/occupancy.py .build/occupancy.onnx`.

With missing corners, the tracker can use a robust planar fit from at least three widely distributed markers. The phone uses [OpenCV pose estimation](https://docs.opencv.org/4.x/d5/d1f/calib3d_solvePnP.html) with ARKit camera intrinsics and 81 corrected grid intersections. The viewport combines [Three.js orbit controls](https://threejs.org/docs/pages/OrbitControls.html) with a [Blender-style axis gizmo](https://docs.blender.org/manual/en/latest/editors/3dview/display/gizmo.html).

## Camera and stream

### Full-resolution stills

**Capture full-resolution photo** requests one unmasked colour photo even in **Tags only** or **Blank**. The iPhone chimes when ARKit returns a frame. The camera stays in its current session. A background task encodes a quality 0.96 JPEG and uploads authenticated chunks on a separate Realtime topic over HTTPS. The per-photo key travels inside the existing encrypted stream. The phone expires the transfer after 60 seconds. A missing chunk or key fails the download. Upload and video still share the network and device resources.

The ZIP contains `frame.jpg` and `frame.json`. Top-level camera data, marker detections and grid are from the still. Motion has its own sample time. The nested `observation` is the latest tracking frame with its own timestamps, occupancy, current game, calibration and quality readings where available. Check both timestamps before comparing a fast move. The still is full scene and may include people or surroundings. Keep downloaded files private.

### Optional DINOv2 reviewer

Use a separate environment on the dashboard host. The server verifies the pinned [DINOv2 ViT-B/14 weights](https://huggingface.co/timm/vit_base_patch14_dinov2.lvd142m) before loading. For Jetson, use a compatible CUDA-enabled PyTorch and torchvision environment for that board and forward the Mac dashboard to Jetson loopback with SSH. The reviewer selects CUDA, Apple MPS or CPU in that order.

```sh
uv venv .build/reviewer --python 3.12
uv pip install --python .build/reviewer/bin/python 'torch>=2.7' 'timm>=1.0,<2' 'safetensors>=0.5' 'numpy>=2' 'pillow>=11' 'aiohttp>=3.12,<4'
mkdir -p .build/models
curl -fL https://huggingface.co/timm/vit_base_patch14_dinov2.lvd142m/resolve/4685c99dabffe5affac90bd99dbffd25801ae58d/model.safetensors -o .build/models/model.safetensors
.build/reviewer/bin/python -u reviewer.py
```

Starting the reviewer explicitly shares rectified colour board crops with the paired dashboard in every preview mode, including **Blank**. The lease expires after 25 seconds without renewal. Stop the process to end review. The live preview and the database report omit the crops. While the process runs, the encrypted stream carries them to local dashboard clients. Crops may include a hand. Leave the starting position still until the terminal reports three references. Use `--learn-current` only if you verified that the saved game matches the physical board. With existing references this adds three live examples. The gallery stays in memory. An incorrect reference can teach the wrong labels.

For a high-resolution comparison, download a known position as `reference.zip`, verify the saved squares in its JSON and download a second photo after play. Run `.build/reviewer/bin/python reviewer.py --reference reference.zip --photo position.zip` to print per-square cosine similarities. The empty string denotes an empty square. Scores are similarities. They are uncalibrated. Repeat `--reference` with verified positions to seed the live gallery. The model uses raw and contrast-normalised 112 × 112 crops and nearest labelled examples. It can only recognise classes present in its gallery. The phone proposes legal candidates. Ambiguous changes and captures require consistent source and destination classifications across two crops or a manual choice. Freshness, game revision and proposal checks reject delayed responses. When the phone has no candidate, the server can recover an ordinary legal move after three consistent observations. It combines source vacancy with destination identity or a unique same-colour arrival and a strong local texture change. The phone rechecks legality and occupancy before committing. Four matching classifications of all starting squares can confirm a reset.


The phone requests a full-board check every second while the grid is clear. It accelerates to 150 ms intervals on changes and after regaining the board. The reviewer can start collecting votes on the first candidate while the phone checks stability. A recent automatic non-capture can be redirected to a different empty legal destination from the same source within eight seconds if three frames and phone evidence agree. Manual moves are excluded.

**Grad-CAM** shows the most recent DINOv2 square matches on the colour or grayscale preview. **Last scan** pairs the map with its exact colour input from the encrypted stream. Switch Grad-CAM off in this view to inspect the raw crop. **Live** returns to the camera. Warmer areas contributed more to the winning exemplar similarity within that square. Each square has its own scale, so brightness does not measure confidence across squares. A separate worker computes gradients through the final transformer block on demand using the saved inputs from the decision. Maps travel over loopback port 8788 and expire after 2.5 seconds or a position change. When running on Jetson, also forward that port back to the dashboard host.

### Preview modes

**Blank** hides the entire preview and stops sending preview JPEGs. This choice persists until you select a different feed. Otherwise, **Colour** is the initial feed on connection. **Tags only** masks the image outside freshly detected tag polygons before JPEG encoding. **Grayscale** and **Colour** show the whole scene. The phone controls the torch and exposure using brightness, contrast, highlights, tag detection, measured edge coverage and thermal state. The phone retries focus on missing tags even while others are visible. The phone meters raw luminance before applying smoothed contrast gain. The iPhone 14 has fixed lens apertures. The app adjusts exposure time limits using motion and focal length. The detector adjusts tag retention, minimum marker size, corner refinement and read stability as conditions change. It checks all three 100-marker dictionaries (4×4, 5×5 and 6×6), switching after three consistent observations with no current-family detections. Keep the markers on a single board in the same family. Processing time, thermal state, delivery rate, drops and server acknowledgements govern frame pacing, image size and compression. Held positions never expose pixels or qualify for a new corner read.

The iPhone shows the system thermal state beside **initialised**. Above **End Session** the phone plots a scrolling 20-second graph of Supabase Realtime acknowledgement latency, process CPU as a percentage of available cores, and physical memory footprint in decimal MB. The resource timer targets 16 ms. Each trace uses the matching colour on the left, with a shared zero. Network metrics update every 100 ms. RTT averages acknowledged broadcasts over the last second. Video fps and Mbps count acknowledged video messages in that window, including their encoded envelope. Dropped counts video frames lost to backpressure, encoding, size limits or transport failure in the current connection. Intentional frame pacing and disabled video are excluded. These figures measure the phone-to-server path. Browser rendering adds further delay.

### Reflections

The phone measures the central 30 × 30 pixels of every rectified square before tone correction. It uses [ARKit’s full-range camera values](https://developer.apple.com/documentation/arkit/arframe/capturedimage) separately from the marker detector’s contrast gain. Persistent highlights reduce exposure in half-stop steps up to one stop if the board is bright enough. The preview compensates separately. For darker boards a two-square neighbourhood estimates broad reflected light, then a tone curve boosts shadows and compresses highlights. The full-resolution still retains the actual exposure.

The dashboard names squares where at least 35% of the centre reaches luma 247 or higher. These squares cannot support automatic moves. Start detection can tolerate up to two such middle-board squares already expected to be empty. A reflection can hide a piece completely, and very bright materials can trigger the warning. [Fu et al.](https://openaccess.thecvf.com/content/ICCV2023/papers/Fu_Towards_High-Quality_Specular_Highlight_Removal_by_Leveraging_Large-Scale_Synthetic_Data_ICCV_2023_paper.pdf) discuss missing texture under intense reflections. Move the light or slightly adjust the camera angle if a warning persists.

### Low-contrast light assist

During a paired session a sustained low-contrast reading can request a one-second, 20 Hz brightness modulation on an already steady torch. Each high phase asks for 0.5% more than the existing level. The lamp stays on. It stops on unsupported readback, excessive deviation, missed timing, heat or recovery. It requires contrast recovery and a 30-second cooldown before another attempt. The iOS Dim Flashing Lights setting disables modulation. [Flashing light can trigger seizures](https://www.epilepsy.com/what-is-epilepsy/seizure-triggers/photosensitivity). Avoid direct and reflected exposure. The [torch level API](https://developer.apple.com/documentation/avfoundation/avcapturedevice/settorchmodeon(level:)) gives no optical timing measurement. Command counts do not establish optical frequency or focus improvement.

## Detection sounds

The phone plays a short high beep at full app gain when it accepts a corner or confirms a move. A high descending chirp indicates dropped video at most once per clock minute. The allowance resets at the next minute boundary. The log and drop counter still record every drop. A five-note motor-like startup cue plays after all corners are visible and the first mesh correction has been stable for three observations. It suppresses drop chirps during playback. A double rising whoop warns when delivered bitrate falls by more than 40% for a second alongside network delay or a blocked stream. It rearms after recovery and has a 30-second cooldown. Use the iPhone media volume to set loudness. Playback follows the active output route, including headphones.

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
