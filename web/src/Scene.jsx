import { cameraTracker } from "./cameraPose";
import React, { useEffect, useRef, useState } from "react";
import * as T from "three";
import { OrbitControls } from "three/addons/controls/OrbitControls.js";
import { Box, Maximize, View } from "lucide-react";

const vector = (...xyz) => new T.Vector3(...xyz);
const coat = (color) => new T.MeshStandardMaterial({ color, roughness: 0.39 });
function solid(parent, geometry, material, x = 0, y = 0, z = 0) {
  const mesh = new T.Mesh(geometry, material);
  mesh.position.set(x, y, z);
  mesh.castShadow = mesh.receiveShadow = true;
  parent.add(mesh);
  return mesh;
}
function block(parent, material, w, h, d, x, y, z) {
  return solid(parent, new T.BoxGeometry(w, h, d), material, x, y, z);
}
function chessman(code) {
  const group = new T.Group();
  const type = code[1];
  const material = coat(code[0] === "w" ? 0xfff1d2 : 0x232933);
  const height = { P: 0.5, R: 0.61, B: 0.77, N: 0.44, Q: 0.91, K: 1 }[type];
  const neck = type === "R" ? 0.22 : 0.118;
  const profile = [
    [0, 0],
    [0.35, 0],
    [0.37, 0.045],
    [0.37, 0.085],
    [0.35, 0.105],
    [0.32, 0.11],
    [0.33, 0.15],
    [0.3, 0.19],
    [0.24, 0.22],
    [neck + 0.043, height * 0.62],
    [neck, height - 0.08],
    [0.23, height - 0.045],
    [0.235, height],
    [0.18, height + 0.026],
    [0, height + 0.026],
  ];
  solid(
    group,
    new T.LatheGeometry(
      profile.map(([r, y]) => new T.Vector2(r, y)),
      32,
    ),
    material,
  );
  function sphere(radius, y, scale = 1) {
    solid(
      group,
      new T.SphereGeometry(radius, 24, 16),
      material,
      0,
      y,
      0,
    ).scale.y = scale;
  }
  if (type === "P") {
    sphere(0.205, 0.686);
    group.scale.setScalar(0.85);
  }
  if (type === "K") {
    sphere(0.215, 1.119, 0.75);
    block(group, material, 0.083, 0.32, 0.085, 0, 1.37, 0);
    block(group, material, 0.26, 0.083, 0.085, 0, 1.41, 0);
  }
  if (type === "B") {
    sphere(0.194, 0.996, 1.25);
    sphere(0.065, 1.25);
    group.scale.setScalar(0.94);
  }
  if (type === "N") {
    const shape = new T.Shape();
    const points = [
      [-0.25, 0.44],
      [-0.21, 0.7],
      [-0.12, 0.93],
      [0.08, 1.115],
      [0.1, 1.22],
      [0.19, 1.08],
      [0.37, 0.85],
      [0.32, 0.76],
      [0.09, 0.84],
      [0.2, 0.46],
    ];
    points.forEach(([x, y], i) =>
      i ? shape.lineTo(x, y) : shape.moveTo(x, y),
    );
    shape.closePath();
    solid(
      group,
      new T.ExtrudeGeometry(shape, {
        depth: 0.23,
        bevelSegments: 3,
        bevelSize: 0.034,
        bevelThickness: 0.033,
      }),
      material,
      0,
      0,
      -0.115,
    );
    group.rotation.y = code[0] === "w" ? Math.PI / 2 : -Math.PI / 2;
  }
  if (type === "Q" || type === "R") {
    const queen = type === "Q";
    solid(
      group,
      new T.CylinderGeometry(0.283, 0.205, 0.19, 32),
      material,
      0,
      height + 0.1,
      0,
    );
    const count = queen ? 8 : 6;
    for (let i = 0; i < count; i++) {
      const a = (i * 2 * Math.PI) / count;
      const stone = queen
        ? new T.SphereGeometry(0.062, 12, 8)
        : new T.BoxGeometry(0.14, 0.125, 0.11);
      solid(
        group,
        stone,
        material,
        0.226 * Math.sin(a),
        height + 0.236,
        0.226 * Math.cos(a),
      ).rotation.y = a;
    }
    if (queen) sphere(0.127, 1.16);
  }
  return group;
}

function viewport(host, axes) {
  const renderer = new T.WebGLRenderer({ antialias: true });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
  renderer.shadowMap.enabled = true;
  renderer.shadowMap.type = T.PCFShadowMap;
  host.appendChild(renderer.domElement);
  const scene = new T.Scene();
  scene.background = new T.Color(0x282b30);
  scene.fog = new T.FogExp2(0x282b30, 0.013);
  const view = new T.PerspectiveCamera(42, 1, 0.05, 160);
  const orbit = new OrbitControls(view, renderer.domElement);
  orbit.enableDamping = true;
  orbit.minDistance = 3;
  orbit.maxDistance = 80;
  orbit.maxPolarAngle = Math.PI * 0.494;
  const sun = new T.DirectionalLight(0xffefd9, 2.4);
  sun.position.set(-5, 12, 6);
  sun.castShadow = true;
  Object.assign(sun.shadow.camera, {
    left: -7,
    right: 7,
    top: 7,
    bottom: -7,
    near: 0.1,
    far: 35,
  });
  sun.shadow.mapSize.set(1536, 1536);
  sun.shadow.normalBias = 0.018;
  const rim = new T.DirectionalLight(0xdce9ff, 1.55);
  rim.position.set(3, 5, -8);
  scene.add(sun, rim, new T.HemisphereLight(0xe6f1ff, 0xb8a99d, 1.36));
  const grid = new T.GridHelper(90, 90, 0x535960, 0x383c41);
  grid.position.y = -0.31;
  scene.add(grid);
  const line = (parent, points, color) => {
    const wire = new T.LineSegments(
      new T.BufferGeometry().setFromPoints(points.map((p) => vector(...p))),
      new T.LineBasicMaterial({ color }),
    );
    parent.add(wire);
    return wire;
  };
  line(
    scene,
    [
      [-45, -0.3, 0],
      [45, -0.3, 0],
    ],
    0xa65560,
  );
  line(
    scene,
    [
      [0, -0.3, -45],
      [0, -0.3, 45],
    ],
    0x478369,
  );
  block(scene, coat(0x443832), 8.54, 0.24, 8.54, 0, -0.18, 0);
  block(scene, coat(0xba9564), 8.15, 0.036, 8.15, 0, -0.05, 0);
  const wood = [coat(0xd2c6af), coat(0x58716a)];
  const cells = [],
    men = [],
    models = new Map();
  for (let i = 0; i < 64; i++) {
    const x = i % 8,
      z = Math.floor(i / 8);
    cells.push(
      block(
        scene,
        wood[(x + z) % 2],
        0.994,
        0.055,
        0.994,
        x - 3.5,
        -0.025,
        z - 3.5,
      ),
    );
  }
  const phone = new T.Group();
  const amber = 0xffa442;
  phone.visible = false;
  scene.add(phone);
  const frame = new T.Group();
  phone.add(frame);
  const corners = [
    [-0.5, 0.5, -1],
    [0.5, 0.5, -1],
    [0.5, -0.5, -1],
    [-0.5, -0.5, -1],
  ];
  const edges = corners.flatMap((p, i) => [
    [0, 0, 0],
    p,
    p,
    corners[(i + 1) % 4],
  ]);
  line(
    frame,
    [
      ...edges,
      [-0.16, 0.52, -1],
      [0, 0.7, -1],
      [0, 0.7, -1],
      [0.16, 0.52, -1],
      [0.16, 0.52, -1],
      [-0.16, 0.52, -1],
    ],
    amber,
  );
  const body = block(phone, coat(0x22252c), 0.99, 0.5, 0.085, 0, 0, 0.06);
  const outline = new T.LineSegments(
    new T.EdgesGeometry(body.geometry),
    new T.LineBasicMaterial({ color: amber }),
  );
  body.add(outline);
  const beam = new T.Line(
    new T.BufferGeometry().setFromPoints([vector(), vector(0, 0, -1)]),
    new T.LineDashedMaterial({
      color: amber,
      transparent: true,
      opacity: 0.75,
      dashSize: 0.14,
      gapSize: 0.1,
    }),
  );
  phone.add(beam);
  const target = vector(),
    rotation = new T.Quaternion();
  const flags = Array.from({ length: 8 }, () => {
    const flag = block(scene, coat(0x63dfae), 0.32, 0.028, 0.32, 0, 0, 0);
    flag.visible = false;
    return flag;
  });
  const canvas = axes.getContext("2d");
  const directions = [
    ["X", vector(1, 0, 0), "#ff7180"],
    ["Y", vector(0, 0, -1), "#94ce64"],
    ["Z", vector(0, 1, 0), "#71acff"],
  ];
  function gizmo() {
    const q = view.quaternion.clone().invert();
    canvas.clearRect(0, 0, 160, 160);
    canvas.textAlign = "center";
    canvas.textBaseline = "middle";
    canvas.font = "bold 19px monospace";
    for (const [name, dir, color] of directions) {
      const d = dir.clone().applyQuaternion(q);
      const x = 80 + 55 * d.x,
        y = 80 - 55 * d.y;
      canvas.strokeStyle = canvas.fillStyle = color;
      canvas.lineWidth = 3;
      canvas.beginPath();
      canvas.moveTo(160 - x, 160 - y);
      canvas.lineTo(x, y);
      canvas.stroke();
      canvas.beginPath();
      canvas.arc(x, y, 15, 0, 2 * Math.PI);
      canvas.fill();
      canvas.fillStyle = "#15191e";
      canvas.fillText(name, x, y);
    }
  }
  let touched = false,
    fitted = false,
    dirty = true,
    last = performance.now(),
    seen = 0;
  function fit(top = false) {
    const focus =
      phone.visible && !top ? target.clone().multiplyScalar(0.45) : vector();
    const distance =
      Math.max(16, focus.length() * 3.25 + 10) / Math.min(1, view.aspect);
    view.position
      .copy(focus)
      .addScaledVector(
        top ? vector(0, 1, 0.001) : vector(1, 0.62, 0.76).normalize(),
        top ? 12 : distance,
      );
    orbit.target.copy(focus);
    orbit.update();
    dirty = true;
  }
  orbit.addEventListener("start", () => {
    touched = true;
  });
  orbit.addEventListener("change", () => {
    dirty = true;
  });
  const resize = () => {
    if (!host.clientWidth || !host.clientHeight) return;
    renderer.setSize(host.clientWidth, host.clientHeight);
    view.aspect = host.clientWidth / host.clientHeight;
    view.updateProjectionMatrix();
    if (!touched) fit();
    dirty = true;
  };
  const observer = new ResizeObserver(resize);
  observer.observe(host);
  resize();
  function update(squares, pose, refs) {
    squares?.forEach((value, i) => {
      const code = /^[wb][PRNBQK]$/.test(value) ? value : "";
      if (i >= 64 || men[i]?.name === code) return;
      if (men[i]) scene.remove(men[i]);
      men[i] = null;
      if (!code) return;
      if (!models.has(code)) models.set(code, chessman(code));
      const man = models.get(code).clone();
      man.name = code;
      man.position.copy(cells[i].position);
      man.position.y = 0.004;
      scene.add(man);
      men[i] = man;
    });
    flags.forEach((flag, i) => {
      const point = refs?.[i];
      flag.visible = !!point;
      if (point) {
        flag.position.set(point.x - 4, 0.03, point.y - 4);
        flag.material.color.setHex(point.visible ? 0x70dbba : 0x697074);
      }
    });
    phone.visible = !!pose;
    if (pose) {
      target.fromArray(pose.eye);
      rotation.copy(pose.orientation);
      const depth = Math.max(2.4, Math.min(6, target.length() * 0.28));
      frame.scale.set(pose.width * depth, pose.height * depth, depth);
      const direction = vector(0, 0, -1).applyQuaternion(rotation);
      const length = direction.y < -0.01 ? -target.y / direction.y : 0;
      beam.visible = length > depth && length < 80;
      if (beam.visible) {
        const points = beam.geometry.attributes.position;
        points.setZ(0, -depth);
        points.setZ(1, -length);
        points.needsUpdate = true;
        beam.computeLineDistances();
        beam.frustumCulled = false;
      }
      if (!seen || performance.now() - seen > 450) {
        phone.position.copy(target);
        phone.quaternion.copy(rotation);
      }
      seen = performance.now();
      view.updateMatrixWorld();
      const projected = target.clone().project(view);
      const outside =
        Math.abs(projected.x) > 0.85 ||
        Math.abs(projected.y) > 0.81 ||
        projected.z > 1;
      if ((!fitted || outside) && !touched) {
        fit();
        fitted = true;
      }
    }
    dirty = true;
  }
  renderer.setAnimationLoop((time) => {
    const blend = 1 - Math.exp(-Math.max(0, time - last) / 75);
    last = time;
    orbit.update();
    if (phone.visible && time - seen > 1300) {
      phone.visible = false;
      dirty = true;
    }
    if (
      phone.visible &&
      (phone.position.distanceToSquared(target) > 0.00001 ||
        phone.quaternion.angleTo(rotation) > 0.001)
    ) {
      phone.position.lerp(target, blend);
      phone.quaternion.slerp(rotation, blend);
      dirty = true;
    }
    if (!dirty) return;
    renderer.render(scene, view);
    gizmo();
    dirty = false;
  });
  return {
    update,
    fit,
    dispose() {
      renderer.setAnimationLoop(null);
      observer.disconnect();
      orbit.dispose();
      const resources = new Set();
      for (const object of [scene, ...models.values()])
        object.traverse((node) => {
          if (node.geometry) resources.add(node.geometry);
          if (node.material) resources.add(node.material);
        });
      resources.forEach((asset) => asset.dispose());
      sun.shadow.dispose();
      renderer.dispose();
      renderer.domElement.remove();
    },
  };
}

export default function Scene({ game, frame, anchors }) {
  const host = useRef(),
    axes = useRef(),
    stage = useRef();
  const [unavailable, setUnavailable] = useState(false);
  const [stale, setStale] = useState(false);
  useEffect(() => {
    try {
      stage.current = viewport(host.current, axes.current);
    } catch {
      setUnavailable(true);
    }
    return () => {
      stage.current?.dispose();
      stage.current = null;
    };
  }, []);
  const tracker = useRef(null);
  if (!tracker.current) tracker.current = cameraTracker();
  const [label, setLabel] = useState(null);
  useEffect(() => {
    const pose = tracker.current(frame, anchors);
    setLabel(pose?.label);
    stage.current?.update(game?.squares, pose, frame?.fit?.references);
    setStale(false);
    const timer = setTimeout(() => setStale(true), 1300);
    return () => clearTimeout(timer);
  }, [frame, game, anchors]);
  return (
    <section className="view3d">
      <div className="toolbar">
        <h3>
          <Box />
          Board scene
        </h3>
        <button onClick={() => stage.current?.fit(true)}>
          <View /> Top
        </button>
        <button onClick={() => stage.current?.fit()}>
          <Maximize /> Fit
        </button>
      </div>
      <div className="canvas" ref={host}>
        <div className="scene-hud">
          User Perspective
          <br />
          <span>
            {label && !stale
              ? "iPhone 14 · " + label
              : "Camera · seeking board"}
          </span>
        </div>
        <canvas className="axes" width="160" height="160" ref={axes} />
        {unavailable && <p>Enable WebGL 2 to view the 3D scene</p>}
      </div>
      <div className="view-tips">
        Drag to orbit · Right-drag to pan · Scroll to zoom
      </div>
    </section>
  );
}
