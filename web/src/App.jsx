import React, { useEffect, useRef, useState } from "react";
import {
  Activity,
  ArrowRight,
  Camera,
  Check,
  ChevronRight,
  CircleStop,
  Cloud,
  Copy,
  Crosshair,
  Database,
  Eye,
  Grid2X2,
  KeyRound,
  LockKeyhole,
  QrCode,
  RefreshCw,
  ScanLine,
  Settings2,
  Smartphone,
  Trash2,
  X,
} from "lucide-react";
import "./style.css";

const pieces = {
  K: "King",
  Q: "Queen",
  B: "Bishop",
  N: "Knight",
  R: "Rook",
  P: "Pawn",
};
const glyph = { K: "♚", Q: "♛", R: "♜", B: "♝", N: "♞", P: "♟" };
const modes = {
  track: ["Live board", Grid2X2],
  register: ["Register tag", ScanLine],
  calibrate: ["Calibrate", Crosshair],
  preview: ["Camera only", Eye],
};
const names = ["a8", "h8", "h1", "a1"];
const decoder = new TextDecoder();
const format = (n, digits = 1) =>
  Number.isFinite(n) ? n.toFixed(digits) : "–";
const withUnit = (n, unit) =>
  Number.isFinite(n) ? format(n) + " " + unit : "–";

function Man({ value }) {
  return (
    <span
      className={"man " + value[0]}
      aria-label={(value[0] === "w" ? "White " : "Black ") + pieces[value[1]]}
    >
      {glyph[value[1]]}
    </span>
  );
}

function Board({ tags = [], library = [], art = false }) {
  return (
    <div className={"chess " + (art ? "art" : "")}>
      {Array.from({ length: 64 }, (_, i) => {
        const file = "abcdefgh"[i % 8],
          rank = 8 - Math.floor(i / 8),
          square = file + rank;
        const found = tags.filter((t) => t.square === square);
        const value = library.find((p) => p.id === found[0]?.id)?.piece;
        return (
          <div
            key={i}
            title={square + found.map((t) => " #" + t.id).join("")}
            className={
              ((rank + i) % 2 ? "dark" : "light") +
              (found.length ? " found" : "")
            }
          >
            {i % 8 === 0 && <small>{rank}</small>}
            {rank === 1 && <small>{file}</small>}
            {found.length > 1 ? (
              "!"
            ) : value ? (
              <Man value={value} />
            ) : found.length ? (
              <strong>#{found[0].id}</strong>
            ) : null}
          </div>
        );
      })}
    </div>
  );
}

function Illustration() {
  const example = ["wK", "wN", "bK", "bR", "wP", "bP"].map((piece, id) => ({
    piece,
    id,
  }));
  return (
    <div className="diagram" aria-hidden="true">
      <div className="plane">
        <Board
          art
          library={example}
          tags={["e1", "c3", "f7", "a8", "d4", "e5"].map((square, id) => ({
            square,
            id,
          }))}
        />
        {names.map((name, i) => (
          <div className={"fid f" + i} key={i}>
            <Grid2X2 size={20} />
            <b>{name}</b>
          </div>
        ))}
        <div className="laser" />
      </div>
    </div>
  );
}

async function seal(data) {
  const subtle = crypto.subtle;
  const raw = await (await fetch("/public-key")).arrayBuffer();
  const key = await subtle.importKey(
    "spki",
    raw,
    { name: "RSA-OAEP", hash: "SHA-256" },
    false,
    ["wrapKey"],
  );
  const session = await subtle.generateKey(
    { name: "AES-GCM", length: 256 },
    true,
    ["encrypt"],
  );
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const sealed = await subtle.encrypt(
    { name: "AES-GCM", iv },
    session,
    new TextEncoder().encode(JSON.stringify(data)),
  );
  const wrapped = await subtle.wrapKey("raw", session, key, "RSA-OAEP");
  const encode = (bytes) => btoa(String.fromCharCode(...new Uint8Array(bytes)));
  return { iv: encode(iv), sealed: encode(sealed), wrapped: encode(wrapped) };
}

async function api(action, data = {}) {
  if (action === "configure") data = await seal(data);
  const response = await fetch("/api/" + action, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(data),
  });
  if (!response.ok)
    throw new Error(
      (await response.json().catch(() => ({}))).error ||
        "Could not reach the Mac dashboard",
    );
}

function Setup({ run, status, busy, configuring, cancel }) {
  const [copied, setCopied] = useState(false);
  const { phase, project, sid } = status;
  const editing = !project || configuring;
  const pairing = phase === "pair" || phase === "claim";
  return (
    <section className="setup">
      <aside className="intro">
        <div className="kicker">
          <ScanLine /> BOARD VISION
        </div>
        <h1>
          From physical pieces <br />
          to live positions<span>.</span>
        </h1>
        <p>
          Register tags, align the four corners and watch your board from below.
        </p>
        <Illustration />
        <div className="caption">
          <Smartphone size={16} /> Detection and piece storage stay on your
          iPhone
        </div>
      </aside>
      <div className="formpanel">
        <div className="steps">
          <span className={editing ? "now" : "done"}>01 &nbsp; Connect</span>
          <ChevronRight />
          <span className={!editing ? "now" : ""}>02 &nbsp; Pair</span>
          <ChevronRight />
          <span>03 &nbsp; Track</span>
        </div>
        {editing ? (
          <form
            onSubmit={async (e) => {
              e.preventDefault();
              if (
                await run(
                  "configure",
                  Object.fromEntries(new FormData(e.currentTarget)),
                )
              )
                cancel();
            }}
          >
            <h2>Connect Supabase</h2>
            <p>
              Run the session SQL once in your project’s SQL editor, then enter
              its API keys.
            </p>
            <div className="sql">
              <a href="/migration.sql" target="_blank">
                <Database />
                Session SQL
              </a>
              <button
                type="button"
                className="text"
                onClick={async () => {
                  await navigator.clipboard.writeText(
                    await (await fetch("/migration.sql")).text(),
                  );
                  setCopied(true);
                }}
              >
                {copied ? <Check /> : <Copy />}
                {copied ? "Copied" : "Copy SQL"}
              </button>
            </div>
            <label>
              Project URL
              <input
                required
                name="project"
                autoComplete="off"
                defaultValue={
                  project ? "https://" + project + ".supabase.co" : ""
                }
                placeholder="https://your-project.supabase.co"
              />
            </label>
            <label>
              Publishable or anon key
              <input
                required
                name="anon"
                autoComplete="off"
                placeholder="sb_publishable_…"
              />
            </label>
            <label>
              Secret or service role key
              <input
                required
                type="password"
                autoComplete="new-password"
                name="private"
                placeholder="sb_secret_…"
              />
            </label>
            <p className="caption">
              <LockKeyhole /> Keys are saved in macOS Keychain. Only the public
              key goes to the phone.
            </p>
            {project && phase !== "idle" && (
              <p>Saving ends the current session.</p>
            )}
            <button className="primary full" disabled={busy}>
              Save and continue <ArrowRight />
            </button>
            {project && (
              <button className="text full" type="button" onClick={cancel}>
                Cancel
              </button>
            )}
          </form>
        ) : (
          <div>
            <h2>{pairing ? "Pair your iPhone" : "Start a camera session"}</h2>
            <p>
              {pairing
                ? "Open ArucoChess, scan the code, then confirm the project on your phone."
                : "Generate a single-use code for this Mac. The session ends when the iPhone app leaves the foreground."}
            </p>
            {phase === "pair" ? (
              <img
                className="qr"
                src={"/pair.svg?" + sid}
                alt="Single-use camera pairing code"
              />
            ) : (
              <div className="pairicon">
                <QrCode size={86} />
              </div>
            )}
            <div className="sql">
              <Cloud />
              {project}
            </div>
            {phase === "claim" && <p>Authorising the phone…</p>}
            {phase === "retry" && <p>Reconnecting to Supabase…</p>}
            {phase === "pair" && (
              <p>Code expires in two minutes. Keep it private.</p>
            )}
            <button
              className="primary full"
              disabled={busy}
              onClick={() => run("start")}
            >
              {phase === "idle" ? "Generate pair code" : "New code"}{" "}
              <ArrowRight />
            </button>
            {phase !== "idle" && (
              <button className="text full" onClick={() => run("end")}>
                End session
              </button>
            )}
          </div>
        )}
      </div>
    </section>
  );
}

function Feed({ frame, image, overlay, setOverlay }) {
  const [w, h] = frame?.resolution || [16, 9];
  return (
    <section className="card feed">
      <div className="row">
        <h3>
          <Camera /> Camera feed
        </h3>
        <button className="text" onClick={() => setOverlay(!overlay)}>
          <Crosshair />
          {overlay ? "Hide" : "Show"} overlay
        </button>
      </div>
      <div className="screen" style={{ aspectRatio: w / h }}>
        {image ? (
          <img alt="iPhone live camera" src={image} />
        ) : (
          <span>{frame ? "Telemetry only" : "Waiting for frames"}</span>
        )}
        {overlay && frame && (
          <svg viewBox={`0 0 ${w} ${h}`}>
            {frame.grid?.map((line, i) => (
              <path
                key={i}
                d={`M${line[0]}L${line[1]} M${line[2]}L${line[3]}`}
                stroke="#bdfa78"
                strokeOpacity=".7"
                strokeWidth="2"
              />
            ))}
            {frame.tags?.map(
              ({ id, corners, anchor, duplicate, square }, i) => {
                const color = duplicate
                  ? "#ff7575"
                  : anchor
                    ? "#ffce67"
                    : "#adfb87";
                return (
                  <g key={i}>
                    <polygon
                      points={corners.map((p) => p.join(",")).join(" ")}
                      fill={color}
                      fillOpacity=".15"
                      stroke={color}
                      strokeWidth="4"
                    />
                    <text
                      x={corners[0][0]}
                      y={corners[0][1] - 8}
                      fill={color}
                      fontSize={w / 48}
                      stroke="black"
                      strokeWidth="4"
                      paintOrder="stroke"
                    >
                      #{id} {square}
                    </text>
                  </g>
                );
              },
            )}
          </svg>
        )}
      </div>
      <div className="stats">
        {[
          ["Corners", (frame?.seen ?? "–") + " / 4"],
          ["Tags", frame?.tags?.length ?? "–"],
          ["Detection", withUnit(frame?.detectionMs, "ms")],
          ["Exposure", withUnit(frame?.exposureMs, "ms")],
        ].map(([k, v]) => (
          <div key={k}>
            <small>{k}</small>
            <b>{v}</b>
          </div>
        ))}
      </div>
    </section>
  );
}

function Register({ snapshot, command, settings, library }) {
  const [piece, setPiece] = useState("wP");
  if (!snapshot)
    return (
      <div className="empty">
        <ScanLine size={60} />
        <h3>Hold up one tag</h3>
        <p>
          Keep a single non-corner marker in view for {settings.stableFrames}{" "}
          frames. The phone captures it automatically.
        </p>
      </div>
    );
  const { id, image, bytes, nonce } = snapshot;
  return (
    <>
      <div className="row">
        <h3>Tag #{id}</h3>
        <button
          className="text"
          onClick={() => command({ type: "mode", mode: "register" })}
        >
          <RefreshCw />
          Retake
        </button>
      </div>
      <div className="capture">
        <img src={"data:image/png;base64," + image} alt="Rectified marker" />
        <div>
          <small>
            DICT_{settings.family}X{settings.family}_100
          </small>
          <h3>
            {bytes
              .map((n) => n.toString(16).padStart(2, "0"))
              .join(" ")
              .toUpperCase()}
          </h3>
          <code>{bytes.join(" · ")}</code>
        </div>
      </div>
      <div className="picker">
        {["w", "b"].flatMap((color) =>
          Object.keys(pieces).map((key) => (
            <button
              key={color + key}
              className={piece === color + key ? "selected" : ""}
              onClick={() => setPiece(color + key)}
            >
              <Man value={color + key} />
            </button>
          )),
        )}
      </div>
      <button
        className="primary full"
        onClick={() =>
          command({ type: "assign", id, family: settings.family, nonce, piece })
        }
      >
        {library.some((p) => p.id === id) ? "Replace with" : "Save"}{" "}
        {piece[0] === "w" ? "white" : "black"} {pieces[piece[1]].toLowerCase()}{" "}
        on iPhone
      </button>
    </>
  );
}

function Controls({ settings, command, calibration = false }) {
  const [draft, set] = useState(settings);
  const number = (field, label, min, max, step = 1) => (
    <label>
      {label}
      <input
        required
        type="number"
        value={draft[field]}
        min={min}
        max={max}
        step={step}
        onChange={(e) => set({ ...draft, [field]: e.target.value })}
      />
    </label>
  );
  const toggle = (field, label) => (
    <label className="check">
      <input
        type="checkbox"
        checked={draft[field]}
        onChange={(e) => set({ ...draft, [field]: e.target.checked })}
      />
      {label}
    </label>
  );
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        const values = Object.fromEntries(
          Object.entries(draft).map(([k, v]) => [
            k,
            typeof v === "string" ? Number(v) : v,
          ]),
        );
        command({
          type: "configure",
          settings: { ...values, anchors: draft.anchors.map(Number) },
        });
      }}
    >
      {calibration ? (
        <>
          <h3>Board geometry</h3>
          <p>
            Enter IDs clockwise from White’s top left. Use the actual squares
            even when the camera is underneath.
          </p>
          <div className="fields">
            {names.map((name, i) => (
              <label key={name}>
                {name} corner
                <input
                  required
                  type="number"
                  min="0"
                  max="99"
                  value={draft.anchors[i]}
                  onChange={(e) =>
                    set({
                      ...draft,
                      anchors: draft.anchors.map((v, j) =>
                        i === j ? e.target.value : v,
                      ),
                    })
                  }
                />
              </label>
            ))}
            {number("squareMM", "Square (mm)", 10, 150, 0.1)}
            {number(
              "offsetMM",
              "Offset (mm)",
              -draft.squareMM / 2,
              2 * draft.squareMM,
              0.1,
            )}
          </div>
          <p>
            Offset is the marker centre’s distance from each adjacent edge.
            Positive is outside. Use zero for exact corners.
          </p>
        </>
      ) : (
        <>
          <h3>Detector and stream</h3>
          <div className="fields">
            <label>
              Dictionary
              <select
                value={draft.family}
                onChange={(e) =>
                  set({ ...draft, family: Number(e.target.value) })
                }
              >
                {[4, 5, 6].map((n) => (
                  <option key={n} value={n}>
                    {n}×{n} · 100
                  </option>
                ))}
              </select>
            </label>
            {number("minPixels", "Min tag (px)", 8, 200)}
            {number("stableFrames", "Stable frames", 1, 15)}
            {number("fps", "Target FPS", 1, 30)}
            {number("width", "Width (px)", 320, 1920)}
            {number("mbps", "Target Mbps", 0.5, 100, 0.5)}
            {number("quality", "Max quality (%)", 15, 95)}
            {toggle("refine", "Refine corners")}
            {toggle("video", "Stream video")}
            {toggle("sound", "Detection sounds")}
          </div>
        </>
      )}
      <button className="primary full">
        Apply on iPhone <Check />
      </button>
    </form>
  );
}

function Live({ status, frame, image, command, busy }) {
  const { settings, mode, snapshot, pieces: all, logs, error } = status.report;
  const [panel, setPanel] = useState(null);
  const [overlay, setOverlay] = useState(true);
  const library = all.filter((p) => p.family === settings.family);
  const tags = frame?.tags || [];
  const calibrated = !!frame?.grid?.length;
  return (
    <>
      <nav>
        {Object.entries(modes).map(([key, [title, Icon]]) => (
          <button
            key={key}
            disabled={busy}
            className={mode === key && !panel ? "active" : ""}
            onClick={() => {
              setPanel(null);
              command({ type: "mode", mode: key });
            }}
          >
            <Icon />
            {title}
          </button>
        ))}
        <button
          className={panel === "stream" ? "active" : ""}
          onClick={() => setPanel(panel === "stream" ? null : "stream")}
        >
          <Settings2 />
          Settings
        </button>
        <button
          className={panel === "data" ? "active" : ""}
          onClick={() => setPanel(panel === "data" ? null : "data")}
        >
          <Activity />
          Telemetry
        </button>
      </nav>
      {error && <div className="notice">{error}</div>}
      <div className="workspace">
        <div>
          <Feed {...{ frame, image, overlay, setOverlay }} />
          <section className="card logs">
            <h3>
              <Activity />
              Device log
            </h3>
            <pre>{logs?.join("\n")}</pre>
          </section>
        </div>
        <div>
          <fieldset className="card" disabled={busy}>
            {panel === "data" ? (
              <>
                <h3>Frame telemetry</h3>
                <pre>{JSON.stringify(frame, null, 2)}</pre>
              </>
            ) : panel === "stream" || mode === "calibrate" ? (
              <Controls
                key={panel + JSON.stringify(settings)}
                settings={settings}
                command={command}
                calibration={!panel}
              />
            ) : mode === "register" ? (
              <Register {...{ snapshot, command, settings, library }} />
            ) : (
              <>
                <div className="row">
                  <h3>Board position</h3>
                  <span className="badge">
                    {calibrated
                      ? "Aligned"
                      : mode === "preview"
                        ? "Paused"
                        : "Unaligned"}
                  </span>
                </div>
                <Board tags={tags} library={library} />
                {!calibrated && (
                  <p>
                    {mode === "preview"
                      ? "Detection is paused. Select Live board to resume."
                      : "Show all four unique corners to map pieces."}
                  </p>
                )}
              </>
            )}
          </fieldset>
          <section className="card">
            <div className="row">
              <h3>Piece library</h3>
              <small>{library.length} saved</small>
            </div>
            {!library.length && (
              <p>Register a tag to add a piece to the phone.</p>
            )}
            {library.map(({ id, piece, family }) => (
              <div className="entry" key={id}>
                <Man value={piece} />
                {pieces[piece[1]]} <code>#{id}</code>
                <b>{tags.find((t) => t.id === id)?.square || "–"}</b>
                <button
                  aria-label={"Remove tag " + id}
                  className="text"
                  disabled={busy}
                  onClick={() =>
                    confirm("Remove tag #" + id + " from the iPhone?") &&
                    command({ type: "remove", id, family })
                  }
                >
                  <Trash2 />
                </button>
              </div>
            ))}
          </section>
        </div>
      </div>
    </>
  );
}

export default function App() {
  const [status, setStatus] = useState({ phase: "loading" });
  const [configuring, setConfiguring] = useState(false);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [frame, setFrame] = useState(null);
  const [image, setImage] = useState(null);
  const last = useRef(0);
  const observed = useRef(-1);
  useEffect(() => {
    let socket,
      retry,
      dead = false,
      url,
      sid;
    const clear = () => {
      if (url) URL.revokeObjectURL(url);
      url = null;
      setImage(null);
      setFrame(null);
      last.current = 0;
    };
    const connect = () => {
      socket = new WebSocket("ws://" + location.host + "/live");
      socket.binaryType = "arraybuffer";
      socket.onclose = () => {
        if (!dead) {
          clear();
          setStatus({ phase: "offline" });
          retry = setTimeout(connect, 1800);
        }
      };
      socket.onmessage = ({ data }) => {
        if (typeof data === "string") {
          const next = JSON.parse(data);
          if (sid !== next.sid || next.phase !== "live") {
            clear();
            observed.current = -1;
          }
          const latest = next.report?.latest;
          if (latest?.seq > observed.current) {
            observed.current = latest.seq;
            if (Date.now() - last.current > 1800) {
              setFrame(latest);
              setImage(null);
              last.current = Date.now();
            }
          }
          sid = next.sid;
          setStatus(next);
          return;
        }
        const bytes = new Uint8Array(data),
          split = bytes.indexOf(10);
        const meta = JSON.parse(decoder.decode(bytes.subarray(0, split)));
        last.current = Date.now();
        setFrame(meta);
        if (url) URL.revokeObjectURL(url);
        url =
          bytes.length > split + 1
            ? URL.createObjectURL(
                new Blob([bytes.subarray(split + 1)], { type: "image/jpeg" }),
              )
            : null;
        setImage(url);
      };
    };
    connect();
    const timer = setInterval(() => {
      if (last.current && Date.now() - last.current > 2500) clear();
    }, 500);
    return () => {
      dead = true;
      clearTimeout(retry);
      clearInterval(timer);
      socket.close();
      clear();
    };
  }, []);
  async function run(action, data) {
    setError("");
    setBusy(true);
    try {
      await api(action, data);
      return true;
    } catch (e) {
      setError(e.message);
      return false;
    } finally {
      setBusy(false);
    }
  }
  const live = status.phase === "live";
  return (
    <>
      <header>
        <div className="bar">
          <div className="logo">
            <span>♞</span>Aruco Chess
          </div>
          <div className={"signal " + (live ? "online" : "")}>
            <i />
            {status.pending
              ? "Applying…"
              : live
                ? "Session live"
                : status.phase === "pair"
                  ? "Pairing"
                  : status.project
                    ? "Standby"
                    : "Disconnected"}
          </div>
          {status.project && (
            <button onClick={() => setConfiguring(!configuring)}>
              <KeyRound />
              Supabase
            </button>
          )}
          {live && (
            <button onClick={() => run("end")}>
              <CircleStop />
              End session
            </button>
          )}
        </div>
      </header>
      <main>
        {error && (
          <div className="notice row">
            {error}
            <button className="text" onClick={() => setError("")}>
              <X />
            </button>
          </div>
        )}
        {["offline", "loading"].includes(status.phase) ? (
          <p>Connecting to the Mac…</p>
        ) : live && !configuring ? (
          <Live
            {...{ status, frame, image }}
            busy={busy || status.pending}
            command={(data) => run("command", data)}
          />
        ) : (
          <Setup
            {...{ run, status, busy, configuring }}
            cancel={() => setConfiguring(false)}
          />
        )}
      </main>
    </>
  );
}
