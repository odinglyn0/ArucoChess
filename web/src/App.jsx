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
  List,
  LockKeyhole,
  QrCode,
  RefreshCw,
  Trash2,
  ScanLine,
  Smartphone,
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
  assigned: ["Assigned pieces", List],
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

function Board({ recognition, art = false, dimensions }) {
  return (
    <div className={"chess " + (art ? "art" : "")}>
      {Array.from({ length: 64 }, (_, i) => {
        const file = "abcdefgh"[i % 8],
          rank = 8 - Math.floor(i / 8),
          square = file + rank;
        const value = recognition?.squares?.[i];
        const id = recognition?.ids?.[i];
        const held = recognition?.held?.includes?.(i);
        const piece = value && value !== "." && value !== "?" ? value : null;
        const label = piece
          ? (piece[0] === "w" ? "White " : "Black ") + pieces[piece[1]]
          : value === "?"
            ? "Uncertain"
            : value === "."
              ? "Empty"
              : "Waiting";
        const title = [
          square,
          label,
          id >= 0 ? "#" + id : null,
          held ? "Last seen" : null,
          dimensions?.cells?.[i]
            ? "≈ " + dimensions.cells[i].join(" × ") + " mm"
            : null,
        ]
          .filter(Boolean)
          .join(" · ");
        return (
          <div
            key={i}
            title={title}
            aria-label={title}
            className={
              ((rank + i) % 2 ? "dark" : "light") + (held ? " held" : "")
            }
          >
            {i % 8 === 0 && <small>{rank}</small>}
            {rank === 1 && <small className="file">{file.toUpperCase()}</small>}
            {piece ? (
              <Man value={piece} />
            ) : value === "?" ? (
              <span className="unknown">?</span>
            ) : null}
            {!art && <span className="mini-square">{square}</span>}
          </div>
        );
      })}
    </div>
  );
}

function Illustration() {
  const example = Array(64).fill(".");
  for (const [i, v] of [
    [60, "wK"],
    [42, "wN"],
    [13, "bK"],
    [0, "bR"],
    [35, "wP"],
    [28, "bP"],
  ])
    example[i] = v;
  return (
    <div className="diagram" aria-hidden="true">
      <div className="plane">
        <Board art recognition={{ squares: example }} />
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
          Point the iPhone at your chessboard. Each piece carries a unique ArUco
          tag centred on top. Four corner tags locate the board.
        </p>
        <Illustration />
        <div className="caption">
          <Smartphone size={16} /> Tag detection and mapping run on your iPhone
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

function centreOf(a, b, c, d) {
  const ux = c[0] - a[0],
    uy = c[1] - a[1],
    vx = d[0] - b[0],
    vy = d[1] - b[1];
  const det = ux * vy - uy * vx;
  const t =
    Math.abs(det) < 0.001
      ? 0.5
      : ((b[0] - a[0]) * vy - (b[1] - a[1]) * vx) / det;
  return [a[0] + t * ux, a[1] + t * uy];
}

function Coordinates({ grid, w, h }) {
  if (grid?.length !== 9 || !grid.every((row) => row.length === 9)) return null;
  const labels = [];
  function label(name, x, y, font, axis) {
    const bw = font * (axis ? 1.32 : 1.55),
      bh = font * 1.14;
    labels.push(
      <g key={name} transform={"translate(" + x + " " + y + ")"}>
        <rect
          x={-bw / 2}
          y={-bh / 2}
          width={bw}
          height={bh}
          rx={font * 0.2}
          fill="#07100d"
          fillOpacity={axis ? 0.84 : 0.46}
        />
        <text
          y={font * 0.035}
          fill={axis ? "#cbff9a" : "white"}
          fontSize={font}
          fontWeight={axis ? 700 : 500}
        >
          {name}
        </text>
      </g>,
    );
  }
  function axis(name, a, b, centre) {
    const font = Math.min(w / 55, Math.hypot(a[0] - b[0], a[1] - b[1]) * 0.37);
    const x = (a[0] + b[0]) / 2,
      y = (a[1] + b[1]) / 2;
    const dx = x - centre[0],
      dy = y - centre[1],
      factor = (font * 0.94) / Math.max(1, Math.hypot(dx, dy));
    const fits =
      x + factor * dx > font &&
      x + factor * dx < w - font &&
      y + factor * dy > font &&
      y + factor * dy < h - font;
    label(
      name,
      x + (fits ? 1 : -1) * factor * dx,
      y + (fits ? 1 : -1) * factor * dy,
      font,
      true,
    );
  }
  for (let r = 0; r < 8; ++r)
    for (let f = 0; f < 8; ++f) {
      const a = grid[r][f],
        b = grid[r][f + 1],
        c = grid[r + 1][f + 1],
        d = grid[r + 1][f];
      const centre = centreOf(a, b, c, d);
      const size = Math.min(
        Math.hypot(a[0] - b[0], a[1] - b[1]),
        Math.hypot(a[0] - d[0], a[1] - d[1]),
      );
      label(
        "abcdefgh"[f] + (8 - r),
        centre[0],
        centre[1],
        Math.min(w / 88, size * 0.25),
        false,
      );
      if (r === 7) axis("ABCDEFGH"[f], d, c, centre);
      if (f === 0) axis(String(8 - r), a, d, centre);
    }
  return (
    <g
      fontFamily="ui-monospace, monospace"
      textAnchor="middle"
      dominantBaseline="central"
      pointerEvents="none"
    >
      {labels}
    </g>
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

function TagTrails({ frame, w, h }) {
  const prior = useRef(null);
  const [lines, setLines] = useState([]);
  useEffect(() => {
    const time = frame.uptime;
    const last = prior.current;
    if (!Number.isFinite(time) || time === last?.time) return;
    const points = new Map();
    const additions = [];
    const continuous = last && time > last.time && time - last.time < 0.26;
    for (const tag of frame.tags ?? []) {
      if (tag.anchor || tag.held || tag.duplicate || !tag.focus) continue;
      const x = tag.focus[0] * w;
      const y = tag.focus[1] * h;
      points.set(tag.id, [x, y]);
      const old = continuous && last.points.get(tag.id);
      if (!old || Math.hypot(x - old[0], y - old[1]) < 1.5) continue;
      additions.push({
        key: tag.id + "-" + time,
        time,
        d: "M" + old + "L" + x + "," + y,
      });
    }
    prior.current = { time, points };
    setLines((previous) =>
      previous
        .filter((line) => time >= line.time && time - line.time < 1)
        .concat(additions),
    );
  }, [frame, w, h]);
  return (
    <g pointerEvents="none" stroke="#adfb87" strokeWidth="4" strokeLinecap="round">
      {lines.map(({ key, d }) => (
        <path key={key} d={d} className="tag-trail" />
      ))}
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
                ? "Only freshly detected markers are visible."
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
                <TagTrails frame={frame} w={w} h={h} />
                {frame.tags?.map(
                  ({ id, corners, anchor, duplicate, held }, i) => {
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
                          #{id}
                        </text>
                      </g>
                    );
                  },
                )}
                <Coordinates grid={frame.grid} w={w} h={h} />
              </svg>
            )}
          </>
        )}
      </div>
      <div className="stats">
        {[
          ["Corners", (frame?.seen ?? "–") + " / 4"],
          [
            "Angle",
            frame?.fit?.angle != null ? Math.round(frame.fit.angle) + "°" : "–",
          ],
          ["Board", withUnit(frame?.detectionMs, "ms")],
          [
            "Top tags",
            frame?.tags?.filter((t) => !t.anchor && !t.held).length ?? "–",
          ],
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

function AssignedPieces({
  library,
  tags,
  recognition,
  settings,
  busy,
  command,
}) {
  const visible = library.filter(({ id }) =>
    tags.some((t) => t.id === id && !t.held && !t.duplicate),
  ).length;
  return (
    <section className="card assignments">
      <div className="row">
        <div>
          <h3>Assigned pieces</h3>
          <small>
            {library.length} saved on iPhone · {visible} visible ·{" "}
            {settings.family}×{settings.family} dictionary
          </small>
        </div>
        <button
          className="primary"
          disabled={busy}
          onClick={() => command({ type: "mode", mode: "register" })}
        >
          <ScanLine /> Register tag
        </button>
      </div>
      {library.length ? (
        <div className="table-scroll">
          <table>
            <thead>
              <tr>
                <th>Tag</th>
                <th>Piece</th>
                <th>Square</th>
                <th>Read</th>
                <th>Tag height</th>
                <th aria-label="Actions" />
              </tr>
            </thead>
            <tbody>
              {[...library]
                .sort((a, b) => a.id - b.id)
                .map(({ id, piece, family, height }) => {
                  const tag = tags.find((t) => t.id === id && !t.anchor);
                  const index = recognition?.ids.indexOf(id) ?? -1;
                  const cell =
                    index < 0
                      ? "–"
                      : "abcdefgh"[index % 8] + (8 - Math.floor(index / 8));
                  const held = tag?.held || recognition?.held?.includes(index);
                  const label =
                    (piece[0] === "w" ? "White " : "Black ") +
                    pieces[piece[1]].toLowerCase();
                  return (
                    <tr key={id}>
                      <td>
                        <code>#{id}</code>
                      </td>
                      <td>
                        <div className="piece-name">
                          <Man value={piece} />
                          {label}
                        </div>
                      </td>
                      <td>
                        <b>{cell}</b>
                      </td>
                      <td>
                        {tag?.duplicate
                          ? "Duplicate ID"
                          : held
                            ? "Held"
                            : tag
                              ? tag.pixels + " px"
                              : "Out of view"}
                      </td>
                      <td>{height ? "Calibrated" : "Needs sweep"}</td>
                      <td>
                        <button
                          className="text"
                          aria-label={"Remove tag " + id}
                          disabled={busy}
                          onClick={() =>
                            confirm(
                              "Remove tag #" + id + " from the iPhone?",
                            ) && command({ type: "remove", id, family })
                          }
                        >
                          <Trash2 />
                        </button>
                      </td>
                    </tr>
                  );
                })}
            </tbody>
          </table>
        </div>
      ) : (
        <p>No pieces assigned yet. Register one unique tag per piece.</p>
      )}
      <p>
        Mount each tag flat and centred on top of its piece. Keep the pieces
        still and move the iPhone sideways with the board in view. The phone
        saves each height automatically.
      </p>
    </section>
  );
}

function Register({ snapshot, command, settings, library }) {
  const [piece, setPiece] = useState("wP");
  if (!snapshot)
    return (
      <div className="empty">
        <ScanLine size={60} />
        <h3>Show one top tag</h3>
        <p>
          Hold one piece close to the camera with its marker facing up. The
          iPhone captures the tag automatically.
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
  const {
    settings,
    mode,
    logs,
    error,
    snapshot,
    pieces: all = [],
  } = status.report;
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
  const tags = frame?.tags ?? [];
  const library = all.filter((p) => p.family === settings.family);
  const recognition = frame?.recognition?.ids ? frame.recognition : null;
  const registering = mode === "register";
  const [assigned, setAssigned] = useState(registering);
  const page =
    mode === "calibrate"
      ? mode
      : registering || assigned
        ? "assigned"
        : "track";
  const smallest = Math.min(
    ...tags
      .filter((t) => !t.anchor && !t.held && t.pixels > 0)
      .map((t) => t.pixels),
  );
  const calibrated = !!frame?.grid?.length;
  return (
    <>
      <nav>
        {Object.entries(modes).map(([key, [title, Icon]]) => (
          <button
            key={key}
            disabled={busy}
            className={page === key ? "active" : ""}
            aria-pressed={page === key}
            onClick={() => {
              setAssigned(key === "assigned");
              const next = key === "assigned" ? "track" : key;
              if (next !== mode) command({ type: "mode", mode: next });
            }}
          >
            <Icon />
            {title}
          </button>
        ))}
      </nav>
      {error && <div className="notice">{error}</div>}
      {page === "assigned" && !registering ? (
        <AssignedPieces
          {...{ library, tags, recognition, settings, busy, command }}
        />
      ) : (
        <div className="workspace">
          <div>
            <Feed
              {...{ frame, image, overlay, setOverlay, command, busy }}
              report={status.report}
            />
            {!registering && (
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
            <fieldset
              className={mode !== "calibrate" ? "card position" : "card"}
              disabled={busy}
            >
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
              ) : registering ? (
                <>
                  <div className="row">
                    <h3>Register tag</h3>
                    <button
                      className="text"
                      onClick={() => command({ type: "mode", mode: "track" })}
                    >
                      Back to pieces
                    </button>
                  </div>
                  <div className="tag-scan">
                    {status.report.feed === "blank" ? (
                      <p>
                        Select Tags only to capture a marker without showing the
                        room.
                      </p>
                    ) : (
                      <Register {...{ snapshot, command, settings, library }} />
                    )}
                  </div>
                </>
              ) : (
                <>
                  <div className="row">
                    <h3>Board position</h3>
                    <span className="badge">
                      {!calibrated
                        ? "Finding board"
                        : (recognition?.count ?? 0) + " placed"}
                    </span>
                  </div>
                  <Board
                    recognition={recognition}
                    dimensions={current ?? history.at(-1)}
                  />
                  <div className="recognition-state">
                    {!calibrated ? (
                      <span>Keep the board and corner markers in view.</span>
                    ) : (
                      <>
                        {recognition?.learning > 0 && (
                          <span>
                            Keep the pieces still and move the phone sideways to
                            learn {recognition.learning} tag heights.
                          </span>
                        )}
                        {recognition?.unassigned > 0 && (
                          <span>
                            {recognition.unassigned} unassigned · open Assigned
                            pieces
                          </span>
                        )}
                        {recognition?.duplicates > 0 && (
                          <span>
                            Duplicate IDs · give every piece a different tag
                          </span>
                        )}
                        {recognition?.conflicts > 0 && (
                          <span>
                            Multiple tags on one square · check placement
                          </span>
                        )}
                        {recognition?.held?.length > 0 && (
                          <span>{recognition.held.length} last seen</span>
                        )}
                        <small>
                          {Number.isFinite(smallest)
                            ? "Smallest visible tag · " +
                              smallest +
                              " px" +
                              (smallest < 24
                                ? " · move closer for a clearer read"
                                : "")
                            : "Waiting for top tags"}
                        </small>
                      </>
                    )}
                  </div>
                </>
              )}
            </fieldset>
          </div>
        </div>
      )}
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
