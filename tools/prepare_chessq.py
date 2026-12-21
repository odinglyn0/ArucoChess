import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile

root = Path(__file__).resolve().parents[1]
release = "cq-vit-s-644-v6-seed1-coreml-fp16-r1"
revision = "c1282a7ccef046aa82b7d44a26cb8e29d991e4c1"
digest = "e8ea35de2ab3c381ecec8f024a344dcb4bbedd110df782fe1c6d50cbaa2bd2e2"
url = f"https://huggingface.co/joelseytre/chessq-lite/resolve/{revision}/{release}.mlpackage.zip"
cache = root / ".build" / "chessq"
cache.mkdir(parents=True, exist_ok=True)
archive = cache / "pieces.zip"
target = root / "Models" / "ChessQ.mlpackage"


def verified(path):
    return path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == digest


with tempfile.TemporaryDirectory(dir=cache) as tmp:
    if not verified(archive):
        incoming = Path(tmp) / "download.zip"
        subprocess.run(["curl", "-fsSL", "--retry", "3", url, "-o", str(incoming)], check=True)
        if not verified(incoming):
            raise SystemExit("ChessQ download failed integrity verification")
        incoming.replace(archive)
    with zipfile.ZipFile(archive) as package:
        package.extractall(tmp)
    target.parent.mkdir(exist_ok=True)
    if target.exists():
        shutil.rmtree(target)
    (Path(tmp) / f"{release}.mlpackage").replace(target)
