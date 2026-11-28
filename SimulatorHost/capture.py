"""Capture the held display and independent camera discovery of the hosted media XCTest."""
import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
from uuid import UUID

BUNDLE = "dev.lensbridge.media.displaytests"
CAMERA_CLIENT = "dev.lensbridge.tests.ordinarycamera"
QUEUE = Path("Documents/MediaDisplayCheck")
MAX_PNG_BYTES = 32 * 1024 * 1024
MAX_INVENTORY_BYTES = 64 * 1024
COMMAND_ERRORS = (OSError, subprocess.SubprocessError, ValueError)


@dataclass(frozen=True)
class FirstImage:
    token: str
    digest: str
    end_ns: int


def request_at(queue, marker="request.txt"):
    request = queue / marker
    try:
        if not request.is_file() or request.is_symlink():
            return None
        with request.open("rb") as stream:
            raw = stream.read(39)
        token = raw.decode("ascii").rstrip("\r\n")
        if len(raw) > 38 or str(UUID(token)) != token.lower():
            return None
        return token
    except (OSError, UnicodeDecodeError, ValueError):
        return None


def container_for(device, bundle=BUNDLE):
    result = subprocess.run(["xcrun", "simctl", "get_app_container", device, bundle, "data"],
                            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=6)
    if result.returncode:
        return None
    path = Path(result.stdout.strip())
    return path.resolve(strict=True) if path.is_absolute() and path.is_dir() else None


def current(container, token, confirmed=False):
    queue = container / QUEUE
    return (queue.resolve() == queue and request_at(queue) == token
            and (not confirmed or request_at(queue, "confirm.txt") == token))


def publish(target, data, still_current):
    # Link a finished file on the destination volume. A duplicate cannot replace it.
    pending = None
    try:
        with tempfile.NamedTemporaryFile(prefix=".capture-", dir=target.parent, delete=False) as handle:
            pending = Path(handle.name)
            handle.write(data)
        if not still_current():
            return False
        try:
            os.link(pending, target)
        except FileExistsError:
            return False
        return True
    finally:
        if pending is not None:
            pending.unlink(missing_ok=True)


def capture_png(device, temp):
    png = temp / "capture.png"
    png.unlink(missing_ok=True)
    start_ns = time.monotonic_ns()
    subprocess.run(["xcrun", "simctl", "io", device, "screenshot", "--type=png", str(png)],
                   stdin=subprocess.DEVNULL, capture_output=True, timeout=12, check=True)
    end_ns = time.monotonic_ns()
    with png.open("rb") as stream:
        data = stream.read(MAX_PNG_BYTES + 1)
    if len(data) > MAX_PNG_BYTES or not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError("Invalid simulator screenshot")
    return data, start_ns, end_ns


def deliver(device, container, token, temp):
    target = container / QUEUE / (token + ".png")
    if target.exists() or not current(container, token):
        return None
    data, _, end_ns = capture_png(device, temp)
    if publish(target, data, lambda: current(container, token)):
        return FirstImage(token, hashlib.sha256(data).hexdigest(), end_ns)
    return None


def discover(device, probe, temp):
    # Keep subprocess stdout off the Python heap and read at most one bounded JSON object.
    with tempfile.TemporaryFile(dir=temp) as output:
        start_ns = time.monotonic_ns()
        subprocess.run(["xcrun", "simctl", "spawn", device, str(probe)], stdin=subprocess.DEVNULL,
                       stdout=output, stderr=subprocess.DEVNULL, timeout=8, check=True)
        end_ns = time.monotonic_ns()
        output.seek(0)
        raw = output.read(MAX_INVENTORY_BYTES + 1)
    if len(raw) > MAX_INVENTORY_BYTES:
        raise ValueError("Inventory exceeds size limit")
    inventory = json.loads(raw.decode("utf-8"))
    if not isinstance(inventory, dict):
        raise ValueError("Expected a camera inventory object")
    return inventory, start_ns, end_ns


def confirm(device, container, before, probe, temp):
    token = before.token
    queue = container / QUEUE
    result = queue / (token + ".discovery.json")
    after = queue / (token + ".after.png")

    def held():
        return current(container, token, confirmed=True)

    if not held() or result.exists():
        return False
    stage = "resolve-container"
    own_after = False
    try:
        if container_for(device) != container:
            raise ValueError("Simulator test container changed")
        if not held():
            return False
        stage = "camera-discovery"
        inventory, probe_start, probe_end = discover(device, probe, temp)
        if not held():
            return False
        stage = "second-screenshot"
        data, after_start, _ = capture_png(device, temp)
        if not held():
            return False
        stage = "verify-container"
        if container_for(device) != container:
            raise ValueError("Simulator test container changed")
        report = {
            "requestId": token, "deviceId": device,
            "beforeSHA256": before.digest, "afterSHA256": hashlib.sha256(data).hexdigest(),
            "beforeEndNs": before.end_ns, "probeStartNs": probe_start,
            "probeEndNs": probe_end, "afterStartNs": after_start, "inventory": inventory,
        }
        if request_at(queue, "foreground-client.txt") == token:
            # Both screenshots above belong to the display app. On iPhone an ordinary
            # capture client becomes the foreground app while it queries its own inputs.
            stage = "foreground-camera-client"
            camera_data = container_for(device, CAMERA_CLIENT)
            if camera_data is None:
                raise ValueError("Missing installed camera client")
            client_report = camera_data / "Documents" / "camera-report.json"
            try:
                subprocess.run(["xcrun", "simctl", "launch", "--terminate-running-process", device,
                                CAMERA_CLIENT, "-cameraRequest", token], check=True, timeout=15)
                deadline = time.monotonic() + 25
                while time.monotonic() < deadline:
                    if client_report.is_file() and client_report.stat().st_size <= MAX_INVENTORY_BYTES:
                        record = json.loads(client_report.read_text(encoding="utf-8"))
                        if record.get("request") == token:
                            report["foregroundCameraClient"] = record
                            print("ForegroundCameraClient", json.dumps(record), flush=True)
                            break
                    time.sleep(0.1)
                else:
                    raise ValueError("Camera client did not finish the current request")
            finally:
                subprocess.run(["xcrun", "simctl", "launch", device, BUNDLE], check=True, timeout=15)
        stage = "publish-confirmation"
        report_bytes = json.dumps(report, allow_nan=False, separators=(",", ":")).encode("utf-8")
        if not publish(after, data, held):
            return False
        own_after = True
        if not publish(result, report_bytes, held):
            return False
        own_after = False
        print("Delivered held display and camera discovery.", flush=True)
        return True
    except COMMAND_ERRORS as error:
        reason = type(error).__name__
        if isinstance(error, subprocess.CalledProcessError):
            reason += " exit=" + str(error.returncode)
        detail = stage + " " + reason
        if held():
            publish(queue / (token + ".discovery-error.txt"), detail.encode("ascii"), held)
        print("Display confirmation failed:", detail, flush=True)
        return False
    finally:
        if own_after and queue.resolve() == queue:
            after.unlink(missing_ok=True)


class Requests:
    def __init__(self):
        self.active = None
        self.before = None
        self.served = set()
        self.attempted = False

    def poll(self, device, container, probe, temp):
        token = request_at(container / QUEUE)
        if token != self.active:
            self.active = token
            self.before = None
            self.attempted = False
        if token is None:
            return
        if self.before is None and token not in self.served:
            self.before = deliver(device, container, token, temp)
            if self.before is not None:
                self.served.add(token)
                print("Delivered simulator display image.", flush=True)
        if self.before and not self.attempted and current(container, token, confirmed=True):
            self.attempted = True
            confirm(device, container, self.before, probe, temp)


def serve(device, probe):
    if str(UUID(device)) != device.lower():
        raise ValueError("Expected the test simulator UDID")
    probe = probe.resolve(strict=True)
    if not probe.is_file() or not os.access(probe, os.X_OK):
        raise ValueError("Expected an executable camera discovery probe")
    deadline = time.monotonic() + 20 * 60
    container = None
    with tempfile.TemporaryDirectory(prefix="media-display-check-") as directory:
        temp = Path(directory)
        while time.monotonic() < deadline:
            try:
                if container is None or not container.is_dir():
                    container = container_for(device)
                    if container is None:
                        time.sleep(0.4)
                        continue
                    requests = Requests()
                requests.poll(device, container, probe, temp)
            except COMMAND_ERRORS as error:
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
    parser.add_argument("probe_binary", type=Path)
    options = parser.parse_args()
    serve(options.simulator, options.probe_binary)
