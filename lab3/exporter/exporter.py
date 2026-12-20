#!/usr/bin/env python3
"""Экспортёр счётчиков eBPF (bpftrace) в формате Prometheus.

Используется только стандартная библиотека Python 3.
Запускает `bpftrace -q -e <программа>`: базовый `probes.bt`, а на x86_64
дополнительно `probes-x86.bt` с пробами page fault. Читает накопительные
значения из stdout и отдаёт их по HTTP в текстовом формате Prometheus
(порт 9105 по умолчанию).
"""

from __future__ import annotations

import argparse
import os
import platform
import re
import signal
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

DEFAULT_BIND = "0.0.0.0"
DEFAULT_PORT = 9105
METRICS_PATH = "/metrics"
METRICS_ALIAS = "/telemetry"
HEALTH_PATH = "/healthz"
PROM_CONTENT_TYPE = "text/plain; version=0.0.4; charset=utf-8"
RESTART_DELAY = 3.0
SNAPSHOT_STALE_AFTER = 5.0
BASE_PROBE_NAME = "probes.bt"
X86_PROBE_NAME = "probes-x86.bt"

# (имя метрики, help, [(ключ bpftrace, метки)])
METRIC_GROUPS = [
    (
        "ebpf_forks_total",
        "Total process forks observed at tracepoint sched:sched_process_fork.",
        [("fork_total", {})],
    ),
    (
        "ebpf_execs_total",
        "Total execve calls observed at tracepoint syscalls:sys_enter_execve.",
        [("exec_total", {})],
    ),
    (
        "ebpf_page_faults_total",
        "Total page faults observed at exceptions tracepoints.",
        [
            ("pf_user_total", {"space": "user"}),
            ("pf_kernel_total", {"space": "kernel"}),
        ],
    ),
    (
        "ebpf_tcp_retrans_total",
        "Total TCP retransmissions observed at tracepoint tcp:tcp_retransmit_skb.",
        [("tcp_retrans_total", {})],
    ),
    (
        "ebpf_openat_total",
        "Total openat calls observed at tracepoint syscalls:sys_enter_openat.",
        [("openat_total", {})],
    ),
]

KNOWN_KEYS = frozenset(key for _, _, series in METRIC_GROUPS for key, _ in series)

_RE_MAP = re.compile(
    r"^@(?P<key>[A-Za-z_][A-Za-z0-9_]*)(?:\[[^\]]*\])?\s*:\s*(?P<value>-?\d+(?:\.\d+)?)$"
)
_RE_KV = re.compile(
    r"^(?P<key>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?P<value>-?\d+(?:\.\d+)?)$"
)


def log(message):
    stamp = time.strftime("%H:%M:%S")
    sys.stderr.write(f"[{stamp}] {message}\n")
    sys.stderr.flush()


def _env_int(name, default):
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    try:
        return int(raw)
    except ValueError:
        log(f"invalid {name}={raw!r}, falling back to {default}")
        return default


def default_probe_path():
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), BASE_PROBE_NAME)


def resolve_probe_paths(base_path):
    """Базовый probe-файл и, на x86_64, дополнительный probes-x86.bt."""
    paths = [str(base_path)]
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        x86_path = os.path.join(
            os.path.dirname(os.path.abspath(base_path)), X86_PROBE_NAME
        )
        if os.path.abspath(x86_path) != os.path.abspath(base_path) and os.path.isfile(
            x86_path
        ):
            paths.append(x86_path)
    return paths


class MetricStore:
    """Потокобезопасное хранилище последних накопительных значений."""

    def __init__(self):
        self._lock = threading.Lock()
        self._values = {key: 0 for key in KNOWN_KEYS}
        self._last_snapshot = 0.0
        self._running = False

    def update(self, key, value):
        with self._lock:
            if key not in self._values:
                return False
            self._values[key] = value
            self._last_snapshot = time.time()
            return True

    def snapshot(self):
        with self._lock:
            return dict(self._values)

    def set_running(self, running):
        with self._lock:
            self._running = bool(running)

    def status(self):
        """Возвращает (bpftrace_up, unix-время последнего снимка)."""
        with self._lock:
            now = time.time()
            fresh = (
                self._last_snapshot > 0
                and (now - self._last_snapshot) <= SNAPSHOT_STALE_AFTER
            )
            return (1 if (self._running and fresh) else 0), self._last_snapshot


def parse_line(line, store):
    """Разбирает строку bpftrace и обновляет store. Возвращает True при успехе."""
    match = _RE_MAP.match(line) or _RE_KV.match(line)
    if not match:
        return False
    key = match.group("key")
    if key not in KNOWN_KEYS:
        return False
    raw_value = match.group("value")
    try:
        value = int(raw_value) if "." not in raw_value else int(float(raw_value))
    except ValueError:
        return False
    return store.update(key, value)


def render_metrics(values, bpftrace_up=0, last_snapshot=0.0):
    lines = []
    for name, help_text, series in METRIC_GROUPS:
        lines.append(f"# HELP {name} {help_text}")
        lines.append(f"# TYPE {name} counter")
        for key, labels in series:
            value = values.get(key, 0)
            if labels:
                rendered = ",".join(f'{k}="{v}"' for k, v in labels.items())
                lines.append(f"{name}{{{rendered}}} {value}")
            else:
                lines.append(f"{name} {value}")
    lines.append(
        "# HELP ebpf_probe_up 1 if bpftrace is running and delivering snapshots, 0 otherwise."
    )
    lines.append("# TYPE ebpf_probe_up gauge")
    lines.append(f"ebpf_probe_up {int(bpftrace_up)}")
    lines.append(
        "# HELP ebpf_last_snapshot_seconds Unix timestamp of the last successfully parsed bpftrace snapshot (0 if none)."
    )
    lines.append("# TYPE ebpf_last_snapshot_seconds gauge")
    lines.append(f"ebpf_last_snapshot_seconds {int(last_snapshot)}")
    lines.append("")
    return "\n".join(lines)


class ProbeRunner(threading.Thread):
    """Запускает bpftrace и читает его stdout в фоновом потоке."""

    def __init__(self, probe_paths, store, stop_event):
        super().__init__(name="bpftrace-reader", daemon=True)
        if isinstance(probe_paths, (str, os.PathLike)):
            probe_paths = [probe_paths]
        self._probe_paths = [str(path) for path in probe_paths]
        self._store = store
        self._stop = stop_event
        self._proc = None

    def stop(self):
        self._stop.set()
        proc = self._proc
        if proc is not None and proc.poll() is None:
            self._terminate(proc)

    @staticmethod
    def _terminate(proc):
        try:
            proc.terminate()
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            try:
                proc.kill()
                proc.wait(timeout=3)
            except OSError:
                pass
        except OSError:
            pass

    def run(self):
        while not self._stop.is_set():
            missing = [p for p in self._probe_paths if not os.path.isfile(p)]
            if missing:
                log(
                    f"probe file not found: {', '.join(missing)}; "
                    f"retrying in {RESTART_DELAY:.0f}s"
                )
                self._store.set_running(False)
                self._stop.wait(RESTART_DELAY)
                continue

            try:
                parts = []
                for path in self._probe_paths:
                    with open(path, "r", encoding="utf-8") as handle:
                        parts.append(handle.read())
                program = "\n".join(parts)
            except OSError as exc:
                log(
                    f"failed to read probe files {self._probe_paths}: {exc}; "
                    f"retrying in {RESTART_DELAY:.0f}s"
                )
                self._store.set_running(False)
                self._stop.wait(RESTART_DELAY)
                continue

            try:
                proc = subprocess.Popen(
                    ["bpftrace", "-q", "-e", program],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
            except FileNotFoundError:
                log(f"bpftrace not found in PATH; retrying in {RESTART_DELAY:.0f}s")
                self._store.set_running(False)
                self._stop.wait(RESTART_DELAY)
                continue
            except OSError as exc:
                log(f"failed to start bpftrace: {exc}; retrying in {RESTART_DELAY:.0f}s")
                self._store.set_running(False)
                self._stop.wait(RESTART_DELAY)
                continue

            self._proc = proc
            self._store.set_running(True)
            log(
                f"bpftrace started (pid={proc.pid}) with "
                f"{', '.join(self._probe_paths)}"
            )

            if self._stop.is_set():
                self._terminate(proc)
                self._proc = None
                self._store.set_running(False)
                break

            try:
                for raw in iter(proc.stdout.readline, b""):
                    if self._stop.is_set():
                        break
                    line = raw.decode("utf-8", "replace").strip()
                    if not line:
                        continue
                    if not parse_line(line, self._store):
                        log(f"[bpftrace] {line}")
            except OSError as exc:
                log(f"error reading bpftrace output: {exc}")
            finally:
                if proc.poll() is None:
                    self._terminate(proc)
                self._proc = None
                self._store.set_running(False)

            if not self._stop.is_set():
                log(
                    f"bpftrace exited with code {proc.returncode}; "
                    f"restarting in {RESTART_DELAY:.0f}s"
                )
                self._stop.wait(RESTART_DELAY)


class ExporterHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class MetricsHandler(BaseHTTPRequestHandler):
    server_version = "ebpf-exporter/1.0"

    def _send_text(self, status, content_type, body):
        payload = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path in (METRICS_PATH, METRICS_ALIAS):
            values = self.server.store.snapshot()
            bpftrace_up, last_snapshot = self.server.store.status()
            body = render_metrics(values, bpftrace_up, last_snapshot)
            self._send_text(200, PROM_CONTENT_TYPE, body)
        elif path == HEALTH_PATH:
            self._send_text(200, "text/plain; charset=utf-8", "ok\n")
        else:
            self._send_text(404, "text/plain; charset=utf-8", "not found\n")

    def do_HEAD(self):
        self.do_GET()

    def log_message(self, fmt, *args):
        log(f"http {self.address_string()} - {fmt % args}")


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Экспорт счётчиков eBPF (bpftrace) в формате Prometheus."
    )
    parser.add_argument(
        "--probe",
        default=os.environ.get("PROBE_BT") or default_probe_path(),
        help="Путь к файлу probes.bt (env: PROBE_BT)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=_env_int("EXPORTER_PORT", DEFAULT_PORT),
        help=f"HTTP-порт экспортёра (env: EXPORTER_PORT, по умолчанию {DEFAULT_PORT})",
    )
    parser.add_argument(
        "--bind",
        default=os.environ.get("EXPORTER_BIND", DEFAULT_BIND),
        help=f"Адрес прослушивания (env: EXPORTER_BIND, по умолчанию {DEFAULT_BIND})",
    )
    args = parser.parse_args(argv)

    stop_event = threading.Event()

    def handle_signal(signum, _frame):
        log(f"received signal {signum}, shutting down")
        stop_event.set()

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    store = MetricStore()
    try:
        server = ExporterHTTPServer((args.bind, args.port), MetricsHandler)
    except OSError as exc:
        log(f"cannot bind {args.bind}:{args.port}: {exc}")
        return 1
    server.store = store

    probe_paths = resolve_probe_paths(args.probe)
    log(f"probe files: {', '.join(probe_paths)}")
    runner = ProbeRunner(probe_paths, store, stop_event)
    runner.start()

    server_thread = threading.Thread(
        target=server.serve_forever, name="http-server", daemon=True
    )
    server_thread.start()
    log(
        f"exporter listening on http://{args.bind}:{args.port}"
        f"{METRICS_PATH} (alias {METRICS_ALIAS})"
    )

    try:
        while not stop_event.wait(1.0):
            pass
    finally:
        stop_event.set()
        runner.stop()
        server.shutdown()
        server.server_close()
        runner.join(timeout=5)
        server_thread.join(timeout=5)
        log("exporter stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
