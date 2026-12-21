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
  Grid2X2,
  KeyRound,
  LockKeyhole,
  QrCode,
  RefreshCw,
  ScanLine,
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
};
const names = ["a8", "h8", "h1", "a1"];
const cornerNames = ["Top left", "Top right", "Bottom right", "Bottom left"];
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

function Board({ tags = [], library = [], art = false, dimensions }) {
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
            title={
              square +
              found.map((t) => " #" + t.id).join("") +
              (dimensions?.cells?.[i]
                ? " · ≈ " + dimensions.cells[i].join(" × ") + " mm"
                : "")
            }
            className={
              ((rank + i) % 2 ? "dark" : "light") +
              (found.length ? " found" : "") +
              (found.some((t) => t.held || t.heldSquare) ? " held" : "")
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
            <h2>Pair your iPhone</h2>
            <p>
              Scan the code inside ArucoChess. The phone reconnects
              automatically while the previous session is available.
            </p>
            {phase === "pair" ? (
              <img
                key={sid}
                className="qr"
                src={"/pair.svg?sid=" + sid}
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
            <p>
              {phase === "claim"
                ? "Authorising the phone…"
                : phase === "retry"
                  ? "Reconnecting to Supabase…"
                  : phase === "pair"
                    ? "Single-use code · refreshes automatically every two minutes"
                    : "Preparing the next code…"}
            </p>
          </div>
        )}
      </div>
    </section>
  );
}

function Mesh({ frame }) {
  const { grid, fit, gridHeld } = frame;
  if (!grid?.length) return null;
  if (grid[0]?.length !== 9) return null;
  const paths = ["", ""];
  for (let i = 0; i < 144; i++) {
    const vertical = i >= 72,
      line = Math.floor((i % 72) / 8),
      part = i % 8;
    const a = vertical ? grid[part][line] : grid[line][part];
    const b = vertical ? grid[part + 1][line] : grid[line][part + 1];
    const confirmed = !gridHeld && fit?.confidence?.[i] > 0;
    paths[Number(confirmed)] += "M" + a + "L" + b;
  }
  return (
    <g fill="none" strokeWidth="2">
      <path d={paths[0]} stroke="#fff" opacity=".52" strokeDasharray="7 6" />
      <path d={paths[1]} stroke="#adfb87" opacity=".9" />
    </g>
  );
}

function Feed({ frame, image, overlay, setOverlay, report, command, busy }) {
  const { feed } = report;
  const [target, setTarget] = useState(null);
  useEffect(() => {
    if (feed === target || report.error) setTarget(null);
  }, [feed, target, report.error]);
  const blank = feed === "blank" || target === "blank";
  const [w, h] = frame?.resolution || [16, 9];
  const matched = !report.feed || frame?.feed === report.feed;
  const masked = report.feed === "redacted";
  return (
    <section className="card feed">
      <div className="row">
        <h3>
          <Camera /> Camera feed
        </h3>
        <button
          disabled={blank}
          className="text"
          onClick={() => setOverlay(!overlay)}
        >
          <Crosshair />
          {overlay ? "Hide" : "Show"} overlay
        </button>
      </div>
      <fieldset
        className="choice"
        aria-label="Camera feed mode"
        disabled={busy || !!target}
      >
        {Object.entries({
          blank: "Blank",
          redacted: "Tags only",
          mono: "Grayscale",
          colour: "Colour",
        }).map(([id, title]) => (
          <button
            key={id}
            aria-pressed={feed === id}
            onClick={async () => {
              if (feed !== id) {
                setTarget(id);
                if (!(await command({ type: "feed", feed: id })))
                  setTarget(null);
              }
            }}
          >
            {title}
          </button>
        ))}
      </fieldset>
      <small role="status">
        {target && target !== feed
          ? "Waiting for iPhone…"
          : feed === "blank"
            ? "Video off · telemetry continues without camera images."
            : feed === "redacted"
              ? frame?.tags?.some((tag) => !tag.held)
                ? "Only detected tags are visible."
                : "No tags in view · choose Grayscale or Colour to see the whole scene."
              : "The entire camera view is being sent."}
      </small>
      <div
        className={"screen" + (blank ? " blank" : "")}
        style={{ aspectRatio: w / h }}
      >
        {!blank && (
          <>
            {image && matched ? (
              <img alt="iPhone live camera" src={image} />
            ) : (
              <span>{frame ? "Telemetry only" : "Waiting for frames"}</span>
            )}
            {overlay && frame && matched && (
              <svg viewBox={`0 0 ${w} ${h}`}>
                {frame.calibration?.index != null && (
                  <rect
                    x={w * 0.28}
                    y={h * 0.28}
                    width={w * 0.44}
                    height={h * 0.44}
                    fill="none"
                    stroke="white"
                    strokeOpacity=".7"
                    strokeDasharray="12 10"
                    strokeWidth="3"
                  />
                )}
                <Mesh frame={frame} />
                {frame.tags?.map(
                  ({ id, corners, anchor, duplicate, square, held }, i) => {
                    if (held && masked) return null;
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
                          fillOpacity={masked || held ? 0 : 0.15}
                          strokeDasharray={held ? "8 6" : undefined}
                          stroke={masked ? "none" : color}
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
          </>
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

function GuidedCorners({ scan, command, settings }) {
  const active = scan?.index;
  const count = scan?.ids.filter((id) => id != null).length ?? 0;
  return (
    <>
      <div className="row">
        <h3>Calibrate board</h3>
        <span className="badge">{count} / 4 scanned</span>
      </div>
      <p>
        From White’s side, select Top left. Centre one tag at a time and move on
        at each beep.
      </p>
      <div className="corner-grid">
        {[0, 1, 3, 2].map((index) => {
          const id = scan?.ids[index];
          return (
            <button
              type="button"
              key={index}
              aria-pressed={active === index}
              onClick={() => command({ type: "corner", index })}
            >
              <span>
                {cornerNames[index]}
                <small>
                  {names[index]} ·{" "}
                  {id != null
                    ? "#" + id
                    : active === index
                      ? "Scanning"
                      : count
                        ? "Waiting"
                        : "#" + settings.anchors[index]}
                </small>
              </span>
              {id != null ? <Check /> : active === index ? <Crosshair /> : null}
            </button>
          );
        })}
      </div>
      <div className="corner-status" aria-live="polite">
        {active != null && <strong>{cornerNames[active]} · </strong>}
        {scan?.message || "Select a corner to begin"}
      </div>
      {active != null && (
        <>
          <button
            type="button"
            className="primary full"
            disabled={scan.candidate == null}
            onClick={() =>
              command({ type: "done", id: scan.candidate, step: scan.step })
            }
          >
            Done{scan.candidate != null ? " · #" + scan.candidate : ""}{" "}
            <Check />
          </button>
          <div className="row">
            <small>
              {settings.sound === false
                ? "Sound off · auto-advance on"
                : "Auto-advance on"}
            </small>
            <button
              type="button"
              className="text"
              onClick={() => command({ type: "mode", mode: "calibrate" })}
            >
              Cancel
            </button>
          </div>
        </>
      )}
      {scan?.complete && (
        <button
          type="button"
          className="primary full"
          onClick={() => command({ type: "mode", mode: "track" })}
        >
          Live board <ArrowRight />
        </button>
      )}
    </>
  );
}

function DeviceLog({ sid, logs }) {
  const [query, setQuery] = useState("");
  const [data, setData] = useState(null);
  const [paused, setPaused] = useState(false);
  useEffect(() => {
    if (paused) return;
    const controller = new AbortController();
    let timer;
    async function read() {
      try {
        const response = await fetch(
          "/trace?" + new URLSearchParams({ sid, q: query }),
          { signal: controller.signal },
        );
        if (response.ok) setData(await response.json());
      } catch {
        if (!controller.signal.aborted) setData(null);
      } finally {
        if (!controller.signal.aborted) timer = setTimeout(read, 800);
      }
    }
    read();
    return () => {
      controller.abort();
      clearTimeout(timer);
    };
  }, [sid, query, paused]);
  return (
    <section className="card logs">
      <div className="row">
        <h3>
          <Activity />
          Device trace
        </h3>
        <small>
          {data
            ? format(data.used / 1048576, 2) +
              " / " +
              format(data.limit / 1048576, 2) +
              " MiB"
            : "Live"}
        </small>
      </div>
      <div className="row trace-tools">
        <input
          type="search"
          aria-label="Filter device trace"
          placeholder="Filter trace"
          value={query}
          onChange={(e) => {
            setQuery(e.target.value);
            setPaused(false);
          }}
        />
        <button onClick={() => setPaused(!paused)}>
          {paused ? "Resume" : "Pause"}
        </button>
        {data && (
          <a
            href={"/trace?sid=" + encodeURIComponent(sid) + "&download=1"}
            download="device-trace.txt"
          >
            Save
          </a>
        )}
      </div>
      <pre>
        {(data?.lines?.length || query ? data?.lines : logs)?.join("\n") ||
          "No matching events"}
      </pre>
    </section>
  );
}

function Measurements({ current, history, fit, held }) {
  const values = history.slice(-8);
  const last = current ?? values.at(-1);
  const span = (key) => {
    const all = values.map((v) => v[key]);
    return Math.max(...all) - Math.min(...all);
  };
  return (
    <section className="card">
      <div className="row">
        <h3>Board dimensions</h3>
        <small>
          {current ? "Live estimate" : last ? "Last estimate" : "Estimating"}
        </small>
      </div>
      {last ? (
        <div className="measure">
          <strong>
            ≈ {last.width} × {last.height} mm
          </strong>
          <small>
            {last.source}
            {last.pitch ? " · typical square ≈ " + last.pitch + " mm" : ""}
          </small>
          {values.length > 1 && (
            <small>
              Recent spread · {span("width")} mm wide · {span("height")} mm tall
            </small>
          )}
          {last.cells && (
            <small>
              Hover over a square on the live board for its estimated size
            </small>
          )}
        </div>
      ) : null}
      {!current && (
        <small className="mesh-summary">
          Keep all four tags visible and move the phone slightly sideways while
          the board stays still.
        </small>
      )}
      {(held || fit?.segments != null) && (
        <small className="mesh-summary">
          {held
            ? "Holding last boundaries"
            : fit.segments +
              " / 144 edges measured · " +
              fit.cells +
              " complete squares"}
          <br />
          Solid edges are measured. Dashed edges are estimated.
        </small>
      )}
    </section>
  );
}

function Live({ status, frame, image, command, busy }) {
  const { settings, mode, snapshot, pieces: all, logs, error } = status.report;
  const [overlay, setOverlay] = useState(true);
  const [history, setHistory] = useState([]);
  const signature = [status.sid, settings.family, ...settings.anchors].join(
    "/",
  );
  const current = frame?.millimetres;
  useEffect(() => {
    setHistory([]);
  }, [signature]);
  useEffect(() => {
    if (!current) return;
    setHistory((old) => {
      const last = old.at(-1);
      if (
        last?.width === current.width &&
        last.height === current.height &&
        last.source === current.source
      )
        return old;
      return [...old.slice(-7), current];
    });
  }, [signature, current]);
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
            className={mode === key ? "active" : ""}
            onClick={() => {
              if (key !== "calibrate" || mode !== key)
                command({ type: "mode", mode: key });
            }}
          >
            <Icon />
            {title}
          </button>
        ))}
      </nav>
      {error && <div className="notice">{error}</div>}
      <div className="workspace">
        <div>
          <Feed
            {...{ frame, image, overlay, setOverlay, command, busy }}
            report={status.report}
          />
          {mode !== "register" && (
            <Measurements
              current={current}
              history={history}
              fit={frame?.fit}
              held={frame?.gridHeld}
            />
          )}
          <DeviceLog key={status.sid} sid={status.sid} logs={logs} />
        </div>
        <div>
          <fieldset className="card" disabled={busy}>
            {mode === "calibrate" ? (
              <GuidedCorners
                settings={settings}
                frame={frame}
                command={command}
                scan={
                  frame?.calibration &&
                  frame.seq >= (status.report.latest?.seq ?? 0)
                    ? frame.calibration
                    : status.report.calibration
                }
              />
            ) : mode === "register" ? (
              status.report.feed === "blank" ? (
                <p>
                  Choose Tags only, Grayscale or Colour to show the captured
                  marker.
                </p>
              ) : (
                <Register {...{ snapshot, command, settings, library }} />
              )
            ) : (
              <>
                <div className="row">
                  <h3>Board position</h3>
                  <span className="badge">
                    {frame?.gridHeld
                      ? "Holding"
                      : frame?.fit?.moving
                        ? "Updating"
                        : calibrated
                          ? "Tracking"
                          : "Finding board"}
                  </span>
                </div>
                <Board
                  tags={tags}
                  library={library}
                  dimensions={current ?? history.at(-1)}
                />
                {!calibrated && (
                  <p>
                    The phone looks for the board automatically. Keep the four
                    corners in view.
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
