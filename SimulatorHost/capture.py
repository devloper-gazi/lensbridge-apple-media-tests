"""Deliver compositor screenshots to the current request of the hosted media XCTest."""
import argparse
from pathlib import Path
import signal
import subprocess
import tempfile
import time
from uuid import UUID

BUNDLE = "dev.lensbridge.media.displaytests"
QUEUE = Path("Documents/MediaDisplayCheck")


def request_at(queue):
    request = queue / "request.txt"
    try:
        if not request.is_file() or request.is_symlink():
            return None
        with request.open("rb") as stream:
            raw = stream.read(39)
        token = raw.decode("ascii").strip()
        if len(raw) > 38 or str(UUID(token)) != token.lower():
            return None
        return token
    except (OSError, UnicodeDecodeError, ValueError):
        return None


def container_for(device):
    result = subprocess.run(["xcrun", "simctl", "get_app_container", device, BUNDLE, "data"],
                            capture_output=True, text=True, timeout=10)
    if result.returncode:
        return None
    path = Path(result.stdout.strip())
    return path.resolve(strict=True) if path.is_absolute() and path.is_dir() else None


def deliver(device, container, queue, token, temp):
    if queue.resolve() != container / QUEUE or request_at(queue) != token:
        return False
    result = queue / (token + ".png")
    if result.exists():
        return False
    png = temp / "capture.png"
    png.unlink(missing_ok=True)
    subprocess.run(["xcrun", "simctl", "io", device, "screenshot", "--type=png", str(png)],
                   stdin=subprocess.DEVNULL, capture_output=True, timeout=12, check=True)
    data = png.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError("simctl returned an invalid PNG")
    if request_at(queue) != token or queue.resolve() != container / QUEUE:
        return False
    # The destination lives in the app container, potentially on another volume.
    with tempfile.NamedTemporaryFile(prefix=".capture-", dir=queue, delete=False) as handle:
        pending = Path(handle.name)
        try:
            handle.write(data)
        except BaseException:
            pending.unlink(missing_ok=True)
            raise
    try:
        if request_at(queue) == token:
            pending.replace(result)
            return True
        return False
    finally:
        pending.unlink(missing_ok=True)


def serve(device):
    if str(UUID(device)) != device.lower():
        raise ValueError("Expected the test simulator UDID")
    deadline = time.monotonic() + 20 * 60
    container = None
    served = None
    with tempfile.TemporaryDirectory(prefix="media-display-check-") as directory:
        temp = Path(directory)
        while time.monotonic() < deadline:
            try:
                if container is None or not container.is_dir():
                    container = container_for(device)
                    if container is None:
                        time.sleep(0.4)
                        continue
                queue = container / QUEUE
                token = request_at(queue)
                if token is not None and token != served and deliver(device, container, queue, token, temp):
                    served = token
                    print("Delivered simulator display image.", flush=True)
            except (OSError, subprocess.SubprocessError, ValueError) as error:
                print("Display request failed:", type(error).__name__, flush=True)
                time.sleep(0.3)
            time.sleep(0.08)
    raise SystemExit("Host screenshot service exceeded its test duration")


if __name__ == "__main__":
    def terminate(_signal, _frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, terminate)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("simulator")
    serve(parser.parse_args().simulator)
