import React, { useEffect, useRef, useState } from "react";

export function useGradCam(sid, enabled, frame) {
  const [map, setMap] = useState(null);
  const recent = useRef([]);
  useEffect(() => {
    if (!enabled || frame.paused || frame.gridHeld) {
      recent.current = [];
      setMap(null);
      return;
    }
    if (frame.reviewCrop) {
      recent.current.push({ sid, seq: frame.seq, jpeg: frame.reviewCrop });
    }
    recent.current = recent.current.filter((item) =>
      item.sid === sid && item.seq <= frame.seq && frame.seq - item.seq < 2500
    ).slice(-16);
  }, [sid, enabled, frame]);
  useEffect(() => {
    if (!enabled || !sid) return;
    let closed = false, socket, retry, expiry;
    const connect = () => {
      socket = new WebSocket("ws://127.0.0.1:8788/gradcam/" + encodeURIComponent(sid));
      socket.onmessage = ({ data }) => {
        if (closed) return;
        const result = JSON.parse(data);
        const source = recent.current.find((item) => item.sid === sid && item.seq === result.seq);
        if (!source) return;
        setMap({ ...result, sid, jpeg: source.jpeg });
        clearTimeout(expiry);
        expiry = setTimeout(() => setMap(null), 2500);
      };
      socket.onclose = () => {
        if (closed) return;
        setMap(null);
        retry = setTimeout(connect, 2500);
      };
    };
    connect();
    return () => {
      closed = true;
      clearTimeout(expiry);
      clearTimeout(retry);
      socket.close();
      setMap(null);
    };
  }, [sid, enabled]);
  if (!enabled || !map || map.sid !== sid || frame.paused || frame.gridHeld ||
      frame.seen < 3 || frame.fit?.segments < 55 || frame.fit?.cells < 6 ||
      map.revision !== frame.recognition.revision || frame.seq < map.seq ||
      frame.seq - map.seq > 2500) return null;
  return map;
}

function projection(grid, width, height) {
  const [[x0, y0], [x1, y1], [x2, y2], [x3, y3]] =
    [grid[0][0], grid[0][8], grid[8][8], grid[8][0]].map(
      ([x, y]) => [x * width, y * height],
    );
  const dx = x1 - x2, dy = y1 - y2, ex = x3 - x2, ey = y3 - y2;
  const sx = x0 - x1 + x2 - x3, sy = y0 - y1 + y2 - y3;
  const det = dx * ey - ex * dy;
  if (Math.abs(det) < 1) return null;
  const g = (sx * ey - ex * sy) / det;
  const h = (dx * sy - sx * dy) / det;
  const matrix = [
    (x1 - x0 + g * x1) / 512, (y1 - y0 + g * y1) / 512, 0, g / 512,
    (x3 - x0 + h * x3) / 512, (y3 - y0 + h * y3) / 512, 0, h / 512,
    0, 0, 1, 0, x0, y0, 0, 1,
  ];
  return matrix.every(Number.isFinite) ? "matrix3d(" + matrix.join(",") + ")" : null;
}

export default function GradCam({ frame, map }) {
  const container = useRef(null);
  const [[width, height], resize] = useState([0, 0]);
  useEffect(() => {
    const observer = new ResizeObserver(([entry]) => {
      resize([entry.contentRect.width, entry.contentRect.height]);
    });
    observer.observe(container.current);
    return () => observer.disconnect();
  }, []);
  const [w, h] = frame.resolution;
  const grid = frame.grid;
  const transform = grid?.length === 9 && grid.every((row) => row.length === 9)
    && projection(grid, width / w, height / h);
  return (
    <div className="gradcam" ref={container} aria-hidden="true">
      {transform && <img alt="" style={{ transform }} src={"data:image/png;base64," + map.png} />}
    </div>
  );
}
