"""Connection to the pob-mcp bridge running inside the Path of Building GUI."""

from __future__ import annotations

import json
import os
import select
import socket
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

PORT = int(os.environ.get("POB_MCP_PORT", "49100"))
DATA_DIR = Path(os.environ.get("APPDATA", str(Path.home()))) / "pob-mcp"
DEFAULT_INSTALL_DIR = Path(os.environ.get("APPDATA", "")) / "Path of Building Community (PoE2)"
EXE_NAME = "Path of Building-PoE2.exe"


class BridgeError(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


def install_dir() -> Path:
    return Path(os.environ.get("POB_MCP_INSTALL_DIR", str(DEFAULT_INSTALL_DIR)))


def read_token() -> str:
    path = DATA_DIR / "token"
    try:
        return path.read_text(encoding="ascii").strip()
    except FileNotFoundError:
        raise BridgeError("NOT_INSTALLED", f"No token at {path}. Run install.ps1 first.") from None


def pob_processes() -> list[str]:
    """Command lines of running PoB-PoE2 processes (Windows only)."""
    try:
        out = subprocess.run(
            ["powershell", "-NoProfile", "-Command",
             f"Get-CimInstance Win32_Process -Filter \"Name='{EXE_NAME}'\" | ForEach-Object {{ $_.CommandLine }}"],
            capture_output=True, text=True, timeout=20,
        ).stdout
    except (OSError, subprocess.TimeoutExpired):
        return []
    return [line.strip() for line in out.splitlines() if line.strip()]


def _peer_closed(sock: socket.socket) -> bool:
    try:
        if not select.select([sock], [], [], 0)[0]:
            return False
        return sock.recv(1, socket.MSG_PEEK) == b""
    except (OSError, ValueError):
        return True


class BridgeClient:
    def __init__(self) -> None:
        self._sock: socket.socket | None = None
        self._buf = b""
        self._lock = threading.Lock()
        self._next_id = 0

    # -- connection -------------------------------------------------------

    def _connect(self, timeout: float = 2.0) -> socket.socket:
        sock = socket.create_connection(("127.0.0.1", PORT), timeout=timeout)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return sock

    def _launch_pob(self) -> None:
        running = pob_processes()
        if running:
            raise BridgeError(
                "NO_BRIDGE",
                "Path of Building is running without the pob-mcp bridge. Close it and start it with the "
                "'Path of Building (PoE2) + Claude' shortcut (or run the exe with PoBMCP.lua).",
            )
        exe = install_dir() / EXE_NAME
        wrapper = install_dir() / "PoBMCP.lua"
        if not exe.exists() or not wrapper.exists():
            raise BridgeError("NOT_INSTALLED", f"{exe} or {wrapper} not found. Run install.ps1 first.")
        subprocess.Popen([str(exe), str(wrapper)], cwd=str(install_dir()),
                         creationflags=getattr(subprocess, "DETACHED_PROCESS", 0))

    def _ensure_connected(self) -> socket.socket:
        if self._sock is not None:
            return self._sock
        try:
            self._sock = self._connect()
        except OSError:
            if os.environ.get("POB_MCP_AUTOLAUNCH", "1") == "0":
                raise BridgeError("NOT_RUNNING", "Path of Building (with the pob-mcp bridge) is not running.") from None
            self._launch_pob()
            deadline = time.monotonic() + 90
            while True:
                try:
                    self._sock = self._connect()
                    break
                except OSError:
                    if time.monotonic() > deadline:
                        raise BridgeError("NOT_RUNNING", "Started Path of Building, but the bridge did not come up within 90s. "
                                          f"See {DATA_DIR / 'bridge.log'}.") from None
                    time.sleep(1)
        self._buf = b""
        return self._sock

    def _drop(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
        self._sock = None
        self._buf = b""

    # -- requests ---------------------------------------------------------

    def call(self, cmd: str, args: dict[str, Any] | None = None, timeout: float = 120.0) -> Any:
        with self._lock:
            for attempt in (1, 2):
                sock = self._ensure_connected()
                if _peer_closed(sock):
                    self._drop()
                    sock = self._ensure_connected()
                self._next_id += 1
                req_id = self._next_id
                line = json.dumps({"id": req_id, "token": read_token(), "cmd": cmd,
                                   "args": {k: v for k, v in (args or {}).items() if v is not None}})
                try:
                    sock.settimeout(timeout)
                    sock.sendall(line.encode("utf-8") + b"\n")
                except OSError:
                    # Stale connection (e.g. PoB restarted): reconnect and resend once
                    self._drop()
                    if attempt == 2:
                        raise BridgeError("DISCONNECTED", "Lost the connection to Path of Building.") from None
                    continue
                try:
                    resp = self._read_line(sock)
                except (OSError, ConnectionError, ValueError):
                    # The request may already have been applied, so never resend it
                    self._drop()
                    raise BridgeError("DISCONNECTED", "Lost the connection to Path of Building while it was "
                                      "handling the request; check the PoB window before retrying.") from None
                if resp.get("ok"):
                    return resp.get("result")
                raise BridgeError(resp.get("code", "ERROR"), resp.get("error", "unknown error"))
        raise AssertionError("unreachable")

    def _read_line(self, sock: socket.socket) -> dict[str, Any]:
        # Collect chunks and only search the new one for the newline: replies can be megabytes (XML export)
        chunks = [self._buf] if self._buf else []
        end = self._buf.find(b"\n")
        while end < 0:
            chunk = sock.recv(1 << 16)
            if not chunk:
                self._buf = b"".join(chunks)
                raise ConnectionError("bridge closed the connection")
            end = chunk.find(b"\n")
            chunks.append(chunk)
            if end >= 0:
                end += sum(len(c) for c in chunks) - len(chunk)
        data = b"".join(chunks)
        line, self._buf = data[:end], data[end + 1:]
        return json.loads(line)
