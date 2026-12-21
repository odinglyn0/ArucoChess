import sys
from pathlib import Path

import cv2
import numpy as np
import torch
from torch import nn
from torch.nn import functional as F

torch.manual_seed(710)
cv2.setNumThreads(1)
rng = np.random.default_rng(710)
size = 128
y, x = np.indices((size, size), dtype=np.float32)


def patch():
    r = rng.uniform
    scale = r(23, 40)

    def noise(n):
        grid = rng.normal(size=(n, n)).astype(np.float32)
        return cv2.resize(grid, (size, size), interpolation=cv2.INTER_CUBIC)

    def axis(t, other):
        return (t + r(-0.08, 0.08) * other + r(0, scale) + noise(4) * r(0, 1.7)) / scale

    u, v = axis(x, y), axis(y, x)
    distance = np.stack([abs(u - np.rint(u)), abs(v - np.rint(v))]) * scale
    black = ((np.floor(u) + np.floor(v)) % 2).astype(bool)
    low = r(0.02, 0.47)
    high = r(low + 0.12, 1.0)
    if r() < 0.15:
        high = low
    image = np.where(black, low, high).astype(np.float32)
    image += noise(3) * r(0, 0.12) + noise(16) * r(0, 0.08) * (~black)
    width = r(0.65, 2.4) if high == low or r() < 0.45 else 0
    if width:
        stripe = 0.02 if low > 0.26 else 0.98
        image[distance.min(axis=0) < width] = stripe
    target = np.exp(-0.5 * (distance / 1.08) ** 2)
    if r() < 0.45:
        edge = rng.integers(8, 39)
        if r() < 0.5:
            image[:edge] = r()
            target[:, :edge] = 0
            target[1, edge - 1 : edge + 2] = 0.85
        else:
            image[:, :edge] = r()
            target[:, :, :edge] = 0
            target[0, :, edge - 1 : edge + 2] = 0.85
    for _ in range(rng.integers(0, 6)):
        a, b = rng.integers(0, size - 26, size=2)
        n = int(rng.integers(10, 26))
        if r() < 0.6:
            tag = np.pad(rng.integers(0, 2, (4, 4), dtype=np.uint8), 1)
            image[a : a + n, b : b + n] = (
                cv2.resize(tag, (n, n), interpolation=cv2.INTER_NEAREST) * 0.85 + 0.08
            )
            target[:, a : a + n, b : b + n] = 0
        else:
            disk = (x - b) ** 2 + (y - a) ** 2 < n * n / 4
            image[disk] = r()
            target[:, disk] = 0
    if r() < 0.12:
        image[:] = r() + noise(6) * 0.12
        target[:] = 0
        for _ in range(5):
            cv2.line(
                image,
                tuple(rng.integers(0, size, 2)),
                tuple(rng.integers(0, size, 2)),
                r(),
                int(rng.integers(1, 5)),
            )
    image = cv2.GaussianBlur(image, (7, 7), r(0.35, 1.8)) + noise(size) * r(0, 0.045)
    return np.concatenate([image[None].clip(0, 1), target])


def block(a, b):
    return nn.Sequential(
        nn.Conv2d(a, b, 3, padding=1, bias=False),
        nn.BatchNorm2d(b),
        nn.ReLU(),
        nn.Conv2d(b, b, 3, padding=1, bias=False),
        nn.BatchNorm2d(b),
        nn.ReLU(),
    )


class Boundaries(nn.Module):
    def __init__(self):
        super().__init__()
        self.a = block(1, 16)
        self.b = block(16, 32)
        self.c = block(32, 64)
        self.d = block(64, 96)
        self.e = block(160, 48)
        self.f = block(80, 32)
        self.g = block(48, 16)
        self.head = nn.Conv2d(16, 2, 1)

    def forward(self, image):
        def join(a, b):
            return torch.cat((a, F.interpolate(b, scale_factor=2, mode="nearest")), 1)

        a = self.a(image * 2 - 1)
        b = self.b(F.max_pool2d(a, 2))
        c = self.c(F.max_pool2d(b, 2))
        d = self.d(F.max_pool2d(c, 2))
        e = self.e(join(c, d))
        f = self.f(join(b, e))
        return self.head(self.g(join(a, f)))


def train(model, path):
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    print("training", device)
    model.to(device)
    optimizer = torch.optim.AdamW(model.parameters(), lr=0.002)
    steps = 1600
    scheduler = torch.optim.lr_scheduler.CosineAnnealingLR(
        optimizer, steps, eta_min=0.0001
    )
    for i in range(steps):
        batch = torch.from_numpy(np.stack([patch() for _ in range(8)])).to(device)
        logits = model(batch[:, :1])
        target = batch[:, 1:]
        loss = F.binary_cross_entropy_with_logits(logits, target, weight=1 + 2 * target)
        optimizer.zero_grad()
        loss.backward()
        optimizer.step()
        scheduler.step()
        if i % 100 == 0 or i == steps - 1:
            print(i, loss.item())
            torch.save(model.state_dict(), path)


def export(model, path):
    import coremltools as ct

    model.cpu().load_state_dict(torch.load(path, map_location="cpu", weights_only=True))
    net = nn.Sequential(model, nn.Sigmoid()).eval()
    shape = (1, 1, 288, 288)
    traced = torch.jit.trace(net, torch.zeros(shape), check_trace=False)
    ml = ct.convert(
        traced,
        inputs=[ct.TensorType(name="luma", shape=shape)],
        outputs=[ct.TensorType(name="boundaries")],
        convert_to="neuralnetwork",
    )
    ml.short_description = "Vertical and horizontal chessboard boundary likelihoods"
    ml.save("Camera/BoardEdges.mlmodel")


if __name__ == "__main__":
    path = Path(".build/boundaries.pt")
    model = Boundaries()
    if "--export" not in sys.argv:
        train(model, path)
    export(model, path)
