import { Matrix4, Quaternion, Vector3 } from "three";

const vec = (...args) => new Vector3(...args);
const up = vec(0, 1, 0);
const forward = vec(0, 0, -1);

function attitude(pose) {
  const basis = new Matrix4().lookAt(
    vec(),
    vec(...pose.forward),
    vec(...pose.up),
  );
  return new Quaternion().setFromRotationMatrix(basis);
}

function relative(origin, facing, eye, orientation, pitch, label) {
  const axes = orientation.clone().multiply(facing.clone().invert());
  return {
    label,
    project(position, rotation) {
      return {
        label,
        eye: position
          .clone()
          .sub(origin)
          .applyQuaternion(axes)
          .divideScalar(pitch)
          .add(eye)
          .toArray(),
        orientation: axes.clone().multiply(rotation),
      };
    },
  };
}

function horizontal(frame, anchors, facing) {
  const [fx, fy, cx, cy] = frame.intrinsics;
  const [w, h] = frame.resolution;
  const points = [];
  for (const id of anchors) {
    const tag = frame.tags?.find((t) => t.id === id && !t.held && !t.duplicate);
    if (!tag?.focus) return;
    const ray = vec(
      (tag.focus[0] * w - cx) / fx,
      (cy - tag.focus[1] * h) / fy,
      -1,
    ).applyQuaternion(facing);
    if (ray.y >= -0.06) return;
    points.push(ray.multiplyScalar(-1 / ray.y));
  }
  const [a, b, c, d] = points;
  const x = b.clone().sub(a).add(c).sub(d);
  const z = d.clone().sub(a).add(c).sub(b);
  const side = (x.length() + z.length()) / 4;
  if (side < 0.05 || x.clone().cross(up).dot(z) < side * side) return;
  x.normalize().add(up.clone().cross(z.normalize())).normalize();
  const axes = new Matrix4().makeBasis(x, up, x.clone().cross(up));
  const worldToBoard = new Quaternion().setFromRotationMatrix(axes).invert();
  const eye = a
    .clone()
    .add(b)
    .add(c)
    .add(d)
    .multiplyScalar(-2 / side)
    .applyQuaternion(worldToBoard);
  return { eye, orientation: worldToBoard.multiply(facing) };
}

export function cameraTracker() {
  let anchor, lastTime, lastLock, identity;
  return (frame, anchors) => {
    if (!frame?.pose || !frame.intrinsics || !frame.resolution) return null;
    const signature = anchors.join("/");
    const now = frame.uptime;
    if (
      identity !== signature ||
      now < lastTime ||
      now - lastTime > 2 ||
      frame.tracking !== "normal"
    ) {
      anchor = null;
    }
    identity = signature;
    lastTime = now;
    const world = new Matrix4().fromArray(frame.pose);
    const origin = vec().setFromMatrixPosition(world);
    const facing = new Quaternion().setFromRotationMatrix(world).normalize();
    const [fx, fy] = frame.intrinsics;
    const [w, h] = frame.resolution;
    const aspect = { width: w / fx, height: h / fy };
    const measured = frame.fit?.scene;
    const observed = measured
      ? { eye: vec(...measured.eye), orientation: attitude(measured) }
      : horizontal(frame, anchors, facing);
    const mm = frame.millimetres?.pitch;
    const pitch = mm > 5 && mm < 200 ? mm / 1000 : 0.05;
    if (observed) {
      const { eye, orientation } = observed;
      lastLock = now;
      anchor = relative(
        origin,
        facing,
        eye,
        orientation,
        pitch,
        "ARKit · estimated",
      );
      return {
        ...aspect,
        eye: eye.toArray(),
        orientation,
        label: measured
          ? measured.error.toFixed(1) + " px RMS"
          : "estimated · level plane",
      };
    }
    if (frame.tracking !== "normal") return null;
    if (
      !anchor ||
      (anchor.label !== "relative · no board lock" && now - lastLock > 8)
    ) {
      const direction = forward.clone().applyQuaternion(facing);
      const yaw = Math.atan2(direction.x, -direction.z);
      const orientation = new Quaternion()
        .setFromAxisAngle(up, yaw)
        .multiply(facing);
      const eye = forward
        .clone()
        .applyQuaternion(orientation)
        .multiplyScalar(-10);
      eye.y = Math.max(3, eye.y);
      anchor = relative(
        origin,
        facing,
        eye,
        orientation,
        pitch,
        "relative · no board lock",
      );
    }
    return { ...aspect, ...anchor.project(origin, facing) };
  };
}
