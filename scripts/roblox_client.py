#!/usr/bin/env python3
"""
Roblox Client Execution & Management Helper for Potassium (Banana) Executor.

Provides CLI commands and Python APIs for:
- Discovering active Roblox clients via ActiveClients.json
- Waiting for client attachment across teleports or launches (--wait-active)
- Remotely injecting and executing Lua scripts via <AccountName>_External.lua
- Bidirectional Lua expression evaluation returning structured data (--eval / -q)
- Real-time continuous log streaming with regex filtering (--follow / -f)
- Autoexec bootloader management (--autoexec-list, --autoexec-toggle, --autoexec-deploy)
- Seeking and tailing RemoteExecute_Logs.txt without loading multi-megabyte files into memory
- Rotating/truncating RemoteExecute_Logs.txt to keep Roblox running smoothly
- Hardened File I/O with exponential backoff on Windows file locks (WinError 32)
"""

import argparse
import io
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

def _discover_default_workspace() -> Path:
    env_ws = os.environ.get("OMNI_WORKSPACE") or os.environ.get("POTASSIUM_WORKSPACE")
    if env_ws:
        return Path(env_ws)
    local_app = Path(os.environ.get("LOCALAPPDATA", str(Path.home() / "AppData" / "Local")))
    roaming_app = Path(os.environ.get("APPDATA", str(Path.home() / "AppData" / "Roaming")))
    search_roots = [
        local_app,
        roaming_app,
        Path.home() / "Desktop",
        Path.home() / "Downloads",
        Path.home() / "Documents",
    ]
    fallback_candidate: Optional[Path] = None
    for root in search_roots:
        if not root.is_dir():
            continue
        try:
            for sub in root.iterdir():
                if not sub.is_dir():
                    continue
                ws = sub / "workspace"
                ae = (sub / "autoexec").is_dir() or (sub / "autoexe").is_dir()
                if ws.is_dir() and ae:
                    if (ws / "ActiveClients.json").is_file():
                        return ws
                    if fallback_candidate is None:
                        fallback_candidate = ws
        except OSError:
            continue
    return fallback_candidate or (local_app / "Potassium" / "workspace")


DEFAULT_WORKSPACE = _discover_default_workspace()
DEFAULT_LOG_NAME = "RemoteExecute_Logs.txt"
DEFAULT_REGISTRY_NAME = "ActiveClients.json"
DEFAULT_SCHEDULER_PROFILE_NAME = "Scheduler_Profile.json"
DEFAULT_LEDGER_NAME = "Omni_Ledger.json"
DEFAULT_TRUSTED_URLS_NAME = "Omni_TrustedUrls.json"

DEFAULT_RAM_DIR = Path(os.environ.get("RAM_DIR", str(Path.home() / "Desktop" / "Roblox Account Manager")))
DEFAULT_RAM_EXE = DEFAULT_RAM_DIR / "Roblox Account Manager.exe"
DEFAULT_RAM_SETTINGS = DEFAULT_RAM_DIR / "RAMSettings.ini"
DEFAULT_VOIDSTRAP_EXE = (
    Path(os.environ.get("LOCALAPPDATA", str(Path.home() / "AppData" / "Local"))) / "Voidstrap" / "Voidstrap.exe"
)
DEFAULT_RAM_PORT = int(os.environ.get("RAM_PORT", "7963"))
DEFAULT_RAM_PASSWORD = os.environ.get("RAM_PASSWORD", "")


def configure_utf8_streams() -> None:
    """Ensure standard output and error handle UTF-8 without charmap/cp1252 crashes on Windows."""
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass


configure_utf8_streams()


# ==============================================================================
# Hardened File I/O Helpers (Handles Windows WinError 32 File Lock Collisions)
# ==============================================================================

def safe_write_text(
    file_path: Path,
    content: str,
    encoding: str = "utf-8",
    max_retries: int = 5,
    initial_delay: float = 0.05,
    backoff_factor: float = 2.0,
) -> None:
    """
    Write text to a file with exponential backoff retry on Windows WinError 32 / PermissionError.
    """
    file_path = Path(file_path)
    file_path.parent.mkdir(parents=True, exist_ok=True)
    delay = initial_delay
    last_err: Optional[Exception] = None

    for attempt in range(max_retries):
        try:
            with open(file_path, "w", encoding=encoding) as f:
                f.write(content)
                f.flush()
                try:
                    os.fsync(f.fileno())
                except OSError:
                    pass
            return
        except (PermissionError, OSError) as e:
            last_err = e
            if attempt < max_retries - 1:
                time.sleep(delay)
                delay *= backoff_factor
            else:
                raise OSError(
                    f"Failed to write to '{file_path}' after {max_retries} attempts: {e}"
                ) from last_err


def safe_read_text(
    file_path: Path,
    encoding: str = "utf-8",
    max_retries: int = 5,
    initial_delay: float = 0.05,
    backoff_factor: float = 2.0,
) -> str:
    """
    Read text from a file with exponential backoff retry on Windows file locks.
    """
    file_path = Path(file_path)
    delay = initial_delay
    last_err: Optional[Exception] = None

    for attempt in range(max_retries):
        try:
            return file_path.read_text(encoding=encoding)
        except (PermissionError, OSError) as e:
            last_err = e
            if attempt < max_retries - 1:
                time.sleep(delay)
                delay *= backoff_factor
            else:
                raise OSError(
                    f"Failed to read from '{file_path}' after {max_retries} attempts: {e}"
                ) from last_err


def safe_remove_file(
    file_path: Path,
    max_retries: int = 5,
    initial_delay: float = 0.05,
    backoff_factor: float = 2.0,
) -> bool:
    """Safely delete a file with retry backoff on file locks. Returns True if deleted."""
    file_path = Path(file_path)
    if not file_path.exists():
        return False
    delay = initial_delay
    for attempt in range(max_retries):
        try:
            file_path.unlink()
            return True
        except (PermissionError, OSError):
            if attempt < max_retries - 1:
                time.sleep(delay)
                delay *= backoff_factor
    return False


def safe_rename_file(
    src_path: Path,
    dest_path: Path,
    max_retries: int = 5,
    initial_delay: float = 0.05,
    backoff_factor: float = 2.0,
) -> None:
    """Safely rename/move a file with retry backoff."""
    src_path = Path(src_path)
    dest_path = Path(dest_path)
    delay = initial_delay
    last_err: Optional[Exception] = None

    for attempt in range(max_retries):
        try:
            src_path.rename(dest_path)
            return
        except (PermissionError, OSError) as e:
            last_err = e
            if attempt < max_retries - 1:
                time.sleep(delay)
                delay *= backoff_factor
            else:
                # Fallback to copy and remove
                try:
                    shutil.copy2(src_path, dest_path)
                    if not safe_remove_file(src_path):
                        raise OSError(f"Could not remove source file '{src_path}' after copy.")
                    return
                except Exception as ex:
                    raise OSError(
                        f"Failed to rename '{src_path}' to '{dest_path}' after {max_retries} attempts: {ex}"
                    ) from last_err


# ==============================================================================
# Roblox Client Manager Class
# ==============================================================================

class RobloxClientManager:
    """Manages IPC communication with Potassium/Banana Roblox client."""

    def __init__(self, workspace: Optional[Path] = None):
        self.workspace = Path(workspace) if workspace else DEFAULT_WORKSPACE
        self.registry_file = self.workspace / DEFAULT_REGISTRY_NAME
        self.log_file = self.workspace / DEFAULT_LOG_NAME
        self.autoexec_dir = self.workspace / "autoexec"
        self.scheduler_profile_file = self.workspace / DEFAULT_SCHEDULER_PROFILE_NAME
        self.ledger_file = self.workspace / DEFAULT_LEDGER_NAME
        self.trusted_urls_file = self.workspace / DEFAULT_TRUSTED_URLS_NAME
        self.ram_dir = DEFAULT_RAM_DIR
        self.ram_exe = DEFAULT_RAM_EXE
        self.ram_settings = DEFAULT_RAM_SETTINGS
        self.voidstrap_exe = DEFAULT_VOIDSTRAP_EXE

    def get_all_clients(self, retries: int = 3, retry_delay: float = 0.05) -> Dict[str, Dict[str, Any]]:
        """
        Read ActiveClients.json from workspace.
        Handles atomic read conflicts with retries.
        """
        if not self.registry_file.exists():
            return {}

        for attempt in range(retries):
            try:
                content = safe_read_text(self.registry_file).strip()
                if not content:
                    return {}
                data = json.loads(content)
                if isinstance(data, dict):
                    now = time.time()
                    for acc, info in data.items():
                        if isinstance(info, dict):
                            last_seen = info.get("LastSeen", 0)
                            info["age_seconds"] = round(now - last_seen, 2)
                            # Heartbeat runs every 1-2s, pruned by RemoteExecute if > 6s
                            info["is_active"] = (now - last_seen) <= 6.0
                            state_file = self.workspace / f"{acc}_State.json"
                            if "FPS" not in info and state_file.exists():
                                try:
                                    st_raw = safe_read_text(state_file).strip()
                                    if st_raw:
                                        st = json.loads(st_raw)
                                        sess = st.get("session") or {}
                                        plr = st.get("player") or {}
                                        kick = st.get("kickState") or {}
                                        info["FPS"] = sess.get("fps")
                                        info["PingMs"] = sess.get("pingMs")
                                        info["LuaHeapMB"] = sess.get("luaHeapMB")
                                        info["Health"] = plr.get("health")
                                        info["MaxHealth"] = plr.get("maxHealth")
                                        info["EquippedTool"] = plr.get("equippedTool")
                                        info["Position"] = plr.get("position")
                                        info["IsKicked"] = kick.get("isKicked")
                                        info["KickMessage"] = kick.get("errorMessage")
                                except Exception:
                                    pass
                    return data
            except (json.JSONDecodeError, OSError):
                if attempt < retries - 1:
                    time.sleep(retry_delay)
                else:
                    return {}
        return {}

    def get_active_clients(self) -> Dict[str, Dict[str, Any]]:
        """Return only currently active clients (heartbeat within 6s)."""
        all_clients = self.get_all_clients()
        return {acc: info for acc, info in all_clients.items() if info.get("is_active", False)}

    def get_primary_client(
        self, account_name: Optional[str] = None, require_active: bool = False
    ) -> Tuple[str, Dict[str, Any]]:
        """
        Resolve target client.
        If account_name is provided, verify or default to it.
        If None, pick the most active client.
        If require_active is True and no active client is available, raises RuntimeError.
        """
        all_clients = self.get_all_clients()

        if account_name:
            if account_name in all_clients:
                info = all_clients[account_name]
                if require_active and not info.get("is_active"):
                    raise RuntimeError(
                        f"Specified account '{account_name}' is offline/stale (LastSeen age: {info.get('age_seconds')}s)."
                    )
                return account_name, info
            # Client specified by name but not currently in registry
            if require_active:
                raise RuntimeError(f"Specified account '{account_name}' is not registered in ActiveClients.json.")
            return account_name, {
                "AccountName": account_name,
                "is_active": False,
                "age_seconds": None,
                "PlaceId": None,
                "JobId": None,
            }

        active = {acc: info for acc, info in all_clients.items() if info.get("is_active", False)}
        if active:
            # Pick the most recently seen active client
            sorted_active = sorted(active.items(), key=lambda kv: kv[1].get("age_seconds", 999))
            return sorted_active[0]

        if require_active:
            raise RuntimeError(
                f"No active Roblox clients found in '{self.registry_file}'. "
                "Ensure Roblox is running and Potassium RemoteExecute bridge is active."
            )

        if all_clients:
            # Fallback to the freshest stale client
            sorted_all = sorted(all_clients.items(), key=lambda kv: kv[1].get("age_seconds", 999))
            return sorted_all[0]

        raise RuntimeError(
            f"No Roblox clients registered in '{self.registry_file}'. "
            "Ensure Roblox is running and Potassium RemoteExecute bridge is active."
        )

    def wait_for_active_client(
        self,
        account_name: Optional[str] = None,
        timeout: float = 30.0,
        poll_interval: float = 0.5,
    ) -> Tuple[str, Dict[str, Any]]:
        """
        Poll ActiveClients.json until an active client is detected or timeout expires.
        Returns (account_name, client_info).
        Raises TimeoutError if no active client appears within timeout.
        """
        start = time.time()
        while time.time() - start < timeout:
            all_clients = self.get_all_clients()
            if account_name:
                if account_name in all_clients and all_clients[account_name].get("is_active"):
                    return account_name, all_clients[account_name]
            else:
                active = {acc: info for acc, info in all_clients.items() if info.get("is_active")}
                if active:
                    sorted_active = sorted(active.items(), key=lambda kv: kv[1].get("age_seconds", 999))
                    return sorted_active[0]
            time.sleep(poll_interval)

        msg = f"Timed out waiting {timeout}s for active Roblox client"
        if account_name:
            msg += f" '{account_name}'"
        raise TimeoutError(msg)

    # --------------------------------------------------------------------------
    # Autonomous Process Health, Lifecycle & Relaunch Governor
    # --------------------------------------------------------------------------

    def _get_roblox_process_info(self) -> Dict[str, Any]:
        """Query RobloxPlayerBeta process status via PowerShell."""
        cmd = [
            "powershell.exe",
            "-NoProfile",
            "-Command",
            "Get-Process RobloxPlayerBeta -ErrorAction SilentlyContinue | Select-Object -First 1 Id, Responding | ConvertTo-Json -Compress",
        ]
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=4.0)
            raw = res.stdout.strip()
            if raw:
                data = json.loads(raw)
                return {
                    "is_running": True,
                    "pid": data.get("Id"),
                    "responding": bool(data.get("Responding", False)),
                }
        except Exception:
            pass
        return {"is_running": False, "pid": None, "responding": False}

    def _is_ram_running(self) -> bool:
        """Check if Roblox Account Manager process is currently running."""
        cmd = [
            "powershell.exe",
            "-NoProfile",
            "-Command",
            "Get-Process -Name 'Roblox Account Manager' -ErrorAction SilentlyContinue | Select-Object -First 1 Id | ConvertTo-Json -Compress",
        ]
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=4.0)
            return bool(res.stdout.strip())
        except Exception:
            return False

    def ensure_ram_running(self) -> bool:
        """Ensure Roblox Account Manager is running on the interactive desktop."""
        if self._is_ram_running():
            return True
        if not self.ram_exe.exists():
            return False
        try:
            subprocess.Popen(["explorer.exe", str(self.ram_exe)])
            time.sleep(2.5)
            return self._is_ram_running()
        except Exception:
            return False

    def get_client_health(self, account_name: Optional[str] = None) -> Dict[str, Any]:
        """
        Evaluate full-spectrum Roblox client health.
        Combines OS-level process responsiveness with IPC heartbeat freshness.

        Statuses:
        - HEALTHY: Process running, responsive, and heartbeat <= 6.0s.
        - STALE: Process running, responsive, but heartbeat between 6.0s and 45.0s (teleporting/loading).
        - FROZEN: Process not responding OR heartbeat age > 45.0s.
        - CRASHED: Process not running.
        """
        proc_info = self._get_roblox_process_info()
        is_running = proc_info.get("is_running", False)
        is_responding = proc_info.get("responding", False)
        pid = proc_info.get("pid")

        all_clients = self.get_all_clients()
        target_acc = account_name
        target_info = None

        if target_acc and target_acc in all_clients:
            target_info = all_clients[target_acc]
        elif not target_acc and all_clients:
            sorted_clients = sorted(all_clients.items(), key=lambda kv: kv[1].get("age_seconds", 999))
            target_acc, target_info = sorted_clients[0]

        age_seconds = target_info.get("age_seconds") if target_info else None
        place_id = target_info.get("PlaceId") if target_info else None

        if not is_running:
            status = "CRASHED"
            detail = "RobloxPlayerBeta process is not running"
        elif not is_responding:
            status = "FROZEN"
            detail = f"RobloxPlayerBeta (PID {pid}) is unresponsive to Windows messages"
        elif age_seconds is not None and age_seconds > 45.0:
            status = "FROZEN"
            detail = f"Client heartbeat stalled for {age_seconds}s (exceeds 45s freeze limit)"
        elif age_seconds is not None and age_seconds > 6.0:
            status = "STALE"
            detail = f"Client heartbeat delayed ({age_seconds}s), likely in loading screen or teleport"
        elif age_seconds is None and is_running:
            status = "STALE"
            detail = "Client process running but not yet registered in ActiveClients.json"
        else:
            status = "HEALTHY"
            detail = f"Client active (Heartbeat age: {age_seconds}s)"

        return {
            "status": status,
            "detail": detail,
            "process_running": is_running,
            "responding": is_responding,
            "pid": pid,
            "heartbeat_age": age_seconds,
            "account": target_acc,
            "place_id": place_id,
        }

    def kill_client(self, force: bool = True) -> bool:
        """
        Forcefully terminate RobloxPlayerBeta.exe (and any lingering Voidstrap bootstrappers).
        """
        killed = False
        try:
            cmd = ["taskkill", "/F", "/IM", "RobloxPlayerBeta.exe", "/T"]
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=5.0)
            if res.returncode == 0:
                killed = True
        except Exception:
            pass

        try:
            subprocess.run(["taskkill", "/F", "/IM", "Voidstrap.exe", "/T"], capture_output=True, timeout=3.0)
        except Exception:
            pass

        time.sleep(1.0)
        return killed

    def relaunch_ram(
        self,
        account: str,
        place_id: int,
        password: str = DEFAULT_RAM_PASSWORD,
        port: int = DEFAULT_RAM_PORT,
        job_id: str = "",
    ) -> Tuple[bool, str]:
        """
        Request Roblox Account Manager (RAM) to launch the specified account into the game.
        Calls the built-in RAM Developer WebServer API at http://localhost:{port}/LaunchAccount.
        """
        self.ensure_ram_running()

        params = {
            "Account": account,
            "PlaceId": str(place_id),
            "Password": password,
        }
        if job_id:
            params["JobId"] = job_id

        url = f"http://localhost:{port}/LaunchAccount?{urllib.parse.urlencode(params)}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "PotassiumAgent/1.0"})
            with urllib.request.urlopen(req, timeout=8.0) as resp:
                body = resp.read().decode("utf-8", errors="replace").strip()
                status_code = resp.status
                if status_code == 200 and "Invalid" not in body and "not allowed" not in body.lower():
                    return True, body or f"Launched {account} to place {place_id} via RAM"
                return False, f"RAM WebServer response error: {body} (HTTP {status_code})"
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", errors="replace").strip()
            return False, f"RAM WebServer HTTP {e.code}: {err_body or e.reason}"
        except Exception as e:
            return False, f"Failed to connect to RAM WebServer at localhost:{port}: {e}"

    def relaunch_direct(self, place_id: int) -> Tuple[bool, str]:
        """
        Directly invoke Voidstrap with the roblox:// protocol URI.
        """
        if not self.voidstrap_exe.exists():
            return False, f"Voidstrap executable not found at '{self.voidstrap_exe}'"
        try:
            cmd = [str(self.voidstrap_exe), "-player", f"roblox://placeId={place_id}"]
            subprocess.Popen(
                cmd,
                creationflags=subprocess.CREATE_NEW_PROCESS_GROUP | 0x00000008,  # DETACHED_PROCESS
            )
            return True, f"Launched Voidstrap with roblox://placeId={place_id}"
        except Exception as e:
            return False, f"Failed to launch Voidstrap directly: {e}"

    def relaunch_client(
        self,
        account: Optional[str] = None,
        place_id: Optional[int] = None,
        password: str = DEFAULT_RAM_PASSWORD,
        port: int = DEFAULT_RAM_PORT,
        wait_active: bool = True,
        timeout: float = 35.0,
        force_kill: bool = True,
        job_id: str = "",
    ) -> Tuple[bool, str]:
        """
        Autonomous Client Relaunch Orchestrator.
        1. Checks current client health; if running/frozen and force_kill=True, terminates Roblox.
        2. Resolves target account and place ID from ActiveClients.json, RecentGames.json, or defaults.
        3. Attempts to launch via Roblox Account Manager WebServer (relaunch_ram).
        4. If RAM fails or is unavailable, falls back to direct Voidstrap URI launch.
        5. If wait_active=True, polls until client registers as active in ActiveClients.json.
        """
        health = self.get_client_health(account_name=account)
        if health["process_running"] and (force_kill or health["status"] in ("FROZEN", "CRASHED")):
            self.kill_client(force=True)

        target_account = account or health.get("account")
        target_place_id = place_id or health.get("place_id")

        if not target_account:
            target_account = os.environ.get("ROBLOX_ACCOUNT", "")

        if not target_place_id:
            recent_games_file = self.ram_dir / "RecentGames.json"
            if recent_games_file.exists():
                try:
                    games = json.loads(safe_read_text(recent_games_file))
                    if isinstance(games, list) and games:
                        details = games[-1].get("Details", {})
                        target_place_id = details.get("placeId")
                except Exception:
                    pass
            if not target_place_id:
                target_place_id = int(os.environ.get("ROBLOX_PLACE_ID", "1818"))

        cookie_file = self.workspace / ".roblosecurity"
        if cookie_file.exists():
            try:
                sys.path.insert(0, str(Path(__file__).resolve().parent))
                from launch_roblox import LaunchRoblox
                res = LaunchRoblox(
                    place_id=target_place_id,
                    job_id=job_id,
                    kill_existing=False,
                    wait_active=wait_active,
                    timeout=timeout,
                    account=target_account,
                )
                if res.get("success"):
                    return True, f"Successfully relaunched {res.get('account') or target_account} via .ROBLOSECURITY Ticket (PlaceId: {res.get('place_id')})."
            except Exception:
                pass

        ram_success, ram_msg = self.relaunch_ram(
            account=target_account,
            place_id=target_place_id,
            password=password,
            port=port,
            job_id=job_id,
        )

        launch_mode = "RAM"
        launch_msg = ram_msg

        if not ram_success:
            direct_success, direct_msg = self.relaunch_direct(place_id=target_place_id)
            if not direct_success:
                return False, f"Relaunch failed. RAM error: {ram_msg} | Direct error: {direct_msg}"
            launch_mode = "Direct Voidstrap"
            launch_msg = direct_msg

        if wait_active:
            try:
                active_acc, info = self.wait_for_active_client(account_name=target_account, timeout=timeout)
                return True, f"Successfully relaunched {active_acc} via {launch_mode} (PlaceId: {info.get('PlaceId')})."
            except TimeoutError:
                return False, f"Relaunch command issued via {launch_mode}, but timed out waiting {timeout}s for client attachment."

        return True, f"Relaunch command issued via {launch_mode}: {launch_msg}"

    def run_watchdog(
        self,
        interval: float = 5.0,
        max_iterations: Optional[int] = None,
        account: Optional[str] = None,
        place_id: Optional[int] = None,
        password: str = DEFAULT_RAM_PASSWORD,
        port: int = DEFAULT_RAM_PORT,
        on_event: Optional[Callable[[str, Dict[str, Any]], None]] = None,
    ) -> None:
        """
        Continuous watchdog monitoring loop.
        Periodically inspects client health. If FROZEN or CRASHED, automatically
        triggers kill_client() -> relaunch_client() -> wait_for_active_client().
        """
        iterations = 0
        while True:
            if max_iterations is not None and iterations >= max_iterations:
                break
            iterations += 1

            health = self.get_client_health(account_name=account)
            status = health.get("status")

            if on_event:
                on_event("check", health)

            if status in ("FROZEN", "CRASHED"):
                if on_event:
                    on_event("relaunch_start", health)
                success, msg = self.relaunch_client(
                    account=account or health.get("account"),
                    place_id=place_id or health.get("place_id"),
                    password=password,
                    port=port,
                    wait_active=True,
                    timeout=40.0,
                    force_kill=True,
                )
                if on_event:
                    on_event("relaunch_complete", {"success": success, "message": msg, "health": health})

            time.sleep(interval)

    def tail_logs(self, num_lines: int = 20, chunk_size: int = 8192) -> List[str]:
        """
        Tail the last num_lines from RemoteExecute_Logs.txt without reading the entire file.
        Uses seek from EOF for high efficiency on large (e.g. 2.8MB+) log files.
        """
        if num_lines <= 0:
            return []

        if not self.log_file.exists():
            return []

        file_size = self.log_file.stat().st_size
        if file_size == 0:
            return []

        lines: List[str] = []
        with open(self.log_file, "rb") as f:
            f.seek(0, os.SEEK_END)
            buffer = bytearray()
            pos = file_size

            while pos > 0 and len(lines) <= num_lines:
                read_size = min(chunk_size, pos)
                pos -= read_size
                f.seek(pos)
                chunk = f.read(read_size)
                buffer = chunk + buffer
                lines = buffer.split(b"\n")

        decoded = [line.decode("utf-8", errors="replace").rstrip("\r") for line in lines]
        # Filter empty trailing lines if file ended with newline
        while decoded and not decoded[-1]:
            decoded.pop()
        return decoded[-num_lines:]

    def read_logs_since_offset(
        self, start_offset: int, return_new_offset: bool = False
    ) -> Any:
        """
        Read all log content appended after start_offset.
        If return_new_offset is True, returns (text, lines, new_offset).
        Otherwise returns (text, lines) for backwards compatibility.
        """
        if not self.log_file.exists():
            return ("", [], 0) if return_new_offset else ("", [])

        current_size = self.log_file.stat().st_size
        # If file was truncated or rotated while waiting, reset offset to start
        if current_size < start_offset:
            start_offset = 0

        if current_size <= start_offset:
            return ("", [], start_offset) if return_new_offset else ("", [])

        with open(self.log_file, "rb") as f:
            f.seek(start_offset)
            new_bytes = f.read()

        text = new_bytes.decode("utf-8", errors="replace")
        lines = [line.rstrip("\r") for line in text.split("\n") if line.strip()]
        new_offset = start_offset + len(new_bytes)
        if return_new_offset:
            return text, lines, new_offset
        return text, lines

    def stream_logs(
        self,
        filter_pattern: Optional[str] = None,
        poll_interval: float = 0.25,
        stop_event: Optional[Any] = None,
        callback: Optional[Callable[[str], None]] = None,
        lines_history: int = 10,
    ) -> None:
        """
        Continuously stream execution logs in real-time.
        Supports regex filtering and custom line callbacks.
        Advances byte offset by bytes read to prevent dropping concurrent lines.
        """
        regex = re.compile(filter_pattern, re.IGNORECASE) if filter_pattern else None

        # Emit recent history if requested
        if lines_history > 0 and self.log_file.exists():
            history = self.tail_logs(num_lines=lines_history)
            for line in history:
                if not regex or regex.search(line):
                    if callback:
                        callback(line)
                    else:
                        print(line)

        current_offset = self.log_file.stat().st_size if self.log_file.exists() else 0

        try:
            while True:
                if stop_event and stop_event.is_set():
                    break

                if self.log_file.exists():
                    raw_text, lines, current_offset = self.read_logs_since_offset(
                        current_offset, return_new_offset=True
                    )
                    if lines:
                        for line in lines:
                            if not regex or regex.search(line):
                                if callback:
                                    callback(line)
                                else:
                                    print(line)
                time.sleep(poll_interval)
        except KeyboardInterrupt:
            pass

    @staticmethod
    def _extract_error_detail(raw_text: str, marker: str) -> str:
        """Extract the detailed error text following an error marker in logs."""
        idx = raw_text.find(marker)
        if idx == -1:
            return ""
        after = raw_text[idx + len(marker):]
        after = after.lstrip(": \r\n")
        error_lines = []
        for line in after.splitlines():
            # Stop if another timestamped log entry starts
            if re.match(r"^\[\d{2}:\d{2}:\d{2}\]", line):
                break
            error_lines.append(line)
        return "\n".join(error_lines).strip()

    def execute_lua(
        self,
        lua_code: str,
        account_name: Optional[str] = None,
        consume_timeout: float = 10.0,
        output_timeout: float = 5.0,
        no_wait: bool = False,
    ) -> Dict[str, Any]:
        """
        Execute Lua code on target Roblox client.

        Flow:
        1. Validate payload is non-empty.
        2. Resolve target account (requires active client if account_name not specified).
        3. Record current byte offset of RemoteExecute_Logs.txt.
        4. Write Lua payload to <AccountName>_External.lua using safe hardened write.
        5. Poll until consumed (file size == 0 or file deleted).
        6. Poll RemoteExecute_Logs.txt for output lines and execution completion marker.
        """
        if not lua_code or not lua_code.strip():
            raise ValueError("Lua code payload is empty or whitespace only.")

        account, info = self.get_primary_client(account_name, require_active=(account_name is None))
        ext_file = self.workspace / f"{account}_External.lua"

        # Record log file offset before injecting
        start_offset = self.log_file.stat().st_size if self.log_file.exists() else 0

        # Write payload using safe hardened write
        safe_write_text(ext_file, lua_code, encoding="utf-8")

        result: Dict[str, Any] = {
            "account": account,
            "place_id": info.get("PlaceId"),
            "job_id": info.get("JobId"),
            "status": "pending",
            "consumed": False,
            "success": False,
            "error": None,
            "logs": [],
            "raw_output": "",
        }

        if no_wait:
            result["status"] = "dispatched"
            result["success"] = True
            return result

        # Wait for client to consume the payload (RemoteExecute.txt empties the file)
        start_time = time.time()
        consumed = False
        while time.time() - start_time < consume_timeout:
            try:
                if not ext_file.exists() or ext_file.stat().st_size == 0:
                    consumed = True
                    break
            except OSError:
                pass
            time.sleep(0.025)

        if not consumed:
            result["status"] = "timeout_unconsumed"
            result["error"] = (
                f"Payload was not consumed within {consume_timeout}s by '{account}'. "
                "Roblox client might be frozen, disconnected, or RemoteExecute loop inactive."
            )
            return result

        result["consumed"] = True

        # Await execution completion marker in logs
        completion_marker = f"[{account} Exec]: Successfully executed."
        runtime_err_marker = f"[{account} Exec | RUNTIME ERROR]"
        syntax_err_marker = f"[{account} Exec | SYNTAX ERROR]"

        exec_start_time = time.time()
        while time.time() - exec_start_time < output_timeout:
            raw_text, lines = self.read_logs_since_offset(start_offset)
            if (
                completion_marker in raw_text
                or runtime_err_marker in raw_text
                or syntax_err_marker in raw_text
            ):
                break
            time.sleep(0.025)

        # Final read of logs
        raw_text, lines = self.read_logs_since_offset(start_offset)
        result["raw_output"] = raw_text
        result["logs"] = lines

        if runtime_err_marker in raw_text:
            result["status"] = "runtime_error"
            detail = self._extract_error_detail(raw_text, runtime_err_marker)
            result["error"] = f"Lua runtime error: {detail}" if detail else "Lua runtime error occurred during execution."
        elif syntax_err_marker in raw_text:
            result["status"] = "syntax_error"
            detail = self._extract_error_detail(raw_text, syntax_err_marker)
            result["error"] = f"Lua syntax error: {detail}" if detail else "Lua syntax error occurred during compilation."
        elif completion_marker in raw_text:
            result["status"] = "success"
            result["success"] = True
        else:
            result["status"] = "consumed_no_completion_marker"
            result["success"] = True

        return result

    def eval_expression(
        self,
        expression: str,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """
        Evaluate a Lua expression on the client and return structured JSON response.

        Flow:
        1. Resolve target account and response file: <Account>_Response.json.
        2. Remove any preexisting response file.
        3. Wrap expression in a Lua evaluation and serialization harness.
        4. Execute via execute_lua().
        5. Poll for <Account>_Response.json and return parsed results.
        """
        if not expression or not expression.strip():
            raise ValueError("Expression is empty or whitespace only.")

        account, info = self.get_primary_client(account_name, require_active=(account_name is None))
        response_file = self.workspace / f"{account}_Response.json"
        safe_remove_file(response_file)

        # Determine inner evaluation statement
        expr_clean = expression.strip()
        has_return = bool(re.search(r"\breturn\b", expr_clean))

        if has_return:
            inner_code = expr_clean
        else:
            statement_starters = (
                "local ", "if ", "while ", "for ", "repeat ", "do ", "break", "continue"
            )
            is_statement = (
                any(expr_clean.startswith(kw) for kw in statement_starters)
                or bool(
                    re.match(r"^[a-zA-Z_][a-zA-Z0-9_.]*\s*=\s*", expr_clean)
                    and not expr_clean.startswith("==")
                )
                or ("\n" in expr_clean or ";" in expr_clean)
            )

            if is_statement:
                inner_code = f"{expr_clean}\nreturn nil"
            else:
                inner_code = f"return {expr_clean}"

        # Lua evaluation harness with Instance/Vector3/CFrame serialization
        harness = f"""
local __HttpService = game:GetService("HttpService")
local __response_file = "{account}_Response.json"

local function __safe_serialize(val, depth)
    depth = depth or 0
    if depth > 4 then return tostring(val) end
    local t = typeof(val)
    if t == "number" or t == "string" or t == "boolean" then
        return val
    elseif t == "nil" then
        return nil
    elseif t == "Instance" then
        local name = pcall(function() return val.Name end) and val.Name or "<?>"
        local className = pcall(function() return val.ClassName end) and val.ClassName or "Instance"
        local fullName = pcall(function() return val:GetFullName() end) and val:GetFullName() or name
        return {{
            __type = "Instance",
            Name = name,
            ClassName = className,
            FullName = fullName
        }}
    elseif t == "Vector3" then
        return {{ __type = "Vector3", X = val.X, Y = val.Y, Z = val.Z }}
    elseif t == "Vector2" then
        return {{ __type = "Vector2", X = val.X, Y = val.Y }}
    elseif t == "CFrame" then
        return {{ __type = "CFrame", X = val.X, Y = val.Y, Z = val.Z }}
    elseif t == "Color3" then
        return {{ __type = "Color3", R = val.R, G = val.G, B = val.B, Hex = val:ToHex() }}
    elseif t == "UDim2" then
        return {{
            __type = "UDim2",
            X = {{ Scale = val.X.Scale, Offset = val.X.Offset }},
            Y = {{ Scale = val.Y.Scale, Offset = val.Y.Offset }}
        }}
    elseif t == "UDim" then
        return {{ __type = "UDim", Scale = val.Scale, Offset = val.Offset }}
    elseif t == "BrickColor" then
        return {{ __type = "BrickColor", Name = val.Name, Number = val.Number }}
    elseif t == "EnumItem" then
        return {{ __type = "EnumItem", Name = val.Name, Value = val.Value, EnumType = tostring(val.EnumType) }}
    elseif t == "table" then
        local out = {{}}
        local ok = pcall(function()
            for k, v in pairs(val) do
                out[tostring(k)] = __safe_serialize(v, depth + 1)
            end
        end)
        if not ok then
            return tostring(val)
        end
        return out
    else
        return tostring(val)
    end
end

local __eval_fn = function()
    {inner_code}
end

local __start_time = os.clock()
local __pack_res = table.pack(pcall(__eval_fn))
local __duration_ms = math.floor((os.clock() - __start_time) * 100000) / 100

local __ok = __pack_res[1]
local __raw_res
local __serialized_res
local __raw_type

if not __ok then
    __raw_res = __pack_res[2]
    __raw_type = typeof(__raw_res)
    __serialized_res = nil
elseif __pack_res.n <= 1 then
    __raw_res = nil
    __raw_type = "nil"
    __serialized_res = nil
elseif __pack_res.n == 2 then
    __raw_res = __pack_res[2]
    __raw_type = typeof(__raw_res)
    __serialized_res = __safe_serialize(__raw_res, 0)
else
    -- Multiple return values: serialize each
    __raw_type = "tuple"
    __serialized_res = {{}}
    for i = 2, __pack_res.n do
        table.insert(__serialized_res, __safe_serialize(__pack_res[i], 0))
    end
end

local __payload = {{
    success = __ok,
    raw_type = __raw_type,
    result = __serialized_res,
    error = not __ok and tostring(__raw_res) or nil,
    durationMs = __duration_ms,
    timestamp = os.time()
}}

local __write_ok, __write_err = pcall(function()
    if writefile then
        writefile(__response_file, __HttpService:JSONEncode(__payload))
    end
end)

if not __write_ok then
    pcall(function()
        local __fallback = {{
            success = false,
            error = "JSON encoding / write error: " .. tostring(__write_err),
            raw_type = __raw_type,
            result = tostring(__raw_res),
            timestamp = os.time()
        }}
        writefile(__response_file, __HttpService:JSONEncode(__fallback))
    end)
end
"""

        exec_res = self.execute_lua(
            lua_code=harness,
            account_name=account,
            consume_timeout=timeout,
            output_timeout=timeout,
        )

        result: Dict[str, Any] = {
            "account": account,
            "place_id": info.get("PlaceId"),
            "expression": expression,
            "success": False,
            "result": None,
            "raw_type": None,
            "error": None,
            "duration_ms": None,
            "timestamp": None,
        }

        # If execution itself failed before writing response
        if not exec_res.get("consumed"):
            result["error"] = exec_res.get("error", "Execution timed out waiting for consumption.")
            return result

        if exec_res.get("status") in ("syntax_error", "runtime_error") and not response_file.exists():
            result["error"] = exec_res.get("error")
            return result

        # Wait for response file to be written by the client
        poll_start = time.time()
        response_data: Optional[Dict[str, Any]] = None
        while time.time() - poll_start < timeout:
            if response_file.exists():
                try:
                    content = safe_read_text(response_file).strip()
                    if content:
                        parsed = json.loads(content)
                        if isinstance(parsed, dict) and "success" in parsed:
                            response_data = parsed
                            break
                except (json.JSONDecodeError, OSError):
                    pass
            time.sleep(0.025)

        if not response_data:
            result["error"] = (
                exec_res.get("error")
                or f"Timed out waiting for response in '{response_file.name}'."
            )
            return result

        result["success"] = response_data.get("success", False)
        result["result"] = response_data.get("result")
        result["raw_type"] = response_data.get("raw_type")
        result["error"] = response_data.get("error")
        result["duration_ms"] = response_data.get("durationMs")
        result["timestamp"] = response_data.get("timestamp")

        return result

    def rotate_logs(
        self, keep_lines: int = 200, archive: bool = True
    ) -> Dict[str, Any]:
        """
        Rotate RemoteExecute_Logs.txt to prevent unbounded growth.
        Optionally archives the old log and keeps the most recent keep_lines.
        """
        if not self.log_file.exists():
            return {"status": "no_log_file", "before_bytes": 0, "after_bytes": 0}

        before_bytes = self.log_file.stat().st_size
        recent_lines = self.tail_logs(num_lines=keep_lines) if keep_lines > 0 else []

        archive_path = None
        if archive and before_bytes > 0:
            timestamp = datetime.now().strftime("%Y%m%d_%H%M%S_%f")
            archive_path = self.workspace / f"RemoteExecute_Logs_{timestamp}.bak"
            counter = 1
            while archive_path.exists():
                archive_path = self.workspace / f"RemoteExecute_Logs_{timestamp}_{counter}.bak"
                counter += 1
            try:
                self.log_file.rename(archive_path)
            except OSError:
                import shutil
                shutil.copy2(self.log_file, archive_path)

        # Write recent retained lines back to log_file using safe write
        new_content = "\n".join(recent_lines) + ("\n" if recent_lines else "")
        safe_write_text(self.log_file, new_content, encoding="utf-8")
        after_bytes = self.log_file.stat().st_size

        return {
            "status": "success",
            "before_bytes": before_bytes,
            "after_bytes": after_bytes,
            "archive_path": str(archive_path) if archive_path else None,
            "retained_lines": len(recent_lines),
        }

    # ==========================================================================
    # Autoexec Management APIs
    # ==========================================================================

    @staticmethod
    def _parse_script_pragmas(file_path: Path) -> Dict[str, Any]:
        """Parse --!stage, --!priority, and --!name pragmas from script header."""
        meta = {
            "name": file_path.name,
            "stage": None,
            "priority": 0,
        }
        try:
            content = safe_read_text(file_path, encoding="utf-8")
            for line in content[:4000].splitlines():
                trimmed = line.strip()
                if trimmed.startswith("--!"):
                    m = re.match(r"^--!([a-zA-Z_]+)[:\s=]+(.+)$", trimmed)
                    if m:
                        pragma, val = m.group(1).lower(), m.group(2).strip()
                        if pragma == "stage":
                            norm_stage = val.lower().replace("_", "").replace(" ", "")
                            stages = {
                                "preinit": "PreInit",
                                "gameloaded": "GameLoaded",
                                "characterready": "CharacterReady",
                                "deferred": "Deferred",
                            }
                            if norm_stage in stages:
                                meta["stage"] = stages[norm_stage]
                        elif pragma == "priority":
                            try:
                                meta["priority"] = int(val)
                            except ValueError:
                                pass
                        elif pragma == "name":
                            meta["name"] = val
                elif trimmed and not trimmed.startswith("--"):
                    break
        except Exception:
            pass
        return meta

    def list_autoexec_scripts(self) -> Dict[str, Any]:
        """
        Discover and categorize all bootloader scripts inside workspace/autoexec/.
        Returns structured dictionary partitioned by execution stage and scope.
        """
        stages: Dict[str, List[Dict[str, Any]]] = {
            "PreInit": [],
            "GameLoaded": [],
            "CharacterReady": [],
            "Deferred": [],
            "Disabled": [],
        }

        if not self.autoexec_dir.exists():
            return {
                "workspace_autoexec": str(self.autoexec_dir),
                "stages": stages,
                "total_scripts": 0,
                "enabled_count": 0,
                "disabled_count": 0,
            }

        valid_exts = {".lua", ".txt", ".luau"}

        for root, dirs, files in os.walk(self.autoexec_dir):
            root_path = Path(root)
            rel_dir = root_path.relative_to(self.autoexec_dir)
            parts = rel_dir.parts

            # Check if directory is an ignored or disabled folder
            is_folder_disabled = any(
                p.lower() in ("off", "disabled", ".ignore") or p.startswith("_") or p.startswith(".")
                for p in parts
            )

            # Determine scope from directory path
            if len(parts) == 0:
                dir_scope = "Universal"
                default_stage = "GameLoaded"
            else:
                top_part = parts[0]
                if top_part.lower() == "nodelay":
                    dir_scope = "Universal"
                    default_stage = "PreInit"
                elif top_part.lower() in ("universal", "common", "shared"):
                    dir_scope = "Universal"
                    default_stage = "PreInit" if len(parts) > 1 and parts[1].lower() == "nodelay" else "GameLoaded"
                else:
                    dir_scope = f"Scope: {top_part}"
                    default_stage = "PreInit" if len(parts) > 1 and parts[1].lower() == "nodelay" else "GameLoaded"

            for file_name in files:
                file_path = root_path / file_name
                lower_name = file_name.lower()

                # Check if disabled
                is_file_disabled = (
                    lower_name.endswith(".off")
                    or lower_name.endswith(".disabled")
                    or lower_name.endswith(".bak")
                    or lower_name.endswith(".tmp")
                )

                # Check if it is a script
                base_name = file_name
                if is_file_disabled:
                    for sfx in (".off", ".disabled", ".bak", ".tmp"):
                        if lower_name.endswith(sfx):
                            base_name = file_name[:-len(sfx)]
                            break

                ext = Path(base_name).suffix.lower()
                if ext not in valid_exts:
                    continue

                # Parse pragmas
                meta = self._parse_script_pragmas(file_path)
                assigned_stage = meta["stage"] or default_stage
                is_disabled = is_folder_disabled or is_file_disabled

                script_info = {
                    "name": meta["name"],
                    "file_name": file_name,
                    "stage": assigned_stage,
                    "priority": meta["priority"],
                    "scope": dir_scope,
                    "is_enabled": not is_disabled,
                    "relative_path": str(file_path.relative_to(self.autoexec_dir)),
                    "absolute_path": str(file_path),
                    "size_bytes": file_path.stat().st_size,
                }

                if is_disabled:
                    stages["Disabled"].append(script_info)
                else:
                    stages[assigned_stage].append(script_info)

        # Sort each stage by priority descending, then alphabetical
        for stage_name, scripts in stages.items():
            scripts.sort(key=lambda s: (-s["priority"], s["name"].lower()))

        enabled_count = sum(len(stages[s]) for s in ("PreInit", "GameLoaded", "CharacterReady", "Deferred"))
        disabled_count = len(stages["Disabled"])

        return {
            "workspace_autoexec": str(self.autoexec_dir),
            "stages": stages,
            "total_scripts": enabled_count + disabled_count,
            "enabled_count": enabled_count,
            "disabled_count": disabled_count,
        }

    def toggle_autoexec_script(self, script_target: str) -> Dict[str, Any]:
        """
        Toggle an autoexec script between enabled and disabled (.off extension).
        script_target can be a filename, relative path, or absolute path.
        """
        if not self.autoexec_dir.exists():
            raise FileNotFoundError(f"Autoexec directory '{self.autoexec_dir}' does not exist.")

        target_path: Optional[Path] = None

        # 1. Check if direct path exists
        cand = Path(script_target)
        if cand.is_absolute() and cand.exists():
            target_path = cand
        elif (self.autoexec_dir / script_target).exists():
            target_path = self.autoexec_dir / script_target

        # 2. Search recursively in autoexec directory
        if not target_path:
            lower_target = script_target.lower()
            matches = []
            for p in self.autoexec_dir.rglob("*"):
                if p.is_file():
                    name_lower = p.name.lower()
                    base_name = name_lower[:-4] if name_lower.endswith(".off") else name_lower
                    base_stem = Path(base_name).stem.lower()
                    if name_lower == lower_target or base_name == lower_target or base_stem == lower_target:
                        matches.append(p)
                    elif lower_target in name_lower or lower_target in base_stem:
                        matches.append(p)

            if matches:
                # Prefer exact name or exact base_name match first
                exact = [
                    m for m in matches
                    if m.name.lower() == lower_target
                    or (m.name.lower().endswith(".off") and m.name.lower()[:-4] == lower_target)
                ]
                target_path = exact[0] if exact else matches[0]

        if not target_path or not target_path.exists():
            raise FileNotFoundError(f"No autoexec script found matching '{script_target}'.")

        # Perform toggle
        if target_path.name.lower().endswith(".off"):
            new_name = target_path.name[:-4]
            new_path = target_path.parent / new_name
            safe_rename_file(target_path, new_path)
            action = "enabled"
        else:
            new_name = target_path.name + ".off"
            new_path = target_path.parent / new_name
            safe_rename_file(target_path, new_path)
            action = "disabled"

        return {
            "status": "success",
            "action": action,
            "script_name": new_name,
            "old_path": str(target_path),
            "new_path": str(new_path),
        }

    def deploy_autoexec_script(
        self,
        source_file: Path,
        stage: Optional[str] = None,
        scope: Optional[str] = None,
        place_id: Optional[int] = None,
        priority: Optional[int] = None,
        name: Optional[str] = None,
    ) -> Dict[str, Any]:
        """
        Deploy a script into workspace/autoexec/ with optional stage, priority, and pragma headers.
        """
        source = Path(source_file)
        if not source.exists():
            raise FileNotFoundError(f"Source script not found: '{source}'")

        code = safe_read_text(source)

        # Build pragmas to prepend if explicitly provided
        headers = []
        if stage:
            headers.append(f"--!stage {stage}")
        if priority is not None:
            headers.append(f"--!priority {priority}")
        if name:
            headers.append(f"--!name {name}")

        if headers:
            payload = "\n".join(headers) + "\n\n" + code
        else:
            payload = code

        # Resolve destination directory
        dest_dir = self.autoexec_dir
        if place_id:
            place_folder = None
            if self.autoexec_dir.exists():
                for sub in self.autoexec_dir.iterdir():
                    if sub.is_dir() and (sub.name == str(place_id) or sub.name.startswith(f"{place_id} - ")):
                        place_folder = sub
                        break
            base_place = place_folder if place_folder else self.autoexec_dir / str(place_id)
            if stage == "PreInit" or (scope and scope.lower() == "nodelay"):
                dest_dir = base_place / "nodelay"
            else:
                dest_dir = base_place
        elif stage == "PreInit" or (scope and scope.lower() == "nodelay"):
            dest_dir = self.autoexec_dir / "nodelay"
        elif scope and scope.lower() not in ("universal", "root"):
            dest_dir = self.autoexec_dir / scope

        dest_file = dest_dir / source.name
        safe_write_text(dest_file, payload, encoding="utf-8")

        return {
            "status": "success",
            "source": str(source),
            "destination": str(dest_file),
            "stage": stage,
            "scope": str(dest_dir.relative_to(self.workspace)),
            "bytes": dest_file.stat().st_size,
        }

    # ==========================================================================
    # RunService Virtual Scheduler APIs
    # ==========================================================================

    def get_scheduler_profile(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
        use_rpc: bool = True,
    ) -> Dict[str, Any]:
        """
        Retrieve live performance profile from Virtual Scheduler.
        First attempts live RPC via eval_expression(), falling back to
        workspace/Scheduler_Profile.json if RPC fails or client is offline.
        """
        # 1. Attempt RPC query if requested
        if use_rpc:
            try:
                rpc_code = "return getgenv().GetSchedulerProfile and getgenv().GetSchedulerProfile() or nil"
                eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
                if eval_res.get("success") and isinstance(eval_res.get("result"), dict):
                    profile = eval_res["result"]
                    if isinstance(profile.get("tasks"), dict):
                        profile["tasks"] = list(profile["tasks"].values())
                    elif not isinstance(profile.get("tasks"), list):
                        profile["tasks"] = []
                    return profile
            except Exception:
                pass

        # 2. Fallback to reading workspace/Scheduler_Profile.json
        if self.scheduler_profile_file.exists():
            try:
                content = safe_read_text(self.scheduler_profile_file)
                if content.strip():
                    data = json.loads(content)
                    if isinstance(data, dict):
                        if isinstance(data.get("tasks"), dict):
                            data["tasks"] = list(data["tasks"].values())
                        elif not isinstance(data.get("tasks"), list):
                            data["tasks"] = []
                        return data
            except Exception:
                pass

        raise RuntimeError(
            "Unable to retrieve scheduler profile. Ensure Roblox is running with "
            "VirtualScheduler loaded or Scheduler_Profile.json exists in workspace."
        )

    def unload_all_tasks(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """
        Trigger UnloadAllTasks() in live client via RPC to immediately disconnect all
        registered tasks across all RunService events.
        """
        rpc_code = (
            "if getgenv().UnloadAllTasks then "
            "return getgenv().UnloadAllTasks() "
            "else "
            "return { success = false, error = 'UnloadAllTasks is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate UnloadAllTasks RPC"),
                "account": account_name or eval_res.get("account"),
                "unloaded": 0,
                "tasks": [],
            }

        res = eval_res.get("result", {})
        if not isinstance(res, dict):
            return {
                "success": False,
                "error": f"Unexpected response from UnloadAllTasks: {res}",
                "account": account_name or eval_res.get("account"),
                "unloaded": 0,
                "tasks": [],
            }

        tasks_raw = res.get("tasks", [])
        if isinstance(tasks_raw, dict):
            tasks_list = list(tasks_raw.values())
        elif isinstance(tasks_raw, list):
            tasks_list = tasks_raw
        else:
            tasks_list = []

        return {
            "success": res.get("success", False),
            "unloaded": res.get("unloaded", 0),
            "tasks": tasks_list,
            "error": res.get("error"),
            "account": account_name or eval_res.get("account"),
            "timestamp": res.get("timestamp"),
        }

    def set_task_paused(
        self,
        task_id: str,
        paused: bool,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Pause or resume an individual task in Virtual Scheduler via RPC."""
        clean_id = task_id.replace("'", "\\'")
        rpc_code = (
            "if getgenv().SetSchedulerTaskPaused then "
            f"local ok, state = getgenv().SetSchedulerTaskPaused('{clean_id}', {str(paused).lower()}) "
            f"return {{ success = ok, task_id = '{clean_id}', paused = state }} "
            "else "
            "return { success = false, error = 'SetSchedulerTaskPaused is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetSchedulerTaskPaused RPC"),
                "account": account_name or eval_res.get("account"),
                "task_id": task_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "task_id": res.get("task_id", task_id),
                "paused": res.get("paused", paused),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def kill_task(
        self,
        task_id: str,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Kill / disconnect an individual task in Virtual Scheduler via RPC."""
        clean_id = task_id.replace("'", "\\'")
        rpc_code = (
            "if getgenv().KillSchedulerTask then "
            f"local ok = getgenv().KillSchedulerTask('{clean_id}') "
            f"return {{ success = ok, task_id = '{clean_id}' }} "
            "else "
            "return { success = false, error = 'KillSchedulerTask is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate KillSchedulerTask RPC"),
                "account": account_name or eval_res.get("account"),
                "task_id": task_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "task_id": res.get("task_id", task_id),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def set_task_priority(
        self,
        task_id: str,
        priority: str,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Change priority of an individual task in Virtual Scheduler via RPC."""
        clean_id = task_id.replace("'", "\\'")
        clean_pri = priority.replace("'", "\\'")
        rpc_code = (
            "if getgenv().SetSchedulerTaskPriority then "
            f"local ok, prio = getgenv().SetSchedulerTaskPriority('{clean_id}', '{clean_pri}') "
            f"return {{ success = ok, task_id = '{clean_id}', priority = prio }} "
            "else "
            "return { success = false, error = 'SetSchedulerTaskPriority is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetSchedulerTaskPriority RPC"),
                "account": account_name or eval_res.get("account"),
                "task_id": task_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "task_id": res.get("task_id", task_id),
                "priority": res.get("priority", priority),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def toggle_task_manager_hud(
        self,
        state: Optional[bool] = None,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Toggle or set the in-game Kernel Task Manager HUD via RPC."""
        state_arg = "nil" if state is None else str(state).lower()
        rpc_code = (
            "if getgenv().ToggleTaskManagerHUD then "
            f"getgenv().ToggleTaskManagerHUD({state_arg}) "
            "local isOpen = getgenv()._KernelTaskManagerGui and getgenv()._KernelTaskManagerGui.Enabled or false "
            "return { success = true, open = isOpen } "
            "else "
            "return { success = false, error = 'ToggleTaskManagerHUD is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate ToggleTaskManagerHUD RPC"),
                "account": account_name or eval_res.get("account"),
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "open": res.get("open", False),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def set_task_locked(
        self,
        task_id: str,
        locked: bool,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Lock or unlock an individual task priority against dynamic auto-throttling via RPC."""
        clean_id = task_id.replace("'", "\\'")
        rpc_code = (
            "if getgenv().SetSchedulerTaskLocked then "
            f"local ok, state = getgenv().SetSchedulerTaskLocked('{clean_id}', {str(locked).lower()}) "
            f"return {{ success = ok, task_id = '{clean_id}', locked = state }} "
            "else "
            "return { success = false, error = 'SetSchedulerTaskLocked is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetSchedulerTaskLocked RPC"),
                "account": account_name or eval_res.get("account"),
                "task_id": task_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "task_id": res.get("task_id", task_id),
                "locked": res.get("locked", locked),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def set_global_force_mode(
        self,
        mode: Optional[str],
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Set global priority override force mode ('High', 'Medium', 'Low', or 'Off') via RPC."""
        mode_val = f"'{mode}'" if mode and mode.lower() != "off" else "nil"
        rpc_code = (
            "if getgenv().SetGlobalPriorityOverride then "
            f"local ok, activeMode = getgenv().SetGlobalPriorityOverride({mode_val}) "
            f"return {{ success = ok, mode = activeMode }} "
            "else "
            "return { success = false, error = 'SetGlobalPriorityOverride is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetGlobalPriorityOverride RPC"),
                "account": account_name or eval_res.get("account"),
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "mode": res.get("mode", mode or "Off"),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def ingest_tasks(
        self,
        filter_pattern: Optional[str] = None,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Trigger native engine RunService connection ingestion into Virtual Scheduler via RPC."""
        filter_val = f"'{filter_pattern}'" if filter_pattern else "nil"
        rpc_code = (
            "if getgenv().IngestEngineTasks then "
            f"local count = getgenv().IngestEngineTasks({filter_val}) "
            "return { success = true, ingested = count } "
            "else "
            "return { success = false, error = 'IngestEngineTasks is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate IngestEngineTasks RPC"),
                "account": account_name or eval_res.get("account"),
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "ingested": res.get("ingested", 0),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def get_network_profile(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
        use_rpc: bool = True,
    ) -> Dict[str, Any]:
        """
        Retrieve live outbound network QoS telemetry.
        First attempts RPC via GetNetworkProfile(), falling back to
        the 'network' key in workspace/Scheduler_Profile.json.
        """
        if use_rpc:
            try:
                rpc_code = "return getgenv().GetNetworkProfile and getgenv().GetNetworkProfile() or nil"
                eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
                if eval_res.get("success") and isinstance(eval_res.get("result"), dict):
                    profile = eval_res["result"]
                    if isinstance(profile.get("remotes"), dict):
                        profile["remotes"] = list(profile["remotes"].values())
                    elif not isinstance(profile.get("remotes"), list):
                        profile["remotes"] = []
                    return profile
            except Exception:
                pass

        # Fallback to reading workspace/Scheduler_Profile.json
        if self.scheduler_profile_file.exists():
            try:
                content = safe_read_text(self.scheduler_profile_file)
                if content.strip():
                    data = json.loads(content)
                    if isinstance(data, dict) and "network" in data and isinstance(data["network"], dict):
                        net_data = data["network"]
                        if isinstance(net_data.get("remotes"), dict):
                            net_data["remotes"] = list(net_data["remotes"].values())
                        elif not isinstance(net_data.get("remotes"), list):
                            net_data["remotes"] = []
                        return net_data
            except Exception:
                pass

        raise RuntimeError(
            "Unable to retrieve network profile. Ensure Roblox is running with "
            "VirtualScheduler loaded or Scheduler_Profile.json contains network telemetry."
        )

    def get_memory_profile(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
        use_rpc: bool = True,
    ) -> Dict[str, Any]:
        """
        Retrieve live Luau heap & allocations telemetry.
        First attempts RPC via GetMemoryProfile(), falling back to
        the 'memory' key in workspace/Scheduler_Profile.json.
        """
        if use_rpc:
            try:
                rpc_code = "return getgenv().GetMemoryProfile and getgenv().GetMemoryProfile() or nil"
                eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
                if eval_res.get("success") and isinstance(eval_res.get("result"), dict):
                    profile = eval_res["result"]
                    if isinstance(profile.get("allocators"), dict):
                        profile["allocators"] = list(profile["allocators"].values())
                    elif not isinstance(profile.get("allocators"), list):
                        profile["allocators"] = []
                    return profile
            except Exception:
                pass

        # Fallback to reading workspace/Scheduler_Profile.json
        if self.scheduler_profile_file.exists():
            try:
                content = safe_read_text(self.scheduler_profile_file)
                if content.strip():
                    data = json.loads(content)
                    if isinstance(data, dict) and "memory" in data and isinstance(data["memory"], dict):
                        mem_data = data["memory"]
                        if isinstance(mem_data.get("allocators"), dict):
                            mem_data["allocators"] = list(mem_data["allocators"].values())
                        elif not isinstance(mem_data.get("allocators"), list):
                            mem_data["allocators"] = []
                        return mem_data
            except Exception:
                pass

        raise RuntimeError(
            "Unable to retrieve memory profile. Ensure Roblox is running with "
            "VirtualScheduler loaded or Scheduler_Profile.json contains memory telemetry."
        )

    def set_network_muted(
        self,
        muted: bool,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Master mute switch to drop or allow outbound executor remote calls via RPC."""
        rpc_code = (
            "if getgenv().SetNetworkMuted then "
            f"local state = getgenv().SetNetworkMuted({str(muted).lower()}) "
            f"return {{ success = true, muted = (state == true) }} "
            "else "
            "return { success = false, error = 'SetNetworkMuted is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetNetworkMuted RPC"),
                "account": account_name or eval_res.get("account"),
                "muted": muted,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "muted": res.get("muted", muted),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def purge_orphan_drawings(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Purge all active orphan Drawing objects via RPC."""
        rpc_code = (
            "if getgenv().PurgeOrphanDrawings then "
            "return getgenv().PurgeOrphanDrawings() "
            "else "
            "return { success = false, error = 'PurgeOrphanDrawings is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate PurgeOrphanDrawings RPC"),
                "account": account_name or eval_res.get("account"),
                "purged": 0,
                "remaining": 0,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "purged": res.get("purged", 0),
                "remaining": res.get("remaining", 0),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def trigger_full_gc(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Trigger complete Luau garbage collection cycles via RPC."""
        rpc_code = (
            "if getgenv().TriggerFullGC then "
            "return getgenv().TriggerFullGC() "
            "else "
            "return { success = false, error = 'TriggerFullGC is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate TriggerFullGC RPC"),
                "account": account_name or eval_res.get("account"),
                "freedMb": 0.0,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "beforeMb": res.get("beforeMb", 0.0),
                "afterMb": res.get("afterMb", 0.0),
                "freedMb": res.get("freedMb", 0.0),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def clear_memory_registry(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Clear memory allocation registry and reset instance counters via RPC."""
        rpc_code = (
            "if getgenv().ClearMemoryRegistry then "
            "return { success = getgenv().ClearMemoryRegistry() == true } "
            "else "
            "return { success = false, error = 'ClearMemoryRegistry is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate ClearMemoryRegistry RPC"),
                "account": account_name or eval_res.get("account"),
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def get_loop_profile(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
        use_rpc: bool = True,
    ) -> Dict[str, Any]:
        """
        Retrieve live performance profile from Loop Governor.
        First attempts live RPC via eval_expression(), falling back to
        workspace/Scheduler_Profile.json if RPC fails or client is offline.
        """
        # 1. Attempt RPC query if requested
        if use_rpc:
            try:
                rpc_code = "return getgenv().GetLoopProfile and getgenv().GetLoopProfile() or nil"
                eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
                if eval_res.get("success") and isinstance(eval_res.get("result"), dict):
                    profile = eval_res["result"]
                    if isinstance(profile.get("loops"), dict):
                        profile["loops"] = list(profile["loops"].values())
                    elif not isinstance(profile.get("loops"), list):
                        profile["loops"] = []
                    return profile
            except Exception:
                pass

        # 2. Fallback to reading workspace/Scheduler_Profile.json
        if self.scheduler_profile_file.exists():
            try:
                content = safe_read_text(self.scheduler_profile_file)
                if content.strip():
                    data = json.loads(content)
                    if isinstance(data, dict):
                        loops_data = data.get("loops")
                        if isinstance(loops_data, dict):
                            loops_list = list(loops_data.values())
                        elif isinstance(loops_data, list):
                            loops_list = loops_data
                        else:
                            loops_list = []
                        return {
                            "account": data.get("account", "Unknown"),
                            "placeId": data.get("placeId"),
                            "loops": loops_list,
                            "totalLoops": data.get("totalLoops", len(loops_list)),
                            "activeLoops": data.get("totalActiveLoops", 0),
                            "totalLoopCpuMs": data.get("totalLoopCpuMs", 0.0),
                            "pausedAll": data.get("pausedAll", False),
                        }
            except Exception:
                pass

        raise RuntimeError(
            "Unable to retrieve loop profile. Ensure Roblox is running with "
            "KernelTaskManager loaded or Scheduler_Profile.json exists in workspace."
        )

    def set_loop_paused(
        self,
        loop_id: str,
        paused: bool,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Pause or resume an individual loop in Loop Governor via RPC."""
        clean_id = loop_id.replace("'", "\\'")
        rpc_code = (
            "if getgenv().SetLoopPaused then "
            f"local ok = getgenv().SetLoopPaused('{clean_id}', {str(paused).lower()}) "
            f"return {{ success = (ok == true), loop_id = '{clean_id}', paused = {str(paused).lower()} }} "
            "else "
            "return { success = false, error = 'SetLoopPaused is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetLoopPaused RPC"),
                "account": account_name or eval_res.get("account"),
                "loop_id": loop_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "loop_id": res.get("loop_id", loop_id),
                "paused": res.get("paused", paused),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def set_loop_frequency(
        self,
        loop_id: str,
        hz: int,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Throttle / clamp an individual loop's target frequency (Hz) via RPC."""
        clean_id = loop_id.replace("'", "\\'")
        hz_arg = "nil" if hz <= 0 else str(hz)
        rpc_code = (
            "if getgenv().SetLoopFrequency then "
            f"local ok = getgenv().SetLoopFrequency('{clean_id}', {hz_arg}) "
            f"return {{ success = (ok == true), loop_id = '{clean_id}', hz = {hz} }} "
            "else "
            "return { success = false, error = 'SetLoopFrequency is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetLoopFrequency RPC"),
                "account": account_name or eval_res.get("account"),
                "loop_id": loop_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "loop_id": res.get("loop_id", loop_id),
                "hz": res.get("hz", hz),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def set_loop_locked(
        self,
        loop_id: str,
        locked: bool,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Lock or unlock a loop's frequency against autonomous auto-throttling via RPC."""
        clean_id = loop_id.replace("'", "\\'")
        rpc_code = (
            "if getgenv().SetLoopLocked then "
            f"local ok = getgenv().SetLoopLocked('{clean_id}', {str(locked).lower()}) "
            f"return {{ success = (ok == true), loop_id = '{clean_id}', locked = {str(locked).lower()} }} "
            "else "
            "return { success = false, error = 'SetLoopLocked is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate SetLoopLocked RPC"),
                "account": account_name or eval_res.get("account"),
                "loop_id": loop_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "loop_id": res.get("loop_id", loop_id),
                "locked": res.get("locked", locked),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def kill_loop(
        self,
        loop_id: str,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Kill / terminate an active loop thread via coroutine.close() RPC."""
        clean_id = loop_id.replace("'", "\\'")
        rpc_code = (
            "if getgenv().KillLoop then "
            f"local ok = getgenv().KillLoop('{clean_id}') "
            f"return {{ success = (ok == true), loop_id = '{clean_id}' }} "
            "else "
            "return { success = false, error = 'KillLoop is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate KillLoop RPC"),
                "account": account_name or eval_res.get("account"),
                "loop_id": loop_id,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "loop_id": res.get("loop_id", loop_id),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def pause_all_loops(
        self,
        paused: bool = True,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Pause or resume all intercepted while/repeat loops via RPC."""
        rpc_code = (
            "if getgenv().PauseAllLoops then "
            f"local state = getgenv().PauseAllLoops({str(paused).lower()}) "
            f"return {{ success = true, paused = state }} "
            "else "
            "return { success = false, error = 'PauseAllLoops is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate PauseAllLoops RPC"),
                "account": account_name or eval_res.get("account"),
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "paused": res.get("paused", paused),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def kill_all_loops(
        self,
        account_name: Optional[str] = None,
        timeout: float = 10.0,
    ) -> Dict[str, Any]:
        """Terminate all intercepted while/repeat loops via coroutine.close() RPC."""
        rpc_code = (
            "if getgenv().KillAllLoops then "
            "local killed = getgenv().KillAllLoops() "
            "return { success = true, killed = killed } "
            "else "
            "return { success = false, error = 'KillAllLoops is not defined in global environment' } "
            "end"
        )
        eval_res = self.eval_expression(rpc_code, account_name=account_name, timeout=timeout)
        if not eval_res.get("success"):
            return {
                "success": False,
                "error": eval_res.get("error", "Failed to evaluate KillAllLoops RPC"),
                "account": account_name or eval_res.get("account"),
                "killed": 0,
            }
        res = eval_res.get("result", {})
        if isinstance(res, dict):
            return {
                "success": res.get("success", False),
                "killed": res.get("killed", 0),
                "error": res.get("error"),
                "account": account_name or eval_res.get("account"),
            }
        return {"success": False, "error": f"Unexpected response: {res}", "account": account_name}

    def get_auto_update(
        self,
        account_name: Optional[str] = None,
        timeout: float = 3.0,
    ) -> Dict[str, Any]:
        """Read auto_update status from Omni_Ledger.json and optionally sync with live client."""
        auto_update = False
        ledger_data: Dict[str, Any] = {}
        if self.ledger_file.exists():
            try:
                content = safe_read_text(self.ledger_file).strip()
                if content:
                    ledger_data = json.loads(content)
                    auto_update = bool(ledger_data.get("auto_update", False))
            except Exception as e:
                return {
                    "success": False,
                    "error": f"Failed to read ledger: {e}",
                    "ledger_file": str(self.ledger_file),
                }

        in_game: Optional[bool] = None
        target_account: Optional[str] = None
        try:
            primary_acc, _ = self.get_primary_client(account_name=account_name, require_active=(account_name is None))
            target_account = primary_acc
            rpc_code = (
                "if getgenv().GetOmniAutoUpdate then "
                "return { success = true, auto_update = getgenv().GetOmniAutoUpdate() } "
                "elseif getgenv()._OmniAutoUpdate ~= nil then "
                "return { success = true, auto_update = getgenv()._OmniAutoUpdate } "
                "else "
                "return { success = false } "
                "end"
            )
            eval_res = self.eval_expression(rpc_code, account_name=primary_acc, timeout=timeout)
            if eval_res.get("success"):
                res_obj = eval_res.get("result")
                if isinstance(res_obj, dict) and "auto_update" in res_obj:
                    in_game = bool(res_obj["auto_update"])
        except Exception:
            pass

        return {
            "success": True,
            "auto_update": auto_update,
            "in_game": in_game,
            "account": target_account,
            "ledger_file": str(self.ledger_file),
        }

    def set_auto_update(
        self,
        enabled: bool,
        account_name: Optional[str] = None,
        timeout: float = 5.0,
    ) -> Dict[str, Any]:
        """Set auto_update setting in Omni_Ledger.json and broadcast to live client if active."""
        ledger_data: Dict[str, Any] = {
            "version": "1.0.0",
            "components": {},
            "auto_update": enabled,
        }
        if self.ledger_file.exists():
            try:
                content = safe_read_text(self.ledger_file).strip()
                if content:
                    parsed = json.loads(content)
                    if isinstance(parsed, dict):
                        ledger_data = parsed
            except Exception:
                pass

        ledger_data["auto_update"] = enabled
        try:
            safe_write_text(self.ledger_file, json.dumps(ledger_data, indent=2))
        except Exception as e:
            return {
                "success": False,
                "error": f"Failed to write ledger file '{self.ledger_file}': {e}",
                "auto_update": enabled,
                "ledger_file": str(self.ledger_file),
            }

        synced_client = False
        target_account: Optional[str] = None
        try:
            primary_acc, _ = self.get_primary_client(account_name=account_name, require_active=(account_name is None))
            target_account = primary_acc
            val_str = "true" if enabled else "false"
            rpc_code = (
                f"local val = {val_str} "
                "if getgenv().SetOmniAutoUpdate then "
                "getgenv().SetOmniAutoUpdate(val) "
                "else "
                "getgenv()._OmniAutoUpdate = val "
                "end "
                "return { success = true, auto_update = val }"
            )
            eval_res = self.eval_expression(rpc_code, account_name=primary_acc, timeout=timeout)
            if eval_res.get("success"):
                synced_client = True
        except Exception:
            pass

        return {
            "success": True,
            "auto_update": enabled,
            "synced_client": synced_client,
            "account": target_account,
            "ledger_file": str(self.ledger_file),
        }

    def get_trusted_urls(self) -> Dict[str, Any]:
        """Read and return Omni_TrustedUrls.json trust records."""
        if not self.trusted_urls_file.exists():
            return {"version": 1, "urls": {}, "hashes": {}}
        try:
            content = safe_read_text(self.trusted_urls_file).strip()
            if not content:
                return {"version": 1, "urls": {}, "hashes": {}}
            data = json.loads(content)
            if isinstance(data, dict):
                return {
                    "version": data.get("version", 1),
                    "urls": data.get("urls", {}),
                    "hashes": data.get("hashes", {}),
                }
        except Exception as e:
            return {"error": f"Failed reading trusted URLs ledger: {e}", "urls": {}, "hashes": {}}
        return {"version": 1, "urls": {}, "hashes": {}}

    def set_url_auto_update(
        self,
        target_pattern: str,
        enabled: bool,
        account_name: Optional[str] = None,
        timeout: float = 5.0,
    ) -> Dict[str, Any]:
        """Toggle per-script auto_update policy for an authorized URL."""
        data = self.get_trusted_urls()
        urls = data.get("urls", {})
        matched_url = None
        for u in urls:
            if target_pattern.lower() in u.lower():
                matched_url = u
                break
        if not matched_url:
            return {
                "success": False,
                "error": f"No authorized URL found matching pattern: '{target_pattern}'",
            }

        urls[matched_url]["auto_update"] = enabled
        data["urls"] = urls
        try:
            safe_write_text(self.trusted_urls_file, json.dumps(data, indent=2))
        except Exception as e:
            return {"success": False, "error": f"Failed to save ledger: {e}"}

        synced_client = False
        try:
            primary_acc, _ = self.get_primary_client(account_name=account_name, require_active=(account_name is None))
            val_str = "true" if enabled else "false"
            rpc_code = (
                f"if getgenv().SetOmniUrlAutoUpdate then "
                f"return {{ success = getgenv().SetOmniUrlAutoUpdate('{matched_url}', {val_str}) }} "
                f"else return {{ success = false }} end"
            )
            eval_res = self.eval_expression(rpc_code, account_name=primary_acc, timeout=timeout)
            if eval_res.get("success"):
                synced_client = True
        except Exception:
            pass

        return {
            "success": True,
            "url": matched_url,
            "auto_update": enabled,
            "synced_client": synced_client,
        }

    def revoke_url_trust(
        self,
        target_pattern: str,
        account_name: Optional[str] = None,
        timeout: float = 5.0,
    ) -> Dict[str, Any]:
        """Revoke trust for an authorized script URL or content hash."""
        data = self.get_trusted_urls()
        urls = data.get("urls", {})
        hashes = data.get("hashes", {})
        matched_url = None
        for u in urls:
            if target_pattern.lower() in u.lower():
                matched_url = u
                break

        if matched_url:
            h = urls[matched_url].get("hash")
            del urls[matched_url]
            if h and h in hashes:
                del hashes[h]
            data["urls"] = urls
            data["hashes"] = hashes
            safe_write_text(self.trusted_urls_file, json.dumps(data, indent=2))
            try:
                primary_acc, _ = self.get_primary_client(account_name=account_name, require_active=(account_name is None))
                rpc_code = (
                    f"if getgenv().RevokeOmniUrlTrust then "
                    f"return {{ success = getgenv().RevokeOmniUrlTrust('{matched_url}') }} "
                    f"else return {{ success = false }} end"
                )
                self.eval_expression(rpc_code, account_name=primary_acc, timeout=timeout)
            except Exception:
                pass
            return {"success": True, "revoked_type": "url", "target": matched_url}

        pat_lower = target_pattern.lower()
        if pat_lower in hashes:
            del hashes[pat_lower]
            data["hashes"] = hashes
            safe_write_text(self.trusted_urls_file, json.dumps(data, indent=2))
            return {"success": True, "revoked_type": "hash", "target": pat_lower}

        return {
            "success": False,
            "error": f"No authorized URL or hash found matching: '{target_pattern}'",
        }

    # --------------------------------------------------------------------------
    # Live Telemetry State & Black-Box Event Stream (<Account>_State.json / _Events.jsonl)
    # --------------------------------------------------------------------------

    def get_events(
        self,
        account_name: Optional[str] = None,
        tail: int = 40,
        event_type: Optional[str] = None,
    ) -> Tuple[str, List[Dict[str, Any]]]:
        """
        Read structured black-box events from <Account>_Events.jsonl.
        Supports filtering by event_type substring (e.g. 'CHAT', 'ERROR', 'PROMPT').
        """
        acc, _ = self.get_primary_client(account_name=account_name, require_active=False)
        events_file = self.workspace / f"{acc}_Events.jsonl"
        if not events_file.exists():
            return acc, []

        try:
            raw = safe_read_text(events_file)
        except Exception:
            return acc, []

        pat = event_type.upper() if event_type else None
        parsed: List[Dict[str, Any]] = []
        for line in raw.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
                if isinstance(ev, dict):
                    if pat and pat not in str(ev.get("type", "")).upper():
                        continue
                    parsed.append(ev)
            except Exception:
                continue

        if tail and tail > 0:
            parsed = parsed[-tail:]
        return acc, parsed

    def get_live_context(
        self,
        account_name: Optional[str] = None,
        events_tail: int = 25,
        event_type: Optional[str] = None,
    ) -> Dict[str, Any]:
        """
        Read <Account>_State.json and recent <Account>_Events.jsonl directly from disk (<5ms).
        """
        acc, client_info = self.get_primary_client(account_name=account_name, require_active=False)
        state_file = self.workspace / f"{acc}_State.json"
        state_data: Optional[Dict[str, Any]] = None

        if state_file.exists():
            try:
                raw_state = safe_read_text(state_file).strip()
                if raw_state:
                    state_data = json.loads(raw_state)
            except Exception:
                state_data = None

        _, events = self.get_events(account_name=acc, tail=events_tail, event_type=event_type)

        return {
            "success": True,
            "account": acc,
            "is_active": bool(client_info.get("is_active")),
            "age_seconds": client_info.get("age_seconds"),
            "registry": client_info,
            "state": state_data,
            "recent_events": events,
        }

    def stream_events(
        self,
        account_name: Optional[str] = None,
        event_type: Optional[str] = None,
        poll_interval: float = 0.25,
        history: int = 15,
    ) -> None:
        """Continuously stream structured events from <Account>_Events.jsonl."""
        acc, recent = self.get_events(account_name=account_name, tail=history, event_type=event_type)
        for ev in recent:
            print(f"[{ev.get('ts', '')}] [{ev.get('type', 'EVENT'):<16}] {ev.get('summary', '')}")

        events_file = self.workspace / f"{acc}_Events.jsonl"
        offset = events_file.stat().st_size if events_file.exists() else 0
        pat = event_type.upper() if event_type else None

        try:
            while True:
                if events_file.exists():
                    cur_size = events_file.stat().st_size
                    if cur_size < offset:
                        offset = 0
                    if cur_size > offset:
                        with open(events_file, "rb") as f:
                            f.seek(offset)
                            chunk = f.read()
                        offset += len(chunk)
                        for line in chunk.decode("utf-8", errors="replace").splitlines():
                            line = line.strip()
                            if not line:
                                continue
                            try:
                                ev = json.loads(line)
                                if pat and pat not in str(ev.get("type", "")).upper():
                                    continue
                                print(f"[{ev.get('ts', '')}] [{ev.get('type', 'EVENT'):<16}] {ev.get('summary', '')}")
                            except Exception:
                                pass
                time.sleep(poll_interval)
        except KeyboardInterrupt:
            pass


# ==============================================================================
# Terminal Formatting Functions
# ==============================================================================

def format_status_table(clients: Dict[str, Dict[str, Any]]) -> str:
    """Format active clients dictionary as a human-readable ASCII table."""
    if not clients:
        return "No clients found in ActiveClients.json"

    has_telemetry = any(
        isinstance(info, dict) and ("FPS" in info or "Health" in info)
        for info in clients.values()
    )

    if has_telemetry:
        headers = ["Account", "Display Name", "Status", "Age (s)", "Place ID", "FPS", "Ping", "HP", "Tool / Pos"]
    else:
        headers = ["Account", "Display Name", "Status", "Age (s)", "Place ID", "Job ID"]

    rows = []
    kick_notices = []
    for acc, info in sorted(clients.items(), key=lambda kv: kv[1].get("age_seconds", 999)):
        age = info.get("age_seconds", "N/A")
        if info.get("IsKicked"):
            status_str = "KICKED"
            if info.get("KickMessage"):
                kick_notices.append(f"  [!] {acc} Kick/Disconnect Prompt: {info.get('KickMessage')}")
        elif info.get("is_active"):
            status_str = "ACTIVE"
        elif age != "N/A" and age <= 15:
            status_str = "STALE"
        else:
            status_str = "OFFLINE"

        if has_telemetry:
            fps_str = str(info.get("FPS", "-"))
            ping_val = info.get("PingMs")
            ping_str = f"{ping_val:.0f}ms" if isinstance(ping_val, (int, float)) else "-"
            hp = info.get("Health")
            max_hp = info.get("MaxHealth")
            hp_str = f"{hp:.0f}/{max_hp:.0f}" if isinstance(hp, (int, float)) and isinstance(max_hp, (int, float)) else "-"
            tool = info.get("EquippedTool") or "None"
            pos = info.get("Position")
            pos_str = f"({pos[0]:.0f},{pos[1]:.0f},{pos[2]:.0f})" if isinstance(pos, list) and len(pos) == 3 else ""
            tool_pos = f"{tool} {pos_str}".strip()

            rows.append([
                acc,
                str(info.get("DisplayName", "")),
                status_str,
                f"{age}s" if isinstance(age, (int, float)) else str(age),
                str(info.get("PlaceId", "")),
                fps_str,
                ping_str,
                hp_str,
                tool_pos,
            ])
        else:
            rows.append([
                acc,
                str(info.get("DisplayName", "")),
                status_str,
                f"{age}s" if isinstance(age, (int, float)) else str(age),
                str(info.get("PlaceId", "")),
                str(info.get("JobId", ""))[:18] + ("..." if len(str(info.get("JobId", ""))) > 18 else ""),
            ])

    col_widths = [len(h) for h in headers]
    for row in rows:
        for i, val in enumerate(row):
            col_widths[i] = max(col_widths[i], len(val))

    header_line = " | ".join(h.ljust(col_widths[i]) for i, h in enumerate(headers))
    sep_line = "-+-".join("-" * col_widths[i] for i in range(len(headers)))
    row_lines = [" | ".join(val.ljust(col_widths[i]) for i, val in enumerate(row)) for row in rows]

    out = f"{header_line}\n{sep_line}\n" + "\n".join(row_lines)
    if kick_notices:
        out += "\n" + "\n".join(kick_notices)
    return out


def format_events_list(events: List[Dict[str, Any]], account: str) -> str:
    """Format structured black-box events as a clean chronological log."""
    out = [
        "==========================================================================================",
        f"OMNI EVENT BLACK-BOX STREAM — Account: {account} ({len(events)} events)",
        "==========================================================================================",
    ]
    if not events:
        out.append("  (No matching events recorded yet)")
    else:
        for ev in events:
            ts = ev.get("ts", "--:--:--")
            ev_type = str(ev.get("type", "EVENT"))
            summary = str(ev.get("summary", ""))
            out.append(f"  [{ts}] [{ev_type:<18}] {summary}")
    out.append("==========================================================================================")
    return "\n".join(out)


def format_live_context(ctx: Dict[str, Any]) -> str:
    """Format full live situational awareness snapshot + recent events."""
    acc = ctx.get("account", "Unknown")
    active = "ACTIVE" if ctx.get("is_active") else f"STALE ({ctx.get('age_seconds')}s)"
    state = ctx.get("state")
    events = ctx.get("recent_events") or []

    out = [
        "==========================================================================================",
        f"OMNI LIVE GAME AWARENESS SNAPSHOT — {acc} [{active}]",
        "==========================================================================================",
    ]

    if not state or not isinstance(state, dict):
        out.append("  [!] Live state snapshot (<Account>_State.json) not yet populated.")
        if events:
            out.append("\n" + format_events_list(events, acc))
        return "\n".join(out)

    sess = state.get("session") or {}
    kick = state.get("kickState") or {}
    plr = state.get("player") or {}
    surr = state.get("surroundings") or {}
    omni = state.get("omni") or {}

    place_str = f"{sess.get('placeId')} ({sess.get('placeName')})" if sess.get("placeName") else str(sess.get("placeId"))
    out.append(
        f"[Session]  Place: {place_str} | JobId: {str(sess.get('jobId', ''))[:18]}... | "
        f"Uptime: {sess.get('uptimeSec', 0)}s"
    )
    out.append(
        f"[Perf]     FPS: {sess.get('fps', 0)} | Ping: {sess.get('pingMs', 0)}ms | "
        f"Lua Heap: {sess.get('luaHeapMB', 0)} MB | Server Players: {surr.get('totalPlayersInServer', 0)}"
    )

    if kick.get("isKicked"):
        out.append(f"[ALERT]    KICK / ERROR PROMPT ACTIVE: {kick.get('errorMessage')} (Code: {kick.get('errorCode')})")

    pos = plr.get("position")
    pos_str = f"[{pos[0]}, {pos[1]}, {pos[2]}]" if isinstance(pos, list) and len(pos) == 3 else "None"
    look_t = plr.get("cameraLookTarget")
    look_str = (
        f"{look_t.get('instance')} ({look_t.get('className')} @ {look_t.get('distance')} st)"
        if isinstance(look_t, dict)
        else "Sky / None"
    )
    out.append(
        f"[Player]   HP: {plr.get('health', 0)}/{plr.get('maxHealth', 0)} | State: {plr.get('humanoidState')} | "
        f"Speed: {plr.get('speed', 0)} st/s (WalkSpeed: {plr.get('walkSpeed', 0)}) | Pos: {pos_str}"
    )
    out.append(
        f"[Gaze/Eq]  Looking At: {look_str} | Equipped: {plr.get('equippedTool') or 'None'} | "
        f"Backpack: {plr.get('backpackCount', 0)} items"
    )

    lstats = plr.get("leaderstats")
    if isinstance(lstats, dict) and lstats:
        ls_str = ", ".join(f"{k}={v}" for k, v in lstats.items())
        out.append(f"[Stats]    {ls_str}")

    attrs = plr.get("attributes")
    if isinstance(attrs, dict) and attrs:
        at_str = ", ".join(f"{k}={v}" for k, v in list(attrs.items())[:10])
        out.append(f"[Attrs]    {at_str}")

    guis = surr.get("visibleGuis")
    if isinstance(guis, list) and guis:
        out.append(f"[Guis]     {', '.join(str(g) for g in guis[:12])}")

    near_plrs = surr.get("nearbyPlayers") or []
    if near_plrs:
        out.append("\n--- Nearby Players ---")
        for np in near_plrs[:6]:
            if isinstance(np, dict):
                out.append(
                    f"  • {np.get('name')} ({np.get('displayName')}) — {np.get('distance')} st | "
                    f"HP: {np.get('health')} | Tool: {np.get('tool') or 'None'}"
                )

    near_ents = surr.get("nearbyEntities") or []
    if near_ents:
        out.append("\n--- Nearby Entities / NPCs ---")
        for ne in near_ents[:6]:
            if isinstance(ne, dict):
                out.append(
                    f"  • {ne.get('name')} ({ne.get('path')}) — {ne.get('distance')} st | HP: {ne.get('health')}"
                )

    near_prompts = surr.get("nearbyPrompts") or []
    if near_prompts:
        out.append("\n--- Nearby Active ProximityPrompts ---")
        for pr in near_prompts[:6]:
            if isinstance(pr, dict):
                out.append(
                    f"  • [{pr.get('keyCode')}] {pr.get('actionText')} ({pr.get('objectText')}) @ "
                    f"{pr.get('distance')} st -> {pr.get('path')}"
                )

    pkt = omni.get("packetMetrics")
    if isinstance(pkt, dict):
        out.append(
            f"\n[Network]  ↓ In: {pkt.get('inKBps', 0):.1f} KB/s ({pkt.get('inPktsSec', 0)}/s) | "
            f"↑ Out: {pkt.get('outKBps', 0):.1f} KB/s ({pkt.get('outPktsSec', 0)}/s) | "
            f"Auto-Killed Wait Leaks: {omni.get('waitLeakAutoKills', 0)}"
        )

    if events:
        out.append("\n--- Recent Black-Box Events ---")
        for ev in events:
            ts = ev.get("ts", "--:--:--")
            ev_type = str(ev.get("type", "EVENT"))
            summary = str(ev.get("summary", ""))
            out.append(f"  [{ts}] [{ev_type:<16}] {summary}")

    out.append("==========================================================================================")
    return "\n".join(out)


def format_autoexec_tree(data: Dict[str, Any]) -> str:
    """Format autoexec script listing as a visual stage tree."""
    out = []
    out.append("======================================================================")
    out.append(f"Potassium Autoexec Script Tree ({data['total_scripts']} total: {data['enabled_count']} enabled, {data['disabled_count']} disabled)")
    out.append(f"Path: {data['workspace_autoexec']}")
    out.append("======================================================================")

    stage_descriptions = {
        "PreInit": "Runs at Frame 0 (Instant / nodelay)",
        "GameLoaded": "Waits for DataModel replication & settles render frames",
        "CharacterReady": "Waits for LocalPlayer.CharacterAdded",
        "Deferred": "Runs sequentially in background with Heartbeat yields",
        "Disabled": "Disabled via .off extension or Off/ subfolder (Skipped)",
    }

    for stage, desc in stage_descriptions.items():
        scripts = data["stages"].get(stage, [])
        out.append(f"\n[Stage: {stage}] - {desc}")
        if not scripts:
            out.append("  └── (None)")
            continue

        for i, s in enumerate(scripts):
            is_last = (i == len(scripts) - 1)
            prefix = "  └── " if is_last else "  ├── "
            pri_str = f"[Pri: {s['priority']:>3}]" if s.get("priority") is not None else ""
            status_str = "ENABLED" if s["is_enabled"] else "DISABLED"
            out.append(f"{prefix}{pri_str} {s['name']} ({s['scope']}, {status_str}) -> {s['relative_path']}")

    out.append("======================================================================")
    return "\n".join(out)


def format_scheduler_profile(data: Dict[str, Any], source_filter: str = "all") -> str:
    """Format scheduler profile dictionary as a human-readable ASCII report and task table."""
    out = []
    out.append("==========================================================================================")
    out.append("Potassium RunService Virtual Scheduler Profile")
    acc = data.get("account") or "Unknown"
    place_id = data.get("placeId") or "N/A"
    fps = data.get("fps") if data.get("fps") is not None else 60
    budget_ms = float(data.get("frameBudgetMs") or 8.0)
    active_count = data.get("totalActiveTasks") or 0
    total_count = data.get("totalTasks") or 0
    total_cpu = float(data.get("totalCpuMs") or 0.0)
    budget_used = float(data.get("budgetUsedPercent") or 0.0)
    total_errs = data.get("totalErrors") or 0

    global_force = str(data.get("globalForceMode") or "Off")
    source_tag = f" | Source Filter: {source_filter.upper()}" if source_filter and source_filter != "all" else ""
    out.append(f"Target: {acc} | PlaceId: {place_id} | FPS: {fps} | Budget: {budget_ms:.2f}ms | Force Mode: {global_force.upper()}{source_tag}")
    out.append(
        f"Active Tasks: {active_count}/{total_count} | "
        f"Total CPU: {total_cpu:.3f}ms ({budget_used:.2f}% budget) | "
        f"Total Errors: {total_errs}"
    )
    out.append("==========================================================================================")

    tasks_raw = data.get("tasks")
    if isinstance(tasks_raw, dict):
        tasks = list(tasks_raw.values())
    elif isinstance(tasks_raw, list):
        tasks = tasks_raw
    else:
        tasks = []

    if source_filter == "executor":
        tasks = [t for t in tasks if isinstance(t, dict) and t.get("isExecutor", True) is not False]
    elif source_filter == "game":
        tasks = [t for t in tasks if isinstance(t, dict) and t.get("isExecutor", True) is False]

    if not tasks:
        if source_filter and source_filter != "all":
            out.append(f"No {source_filter} tasks registered in Virtual Scheduler.")
        else:
            out.append("No active or registered tasks in Virtual Scheduler.")
    else:
        headers = ["Task Name", "Event", "Priority", "Invocations", "Last (ms)", "Avg (ms)", "Peak (ms)", "Errors", "Status"]
        rows = []
        for t in tasks:
            if not isinstance(t, dict):
                continue
            if not t.get("connected", True):
                status_str = "DISCONNECTED"
            elif t.get("paused"):
                status_str = "PAUSED"
            else:
                status_str = "ACTIVE"
            invocations = t.get("invocations") or 0
            last_ms = float(t.get("lastTimeMs") or 0.0)
            avg_ms = float(t.get("avgTimeMs") or 0.0)
            peak_ms = float(t.get("peakTimeMs") or 0.0)
            err_count = t.get("errorCount") or 0
            pri = str(t.get("effectivePriority") or t.get("priority") or "High")
            if t.get("locked"):
                pri_str = f"{pri} [LOCK]"
            elif t.get("autoThrottled"):
                pri_str = f"{pri}*"
            else:
                pri_str = pri

            is_exec = t.get("isExecutor", True) is not False
            badge = "⚡ " if is_exec else "🎮 "
            task_name = badge + str(t.get("name") or "Unnamed")

            rows.append([
                task_name,
                str(t.get("event") or "Heartbeat"),
                pri_str,
                str(invocations),
                f"{last_ms:.3f}ms",
                f"{avg_ms:.3f}ms",
                f"{peak_ms:.3f}ms",
                str(err_count),
                status_str,
            ])

        col_widths = [len(h) for h in headers]
        for row in rows:
            for i, val in enumerate(row):
                col_widths[i] = max(col_widths[i], len(val))

        header_line = " | ".join(h.ljust(col_widths[i]) for i, h in enumerate(headers))
        sep_line = "-+-".join("-" * col_widths[i] for i in range(len(headers)))
        row_lines = [" | ".join(val.ljust(col_widths[i]) for i, val in enumerate(row)) for row in rows]
        out.append(f"{header_line}\n{sep_line}\n" + "\n".join(row_lines))
        if any(isinstance(t, dict) and t.get("autoThrottled") for t in tasks):
            out.append("(*) Indicates task was dynamically auto-throttled by the kernel due to high CPU load.")

    out.append("==========================================================================================")
    events = data.get("events")
    if events and isinstance(events, dict):
        ev_parts = []
        for ev_name, ev_info in events.items():
            if isinstance(ev_info, dict):
                fc = ev_info.get("frameCount") or 0
                df = ev_info.get("deferredCount") or 0
                ev_parts.append(f"{ev_name}: {fc} frames ({df} deferred)")
        if ev_parts:
            out.append("Events: " + " | ".join(ev_parts))
            out.append("==========================================================================================")

    return "\n".join(out)


def format_network_profile(data: Dict[str, Any]) -> str:
    """Format network QoS telemetry dictionary as a clean ASCII report table."""
    out = []
    out.append("==========================================================================================")
    out.append("NETWORK TRAFFIC & REMOTE QoS REPORT")
    out.append("------------------------------------------------------------------------------------------")

    global_pps = data.get("globalPps") or 0
    total_calls = data.get("totalCalls") or 0
    total_dropped = data.get("totalDropped") or 0
    muted = data.get("muted") is True
    mute_str = "[MUTED / KILLED]" if muted else "ACTIVE"
    max_global = data.get("maxGlobalPPS") or 100
    max_remote = data.get("maxPerRemotePPS") or 30

    out.append(
        f"Status: {mute_str} | Outbound PPS: {global_pps}/s (Cap: {max_global}) | "
        f"Total Packets: {total_calls} | Total Dropped: {total_dropped} | Per-Remote Cap: {max_remote}/s"
    )
    out.append("==========================================================================================")

    remotes_raw = data.get("remotes")
    if isinstance(remotes_raw, dict):
        remotes = list(remotes_raw.values())
    elif isinstance(remotes_raw, list):
        remotes = remotes_raw
    else:
        remotes = []

    if not remotes:
        out.append("No active or recorded remote invocations.")
    else:
        headers = ["Remote Identifier", "Type", "Caller Script", "PPS", "Total Calls", "Dropped", "Status"]
        rows = []
        for r in remotes:
            if not isinstance(r, dict):
                continue
            is_throttled = r.get("isThrottled") or False
            dropped = r.get("droppedCalls") or 0
            if muted:
                status_str = "MUTED"
            elif is_throttled:
                status_str = "THROTTLED"
            elif dropped > 0:
                status_str = "DROPPED"
            else:
                status_str = "NORMAL"

            pps = r.get("pps") or 0
            tot = r.get("totalCalls") or 0
            rows.append([
                str(r.get("name") or "UnnamedRemote"),
                str(r.get("className") or "RemoteEvent"),
                str(r.get("caller") or "Unknown"),
                f"{pps}/s",
                str(tot),
                str(dropped),
                status_str,
            ])

        col_widths = [len(h) for h in headers]
        for row in rows:
            for i, val in enumerate(row):
                col_widths[i] = max(col_widths[i], len(val))

        header_line = " | ".join(h.ljust(col_widths[i]) for i, h in enumerate(headers))
        sep_line = "-+-".join("-" * col_widths[i] for i in range(len(headers)))
        row_lines = [" | ".join(val.ljust(col_widths[i]) for i, val in enumerate(row)) for row in rows]
        out.append(f"{header_line}\n{sep_line}\n" + "\n".join(row_lines))

    out.append("==========================================================================================")
    return "\n".join(out)


def format_memory_profile(data: Dict[str, Any]) -> str:
    """Format Luau memory & allocations dictionary as a clean ASCII report table."""
    out = []
    out.append("==========================================================================================")
    out.append("LUAU HEAP & ALLOCATIONS REPORT")
    out.append("------------------------------------------------------------------------------------------")

    heap_mb = data.get("heapMb") or 0.0
    total_inst = data.get("totalInstances") or 0
    active_drawings = data.get("activeDrawings") or 0
    inst_rate = data.get("instancesPerSec") or 0

    out.append(
        f"Luau Heap: {heap_mb:.2f} MB | Tracked Instances: {total_inst} | "
        f"Alloc Rate: {inst_rate} inst/s | Active Drawings: {active_drawings}"
    )
    out.append("==========================================================================================")

    allocs_raw = data.get("allocators")
    if isinstance(allocs_raw, dict):
        allocs = list(allocs_raw.values())
    elif isinstance(allocs_raw, list):
        allocs = allocs_raw
    else:
        allocs = []

    if not allocs:
        out.append("No active or recorded script allocations.")
    else:
        headers = ["Caller Script / Source", "Instances Created", "Alloc Rate (Δ/s)", "Drawings Alive", "Status"]
        rows = []
        for a in allocs:
            if not isinstance(a, dict):
                continue
            is_leaking = a.get("isLeaking") or False
            status_str = "LEAK WARNING" if is_leaking else "NORMAL"
            created = a.get("instancesCreated") or 0
            delta = a.get("deltaPerSec") or 0
            drawings = a.get("drawingsAlive") or 0

            rows.append([
                str(a.get("caller") or "Unknown"),
                str(created),
                f"{delta}/s",
                str(drawings),
                status_str,
            ])

        col_widths = [len(h) for h in headers]
        for row in rows:
            for i, val in enumerate(row):
                col_widths[i] = max(col_widths[i], len(val))

        header_line = " | ".join(h.ljust(col_widths[i]) for i, h in enumerate(headers))
        sep_line = "-+-".join("-" * col_widths[i] for i in range(len(headers)))
        row_lines = [" | ".join(val.ljust(col_widths[i]) for i, val in enumerate(row)) for row in rows]
        out.append(f"{header_line}\n{sep_line}\n" + "\n".join(row_lines))

    out.append("==========================================================================================")
    return "\n".join(out)

def format_loop_profile(data: Dict[str, Any], source_filter: str = "all") -> str:
    """Format loop profile dictionary as a human-readable ASCII report and loop table."""
    out = []
    out.append("==========================================================================================")
    out.append("Potassium Loop Governor & Preemptive Thread Subsystem Profile")
    acc = data.get("account") or "Unknown"
    place_id = data.get("placeId") or "N/A"
    active_count = data.get("activeLoops") or data.get("totalActiveLoops") or 0
    total_count = data.get("totalLoops") or 0
    total_cpu = float(data.get("totalLoopCpuMs") or 0.0)
    paused_all = data.get("pausedAll", False)
    paused_str = "PAUSED" if paused_all else "RUNNING"

    source_tag = f" | Source Filter: {source_filter.upper()}" if source_filter and source_filter != "all" else ""
    out.append(f"Target: {acc} | PlaceId: {place_id} | Master State: {paused_str}{source_tag}")
    out.append(
        f"Active Loops: {active_count}/{total_count} | "
        f"Total Loop CPU: {total_cpu:.3f}ms"
    )
    out.append("==========================================================================================")

    loops_raw = data.get("loops")
    if isinstance(loops_raw, dict):
        loops = list(loops_raw.values())
    elif isinstance(loops_raw, list):
        loops = loops_raw
    else:
        loops = []

    if source_filter == "executor":
        loops = [lp for lp in loops if isinstance(lp, dict) and lp.get("isExecutor", True) is not False]
    elif source_filter == "game":
        loops = [lp for lp in loops if isinstance(lp, dict) and lp.get("isExecutor", True) is False]

    if not loops:
        if source_filter and source_filter != "all":
            out.append(f"No {source_filter} while/repeat loops detected.")
        else:
            out.append("No active or intercepted while/repeat loops detected.")
    else:
        headers = ["Loop ID", "Caller / Location", "Iters", "Freq", "Target Hz", "Lock", "Avg CPU", "Peak CPU", "Status"]
        rows = []
        for lp in loops:
            if not isinstance(lp, dict):
                continue
            if not lp.get("alive", True):
                status_str = "DEAD"
            elif lp.get("paused"):
                status_str = "PAUSED"
            elif lp.get("autoThrottled"):
                status_str = "THROTTLED*"
            else:
                status_str = "ACTIVE"

            iters = lp.get("iterations") or 0
            freq_hz = lp.get("frequencyHz") or 0
            target_hz = lp.get("targetHz")
            target_str = f"{target_hz}Hz" if target_hz and target_hz > 0 else "Max"
            locked = "[LOCK]" if lp.get("locked") else "None"
            avg_ms = float(lp.get("avgTimeMs") or 0.0)
            peak_ms = float(lp.get("peakTimeMs") or 0.0)

            caller_str = str(lp.get("caller") or lp.get("name") or "Unknown")
            if len(caller_str) > 30:
                caller_str = "..." + caller_str[-27:]

            is_exec = lp.get("isExecutor", True) is not False
            badge = "⚡ " if is_exec else "🎮 "
            caller_str = badge + caller_str

            rows.append([
                str(lp.get("id") or "loop_?"),
                caller_str,
                str(iters),
                f"{freq_hz}Hz",
                target_str,
                locked,
                f"{avg_ms:.2f}ms",
                f"{peak_ms:.2f}ms",
                status_str,
            ])

        col_widths = [len(h) for h in headers]
        for row in rows:
            for i, val in enumerate(row):
                col_widths[i] = max(col_widths[i], len(val))

        header_line = " | ".join(h.ljust(col_widths[i]) for i, h in enumerate(headers))
        sep_line = "-+-".join("-" * col_widths[i] for i in range(len(headers)))
        row_lines = [" | ".join(val.ljust(col_widths[i]) for i, val in enumerate(row)) for row in rows]
        out.append(f"{header_line}\n{sep_line}\n" + "\n".join(row_lines))
        if any(isinstance(lp, dict) and lp.get("autoThrottled") for lp in loops):
            out.append("(*) Indicates loop was dynamically auto-throttled by Loop Governor due to high CPU load.")

    out.append("==========================================================================================")
    return "\n".join(out)


def format_client_health(health: Dict[str, Any]) -> str:
    """Format client health diagnostic dictionary as a readable ASCII report."""
    status = health.get("status", "UNKNOWN")
    age = health.get("heartbeat_age")
    heartbeat_str = f"{age}s" if age is not None else "N/A"
    lines = [
        "Roblox Client Health Diagnostics",
        "================================",
        f"Status:          {status}",
        f"Detail:          {health.get('detail', 'N/A')}",
        f"Process Running: {'Yes' if health.get('process_running') else 'No'}",
        f"Process PID:     {health.get('pid') or 'N/A'}",
        f"Responsive:      {'Yes' if health.get('responding') else 'No'}",
        f"Target Account:  {health.get('account') or 'N/A'}",
        f"Place ID:        {health.get('place_id') or 'N/A'}",
        f"Heartbeat Age:   {heartbeat_str}",
        "================================",
    ]
    return "\n".join(lines)


def format_trusted_urls_table(data: Dict[str, Any]) -> str:
    """Format authorized URLs and return hashes as a human-readable ASCII report."""
    out = []
    out.append("==========================================================================================")
    out.append("OMNI LOADSTRING & TRUST LEDGER (Omni_TrustedUrls.json)")
    out.append("------------------------------------------------------------------------------------------")

    urls = data.get("urls", {})
    hashes = data.get("hashes", {})
    auto_count = sum(1 for e in urls.values() if isinstance(e, dict) and e.get("auto_update"))

    out.append(f"Total Authorized URLs: {len(urls)} | Auto-Update Active: {auto_count} | Approved Hashes: {len(hashes)}")
    out.append("==========================================================================================")

    if not urls:
        out.append("No authorized script URLs recorded in trust ledger.")
    else:
        headers = ["Domain / Script", "Auto-Update", "Content SHA-256", "Cache File", "Last Updated"]
        rows = []
        for u, entry in urls.items():
            if not isinstance(entry, dict):
                continue
            is_auto = entry.get("auto_update", False)
            auto_str = "ENABLED" if is_auto else "OFF"
            h = entry.get("hash", "")
            short_h = (h[:12] + "..." + h[-6:]) if len(h) >= 18 else h
            loc_f = entry.get("local_file") or "None"
            if len(loc_f) > 35:
                loc_f = "..." + loc_f[-32:]

            dom = u.replace("https://", "").replace("http://", "").split("/")[0]
            last_up = entry.get("last_updated")
            time_str = datetime.fromtimestamp(last_up).strftime("%Y-%m-%d %H:%M") if last_up else "N/A"

            rows.append([
                dom,
                auto_str,
                short_h,
                loc_f,
                time_str,
            ])

        col_widths = [len(h) for h in headers]
        for row in rows:
            for i, val in enumerate(row):
                col_widths[i] = max(col_widths[i], len(val))

        header_line = " | ".join(h.ljust(col_widths[i]) for i, h in enumerate(headers))
        sep_line = "-+-".join("-" * col_widths[i] for i in range(len(headers)))
        row_lines = [" | ".join(val.ljust(col_widths[i]) for i, val in enumerate(row)) for row in rows]
        out.append(f"{header_line}\n{sep_line}\n" + "\n".join(row_lines))

    out.append("==========================================================================================")
    return "\n".join(out)


# ==============================================================================
# CLI Entry Point
# ==============================================================================

def main(argv: Optional[List[str]] = None) -> int:
    configure_utf8_streams()

    raw_args = list(sys.argv[1:] if argv is None else argv)

    # Disambiguate -f: if followed by non-flag argument, map to --file; else map to --follow
    normalized_args = []
    i = 0
    while i < len(raw_args):
        token = raw_args[i]
        if token == "-f":
            if i + 1 < len(raw_args) and not raw_args[i + 1].startswith("-"):
                normalized_args.append("--file")
            else:
                normalized_args.append("--follow")
        else:
            normalized_args.append(token)
        i += 1

    parser = argparse.ArgumentParser(
        description="Potassium (Banana) Roblox Execution & Management Helper"
    )
    parser.add_argument(
        "--workspace",
        type=Path,
        default=DEFAULT_WORKSPACE,
        help="Path to Potassium workspace directory",
    )
    parser.add_argument(
        "--status",
        action="store_true",
        help="Inspect ActiveClients.json and list client statuses",
    )
    parser.add_argument(
        "--wait-active",
        nargs="?",
        const=30.0,
        type=float,
        help="Wait up to N seconds for an active client to attach (default 30s)",
    )
    parser.add_argument(
        "--exec",
        "-e",
        dest="lua_code",
        type=str,
        help="Lua code snippet to execute on active client",
    )
    parser.add_argument(
        "--file",
        dest="lua_file",
        type=Path,
        help="Path to .lua file to execute on active client",
    )
    parser.add_argument(
        "--eval",
        "-q",
        dest="eval_expr",
        type=str,
        help="Evaluate a Lua expression and return structured JSON result",
    )
    parser.add_argument(
        "--follow",
        action="store_true",
        help="Stream execution logs in real-time",
    )
    parser.add_argument(
        "--filter",
        "-r",
        dest="filter_pattern",
        type=str,
        help="Regex filter pattern for log streaming (--follow)",
    )
    parser.add_argument(
        "--account",
        "-a",
        type=str,
        help="Specific target AccountName (defaults to active client)",
    )
    parser.add_argument(
        "--tail",
        "-t",
        nargs="?",
        const=20,
        type=int,
        help="Tail last N lines of RemoteExecute_Logs.txt (default 20)",
    )
    parser.add_argument(
        "--rotate-logs",
        action="store_true",
        help="Archive and truncate RemoteExecute_Logs.txt to keep Roblox responsive",
    )
    parser.add_argument(
        "--keep-lines",
        type=int,
        default=200,
        help="Number of lines to retain when rotating logs (default 200)",
    )
    parser.add_argument(
        "--autoexec-list",
        action="store_true",
        help="Display visual stage tree of all autoexec bootloader scripts",
    )
    parser.add_argument(
        "--autoexec-toggle",
        type=str,
        metavar="SCRIPT",
        help="Toggle an autoexec script on/off (.off extension)",
    )
    parser.add_argument(
        "--autoexec-deploy",
        type=Path,
        metavar="FILE",
        help="Deploy a local script file into the autoexec bootloader hierarchy",
    )
    parser.add_argument(
        "--stage",
        type=str,
        choices=["PreInit", "GameLoaded", "CharacterReady", "Deferred"],
        help="Stage for --autoexec-deploy",
    )
    parser.add_argument(
        "--scope",
        type=str,
        help="Scope folder for --autoexec-deploy (e.g. nodelay, universal)",
    )
    parser.add_argument(
        "--place",
        type=int,
        help="Place ID scope for --autoexec-deploy",
    )
    parser.add_argument(
        "--priority",
        type=int,
        help="Priority number for --autoexec-deploy",
    )
    parser.add_argument(
        "--name",
        type=str,
        help="Custom script name pragma for --autoexec-deploy (--!name)",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=10.0,
        help="Max seconds to wait for script consumption / eval response (default 10s)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Output results in JSON format for automated agent consumption",
    )
    parser.add_argument(
        "--scheduler-profile",
        action="store_true",
        help="View live in-game tasks, their priority bands, and per-frame CPU consumption (ms)",
    )
    parser.add_argument(
        "--unload-all",
        action="store_true",
        help="Send immediate RPC to trigger UnloadAllTasks() and return confirmation",
    )
    parser.add_argument(
        "--task-pause",
        metavar="TASK_ID",
        help="Pause a virtual scheduler task by ID or name",
    )
    parser.add_argument(
        "--task-resume",
        metavar="TASK_ID",
        help="Resume a paused virtual scheduler task by ID or name",
    )
    parser.add_argument(
        "--task-kill",
        metavar="TASK_ID",
        help="Kill / disconnect a virtual scheduler task by ID or name",
    )
    parser.add_argument(
        "--task-priority",
        nargs=2,
        metavar=("TASK_ID", "PRIORITY"),
        help="Set task priority (High, Medium, Low)",
    )
    parser.add_argument(
        "--toggle-hud",
        nargs="?",
        const="toggle",
        choices=["toggle", "on", "off"],
        help="Toggle or set the in-game Kernel Task Manager HUD (Shift + F8)",
    )
    parser.add_argument(
        "--task-lock",
        metavar="TASK_ID",
        help="Lock / force task priority to prevent dynamic auto-throttling",
    )
    parser.add_argument(
        "--task-unlock",
        metavar="TASK_ID",
        help="Unlock task priority and re-enable dynamic auto-throttling",
    )
    parser.add_argument(
        "--ingest-tasks",
        nargs="?",
        const="",
        metavar="FILTER",
        help="Scan and ingest native game engine RunService connections into Virtual Scheduler (optional filter pattern)",
    )
    parser.add_argument(
        "--force-mode",
        choices=["off", "high", "medium", "low"],
        help="Set global priority override force mode (off, high, medium, low)",
    )
    parser.add_argument(
        "--network-profile",
        action="store_true",
        help="View live outbound network QoS telemetry, remote invocations, PPS, and dropped packet metrics",
    )
    parser.add_argument(
        "--memory-profile",
        action="store_true",
        help="View live Luau heap & allocations inspector, Instance.new / Drawing.new counts, and leak rates",
    )
    parser.add_argument(
        "--mute-remotes",
        choices=["on", "off"],
        metavar="STATE",
        help="Master mute switch to drop (on) or allow (off) outbound executor remote calls",
    )
    parser.add_argument(
        "--purge-drawings",
        action="store_true",
        help="Purge all active orphan Drawing objects created by executor scripts",
    )
    parser.add_argument(
        "--force-gc",
        action="store_true",
        help="Trigger full Luau garbage collection cycles and reclaim memory",
    )
    parser.add_argument(
        "--clear-memory-stats",
        action="store_true",
        help="Reset memory allocation registry and clear tracked instance statistics",
    )
    parser.add_argument(
        "--loop-list",
        action="store_true",
        help="View live while/repeat loops, their execution frequency, target Hz, and CPU consumption",
    )
    parser.add_argument(
        "--source",
        choices=["all", "executor", "game"],
        default="all",
        help="Filter tasks and loops by origin source (all, executor, game)",
    )
    parser.add_argument(
        "--loop-pause",
        metavar="LOOP_ID",
        help="Pause an active while/repeat loop by ID or caller",
    )
    parser.add_argument(
        "--loop-resume",
        metavar="LOOP_ID",
        help="Resume a paused while/repeat loop by ID or caller",
    )
    parser.add_argument(
        "--loop-throttle",
        nargs=2,
        metavar=("LOOP_ID", "HZ"),
        help="Clamp loop frequency to target Hz (e.g. --loop-throttle loop_1 15)",
    )
    parser.add_argument(
        "--loop-lock",
        metavar="LOOP_ID",
        help="Lock loop frequency against kernel auto-throttler",
    )
    parser.add_argument(
        "--loop-unlock",
        metavar="LOOP_ID",
        help="Unlock loop frequency allowing kernel auto-throttler",
    )
    parser.add_argument(
        "--loop-kill",
        metavar="LOOP_ID",
        help="Terminate an active loop thread via coroutine.close()",
    )
    parser.add_argument(
        "--loop-pause-all",
        action="store_true",
        help="Pause all running while/repeat loops in the client",
    )
    parser.add_argument(
        "--loop-resume-all",
        action="store_true",
        help="Resume all paused while/repeat loops in the client",
    )
    parser.add_argument(
        "--loop-kill-all",
        action="store_true",
        help="Terminate all intercepted while/repeat loops via coroutine.close()",
    )
    parser.add_argument(
        "--no-wait",
        action="store_true",
        help="Do not wait for script consumption or logs (fire-and-forget)",
    )
    parser.add_argument(
        "--health",
        action="store_true",
        help="Check and display Roblox process and heartbeat health diagnostics",
    )
    parser.add_argument(
        "--kill-client",
        action="store_true",
        help="Forcefully terminate RobloxPlayerBeta.exe (and lingering Voidstrap processes)",
    )
    parser.add_argument(
        "--relaunch",
        action="store_true",
        help="Autonomously relaunch Roblox (kills if frozen, launches via RAM/Voidstrap, awaits active)",
    )
    parser.add_argument(
        "--relaunch-ram",
        action="store_true",
        help="Relaunch Roblox specifically via Roblox Account Manager (RAM) WebServer API",
    )
    parser.add_argument(
        "--relaunch-direct",
        action="store_true",
        help="Relaunch Roblox specifically via direct Voidstrap protocol URI",
    )
    parser.add_argument(
        "--ram-password",
        type=str,
        default=DEFAULT_RAM_PASSWORD,
        help=f"Master password for Roblox Account Manager WebServer (default: {DEFAULT_RAM_PASSWORD})",
    )
    parser.add_argument(
        "--ram-port",
        type=int,
        default=DEFAULT_RAM_PORT,
        help=f"Port for Roblox Account Manager WebServer (default: {DEFAULT_RAM_PORT})",
    )
    parser.add_argument(
        "--watchdog",
        action="store_true",
        help="Run continuous health watchdog to auto-restart Roblox if it freezes or crashes",
    )
    parser.add_argument(
        "--watchdog-interval",
        type=float,
        default=5.0,
        help="Interval in seconds between watchdog health checks (default: 5.0s)",
    )
    parser.add_argument(
        "--doctor",
        action="store_true",
        help="Run continuous Omni Doctor AI daemon to autonomously diagnose and heal crashes",
    )
    parser.add_argument(
        "--doctor-once",
        action="store_true",
        help="Diagnose and synthesize a patch for the latest crash report once and exit",
    )
    parser.add_argument(
        "--auto-update",
        nargs="?",
        const="status",
        choices=["on", "off", "status"],
        help="Query or configure unattended auto-update mode (on, off, status)",
    )
    parser.add_argument(
        "--trusted-urls",
        action="store_true",
        help="List all authorized loadstring URLs, cached scripts, and auto-update policies",
    )
    parser.add_argument(
        "--trust-auto-update",
        nargs=2,
        metavar=("URL_PATTERN", "STATE"),
        help="Toggle auto-update for an authorized loadstring URL (e.g. --trust-auto-update luaauth on)",
    )
    parser.add_argument(
        "--revoke-trust",
        metavar="URL_OR_HASH",
        help="Revoke authorization for a script URL or content hash",
    )
    parser.add_argument(
        "--context", "-c",
        action="store_true",
        help="Display full live game awareness snapshot (<Account>_State.json) and recent events",
    )
    parser.add_argument(
        "--events",
        action="store_true",
        help="Display structured black-box events from <Account>_Events.jsonl",
    )
    parser.add_argument(
        "--events-tail",
        type=int,
        default=30,
        help="Number of recent events to display in --context or --events (default: 30)",
    )
    parser.add_argument(
        "--events-type",
        type=str,
        default=None,
        help="Filter black-box events by type substring (e.g. CHAT, ERROR, PROMPT, TOOL, HEALTH)",
    )
    parser.add_argument(
        "--events-follow",
        action="store_true",
        help="Continuously stream structured black-box events from <Account>_Events.jsonl",
    )

    args = parser.parse_args(normalized_args)
    manager = RobloxClientManager(workspace=args.workspace)

    # Handle Omni Doctor AI Daemon
    if getattr(args, "doctor", False):
        try:
            from omni_doctor import OmniDoctor
        except ImportError:
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            from omni_doctor import OmniDoctor
        doctor = OmniDoctor(workspace_dir=args.workspace)
        doctor.run_daemon()
        return 0

    if getattr(args, "doctor_once", False):
        try:
            from omni_doctor import OmniDoctor
        except ImportError:
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            from omni_doctor import OmniDoctor
        doctor = OmniDoctor(workspace_dir=args.workspace)
        reports = list(manager.workspace.glob("*_CrashReport.json"))
        if not reports:
            print("[OMNI DOCTOR] No active crash reports found in workspace.")
            return 0
        for r in reports:
            doctor.process_crash_file(r)
        return 0

    # 1. Handle --health
    if args.health:
        health = manager.get_client_health(account_name=args.account)
        if args.json:
            print(json.dumps(health, indent=2))
        else:
            print(format_client_health(health))
        return 0 if health["status"] == "HEALTHY" else 1

    # 2. Handle --kill-client
    if args.kill_client:
        killed = manager.kill_client(force=True)
        if args.json:
            print(json.dumps({"success": True, "killed": killed}, indent=2))
        else:
            if killed:
                print("[SUCCESS] Forcefully terminated RobloxPlayerBeta.exe processes.")
            else:
                print("[INFO] No running RobloxPlayerBeta.exe processes found.")
        return 0

    # 3. Handle --relaunch / --relaunch-ram / --relaunch-direct
    if args.relaunch or args.relaunch_ram or args.relaunch_direct:
        if args.relaunch_ram:
            target_acc = args.account or os.environ.get("ROBLOX_ACCOUNT", "")
            target_place = args.place or int(os.environ.get("ROBLOX_PLACE_ID", "1818"))
            ok, msg = manager.relaunch_ram(
                account=target_acc,
                place_id=target_place,
                password=args.ram_password,
                port=args.ram_port,
            )
            if ok and not args.no_wait:
                try:
                    active_acc, info = manager.wait_for_active_client(account_name=target_acc, timeout=args.timeout)
                    msg = f"Successfully launched {active_acc} via RAM (PlaceId: {info.get('PlaceId')})."
                except TimeoutError as te:
                    ok = False
                    msg = f"Launched via RAM, but timed out waiting {args.timeout}s for client: {te}"
        elif args.relaunch_direct:
            target_place = args.place or int(os.environ.get("ROBLOX_PLACE_ID", "1818"))
            ok, msg = manager.relaunch_direct(place_id=target_place)
            if ok and not args.no_wait:
                try:
                    active_acc, info = manager.wait_for_active_client(account_name=args.account, timeout=args.timeout)
                    msg = f"Successfully launched {active_acc} directly (PlaceId: {info.get('PlaceId')})."
                except TimeoutError as te:
                    ok = False
                    msg = f"Launched directly, but timed out waiting {args.timeout}s for client: {te}"
        else:
            ok, msg = manager.relaunch_client(
                account=args.account,
                place_id=args.place,
                password=args.ram_password,
                port=args.ram_port,
                wait_active=not args.no_wait,
                timeout=args.timeout,
                force_kill=True,
            )

        if args.json:
            print(json.dumps({"success": ok, "message": msg}, indent=2))
        else:
            prefix = "[SUCCESS]" if ok else "[ERROR]"
            out_stream = sys.stdout if ok else sys.stderr
            print(f"{prefix} {msg}", file=out_stream)
        return 0 if ok else 1

    # 4. Handle --watchdog
    if args.watchdog:
        def on_event(ev_type: str, data: Dict[str, Any]) -> None:
            if ev_type == "check":
                if not args.json:
                    print(f"[{datetime.now().strftime('%H:%M:%S')}] Health: {data.get('status')} | {data.get('detail')}")
            elif ev_type == "relaunch_start":
                print(f"[{datetime.now().strftime('%H:%M:%S')}] [ALERT] Client {data.get('status')}! Initiating autonomous relaunch...")
            elif ev_type == "relaunch_complete":
                status_str = "SUCCESS" if data.get("success") else "FAILED"
                print(f"[{datetime.now().strftime('%H:%M:%S')}] [{status_str}] {data.get('message')}")

        if not args.json:
            print(f"[WATCHDOG] Starting autonomous client watchdog (Check interval: {args.watchdog_interval}s)...")
        try:
            manager.run_watchdog(
                interval=args.watchdog_interval,
                account=args.account,
                place_id=args.place,
                password=args.ram_password,
                port=args.ram_port,
                on_event=on_event,
            )
        except KeyboardInterrupt:
            if not args.json:
                print("\n[WATCHDOG] Watchdog stopped by user.")
        return 0

    # 5. Handle --wait-active if requested
    if args.wait_active is not None:
        try:
            account, info = manager.wait_for_active_client(
                account_name=args.account, timeout=args.wait_active
            )
            if not any((
                args.lua_code,
                args.lua_file,
                args.eval_expr,
                args.autoexec_list,
                args.autoexec_toggle,
                args.autoexec_deploy,
                args.follow,
                args.tail,
                args.rotate_logs,
                args.status,
                args.scheduler_profile,
                args.unload_all,
                args.task_pause,
                args.task_resume,
                args.task_kill,
                args.task_priority,
                args.toggle_hud,
                args.task_lock,
                args.task_unlock,
                args.force_mode,
                args.network_profile,
                args.memory_profile,
                args.mute_remotes,
                args.purge_drawings,
                args.force_gc,
                args.clear_memory_stats,
                args.loop_list,
                args.loop_pause,
                args.loop_resume,
                args.loop_throttle,
                args.loop_lock,
                args.loop_unlock,
                args.loop_kill,
                args.loop_pause_all,
                args.loop_resume_all,
                args.loop_kill_all,
                args.health,
                args.kill_client,
                args.relaunch,
                args.relaunch_ram,
                args.relaunch_direct,
                args.watchdog,
                args.auto_update is not None,
                args.trusted_urls,
                args.trust_auto_update is not None,
                args.revoke_trust is not None,
                args.context,
                args.events,
                args.events_follow,
            )):
                if args.json:
                    print(json.dumps({"status": "active", "account": account, "client": info}, indent=2))
                else:
                    print(f"[ATTACHED] Active client '{account}' detected (PlaceId: {info.get('PlaceId')}).")
                return 0
        except TimeoutError as te:
            if args.json:
                print(json.dumps({"status": "timeout", "error": str(te)}, indent=2))
            else:
                print(f"[TIMEOUT] {te}", file=sys.stderr)
            return 1

    # 2. Handle Autoexec CLI commands
    if args.autoexec_list:
        tree = manager.list_autoexec_scripts()
        if args.json:
            print(json.dumps(tree, indent=2))
        else:
            print(format_autoexec_tree(tree))
        return 0

    if args.autoexec_toggle:
        try:
            res = manager.toggle_autoexec_script(args.autoexec_toggle)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                print(f"[Autoexec Toggle] Script '{res['script_name']}' is now {res['action'].upper()}.")
                print(f"  Path: {res['new_path']}")
            return 0
        except Exception as e:
            if args.json:
                print(json.dumps({"status": "error", "error": str(e)}, indent=2))
            else:
                print(f"[ERROR] Autoexec toggle failed: {e}", file=sys.stderr)
            return 1

    if args.autoexec_deploy:
        try:
            res = manager.deploy_autoexec_script(
                source_file=args.autoexec_deploy,
                stage=args.stage,
                scope=args.scope,
                place_id=args.place,
                priority=args.priority,
                name=args.name,
            )
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                print(f"[Autoexec Deploy] Successfully deployed '{args.autoexec_deploy.name}'")
                print(f"  Destination: {res['destination']}")
                print(f"  Stage: {res.get('stage') or 'Default'}")
                if args.name:
                    print(f"  Name: {args.name}")
            return 0
        except Exception as e:
            if args.json:
                print(json.dumps({"status": "error", "error": str(e)}, indent=2))
            else:
                print(f"[ERROR] Autoexec deploy failed: {e}", file=sys.stderr)
            return 1

    # Handle Auto-Update (--auto-update [on|off|status])
    if args.auto_update is not None:
        mode = args.auto_update.lower()
        if mode == "status":
            res = manager.get_auto_update(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if not res.get("success"):
                    print(f"[AUTO-UPDATE ERROR] {res.get('error')}", file=sys.stderr)
                    return 1
                status_str = "ENABLED" if res.get("auto_update") else "DISABLED"
                desc = "Unattended background updates" if res.get("auto_update") else "Manual Diff Viewer approval required"
                print(f"[OMNI AUTO-UPDATE] Status: {status_str} ({desc})")
                print(f"  Ledger: {res.get('ledger_file')}")
                if res.get("account"):
                    in_game_val = res.get("in_game")
                    in_game_str = "ENABLED" if in_game_val else ("DISABLED" if in_game_val is not None else "UNAVAILABLE")
                    print(f"  Live Client '{res.get('account')}': {in_game_str}")
            return 0
        elif mode in ("on", "off"):
            enable_flag = (mode == "on")
            res = manager.set_auto_update(enabled=enable_flag, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if not res.get("success"):
                    print(f"[AUTO-UPDATE ERROR] {res.get('error')}", file=sys.stderr)
                    return 1
                if enable_flag:
                    print("[OMNI AUTO-UPDATE] Unattended Auto-Update ENABLED.")
                    print("  Verified SHA-256 updates will apply automatically in the background without UI prompts.")
                else:
                    print("[OMNI AUTO-UPDATE] Unattended Auto-Update DISABLED.")
                    print("  Updates will require explicit manual approval via the Diff Viewer modal.")
                if res.get("synced_client"):
                    print(f"  Live client '{res.get('account')}' synchronized in-memory.")
            return 0
        else:
            print(f"Invalid mode for --auto-update: {args.auto_update}. Choose from 'on', 'off', 'status'.", file=sys.stderr)
            return 1

    # Handle Trusted URLs & Return Hashes (--trusted-urls)
    if args.trusted_urls:
        data = manager.get_trusted_urls()
        if args.json:
            print(json.dumps(data, indent=2))
        else:
            print(format_trusted_urls_table(data))
        return 0

    # Handle Trust Auto-Update Toggle (--trust-auto-update <URL> <on|off>)
    if args.trust_auto_update is not None:
        target_pat, state_str = args.trust_auto_update
        enable_flag = (state_str.lower() == "on")
        res = manager.set_url_auto_update(
            target_pattern=target_pat,
            enabled=enable_flag,
            account_name=args.account,
            timeout=args.timeout,
        )
        if args.json:
            print(json.dumps(res, indent=2))
        else:
            if res.get("success"):
                status_word = "ENABLED" if enable_flag else "DISABLED"
                print(f"[TRUST MANAGER] Auto-Update {status_word} for: {res.get('url')}")
                if res.get("synced_client"):
                    print(f"  Live client synchronized in-memory.")
            else:
                print(f"[TRUST ERROR] {res.get('error')}", file=sys.stderr)
        return 0 if res.get("success") else 1

    # Handle Revoke Trust (--revoke-trust <URL|HASH>)
    if args.revoke_trust is not None:
        res = manager.revoke_url_trust(
            target_pattern=args.revoke_trust,
            account_name=args.account,
            timeout=args.timeout,
        )
        if args.json:
            print(json.dumps(res, indent=2))
        else:
            if res.get("success"):
                rev_type = res.get("revoked_type", "record").upper()
                print(f"[TRUST MANAGER] Successfully revoked {rev_type}: {res.get('target')}")
                print("  Future executions of this script or hash will be caught by the Permission Gate.")
            else:
                print(f"[TRUST ERROR] {res.get('error')}", file=sys.stderr)
        return 0 if res.get("success") else 1

    # 3. Handle Follow / Streaming
    if args.follow:
        try:
            manager.stream_logs(filter_pattern=args.filter_pattern)
        except KeyboardInterrupt:
            pass
        return 0

    # 4. Handle Tail
    if args.tail is not None:
        lines = manager.tail_logs(num_lines=args.tail)
        if args.json:
            print(json.dumps({"lines": lines}, indent=2))
        else:
            for line in lines:
                print(line)
        return 0

    # 5. Handle Rotate Logs
    if args.rotate_logs:
        result = manager.rotate_logs(keep_lines=args.keep_lines)
        if args.json:
            print(json.dumps(result, indent=2))
        else:
            print(f"[Log Rotation] Status: {result['status']}")
            print(f"  Before: {result['before_bytes']:,} bytes")
            print(f"  After:  {result['after_bytes']:,} bytes ({result['retained_lines']} lines retained)")
            if result.get("archive_path"):
                print(f"  Archive: {result['archive_path']}")
        return 0

    # 6. Handle Expression Evaluation (--eval / -q)
    if args.eval_expr:
        try:
            res = manager.eval_expression(
                expression=args.eval_expr,
                account_name=args.account,
                timeout=args.timeout,
            )
        except Exception as e:
            if args.json:
                print(json.dumps({"status": "error", "error": str(e)}, indent=2))
            else:
                print(f"[EVAL ERROR] {e}", file=sys.stderr)
            return 1

        if args.json:
            print(json.dumps(res, indent=2))
        else:
            if res.get("success"):
                result_val = res.get("result")
                if isinstance(result_val, (dict, list)):
                    print(json.dumps(result_val, indent=2))
                else:
                    print(result_val)
            else:
                print(f"[EVAL ERROR] {res.get('error')}", file=sys.stderr)
        return 0 if res.get("success") else 1

    # 7. Handle Execute Script (--exec / --file)
    if args.lua_code or args.lua_file:
        if args.lua_file:
            if not args.lua_file.exists():
                print(f"Error: Script file not found: {args.lua_file}", file=sys.stderr)
                return 1
            code = safe_read_text(args.lua_file)
        else:
            code = args.lua_code

        try:
            res = manager.execute_lua(
                lua_code=code,
                account_name=args.account,
                consume_timeout=args.timeout,
                no_wait=args.no_wait,
            )
        except Exception as e:
            if args.json:
                print(json.dumps({"status": "error", "error": str(e)}, indent=2))
            else:
                print(f"[ERROR] Execution failed: {e}", file=sys.stderr)
            return 1

        if args.json:
            print(json.dumps(res, indent=2))
        else:
            print(f"[{res['status'].upper()}] Target: {res['account']} (PlaceId: {res.get('place_id')})")
            if res.get("error"):
                print(f"Error: {res['error']}", file=sys.stderr)
            if res.get("logs"):
                print("\n--- Output Logs ---")
                for line in res["logs"]:
                    print(line)
                print("-------------------")

        return 0 if res.get("success") else 1

    # 8. Handle Scheduler Profile (--scheduler-profile)
    if args.scheduler_profile:
        try:
            profile = manager.get_scheduler_profile(account_name=args.account, timeout=args.timeout)
            if args.json:
                if args.source == "executor":
                    if "tasks" in profile and isinstance(profile["tasks"], list):
                        profile["tasks"] = [t for t in profile["tasks"] if isinstance(t, dict) and t.get("isExecutor", True) is not False]
                elif args.source == "game":
                    if "tasks" in profile and isinstance(profile["tasks"], list):
                        profile["tasks"] = [t for t in profile["tasks"] if isinstance(t, dict) and t.get("isExecutor", True) is False]
                print(json.dumps(profile, indent=2))
            else:
                print(format_scheduler_profile(profile, source_filter=args.source))
            return 0
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[SCHEDULER PROFILE ERROR] {e}", file=sys.stderr)
            return 1

    # 9. Handle Unload All Tasks (--unload-all)
    if args.unload_all:
        try:
            res = manager.unload_all_tasks(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    tasks_list = res.get("tasks", [])
                    tasks_str = f" ({', '.join(tasks_list)})" if tasks_list else ""
                    print(f"[SCHEDULER] Successfully unloaded {res.get('unloaded', 0)} tasks on '{res.get('account', 'client')}':{tasks_str}")
                else:
                    print(f"[SCHEDULER ERROR] Failed to unload tasks: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[UNLOAD ERROR] {e}", file=sys.stderr)
            return 1

    # 10. Handle Task Controls
    if args.task_pause:
        try:
            res = manager.set_task_paused(args.task_pause, paused=True, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[TASK] Paused task '{res.get('task_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[TASK ERROR] Failed to pause task: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[TASK ERROR] {e}", file=sys.stderr)
            return 1

    if args.task_resume:
        try:
            res = manager.set_task_paused(args.task_resume, paused=False, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[TASK] Resumed task '{res.get('task_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[TASK ERROR] Failed to resume task: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[TASK ERROR] {e}", file=sys.stderr)
            return 1

    if args.task_kill:
        try:
            res = manager.kill_task(args.task_kill, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[TASK] Killed task '{res.get('task_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[TASK ERROR] Failed to kill task: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[TASK ERROR] {e}", file=sys.stderr)
            return 1

    if args.task_priority:
        task_id, priority = args.task_priority
        try:
            res = manager.set_task_priority(task_id, priority, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[TASK] Set priority of '{res.get('task_id')}' to '{res.get('priority')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[TASK ERROR] Failed to set priority: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[TASK ERROR] {e}", file=sys.stderr)
            return 1

    if args.toggle_hud:
        hud_state = None
        if args.toggle_hud == "on":
            hud_state = True
        elif args.toggle_hud == "off":
            hud_state = False
        try:
            res = manager.toggle_task_manager_hud(state=hud_state, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    status_text = "OPEN" if res.get("open") else "CLOSED"
                    print(f"[HUD] Task Manager HUD is now {status_text} on '{res.get('account', 'client')}'.")
                else:
                    print(f"[HUD ERROR] Failed to toggle HUD: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[HUD ERROR] {e}", file=sys.stderr)
            return 1

    if args.task_lock:
        try:
            res = manager.set_task_locked(args.task_lock, locked=True, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[TASK] Locked priority for task '{res.get('task_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[TASK ERROR] Failed to lock task: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[TASK ERROR] {e}", file=sys.stderr)
            return 1

    if args.task_unlock:
        try:
            res = manager.set_task_locked(args.task_unlock, locked=False, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[TASK] Unlocked priority for task '{res.get('task_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[TASK ERROR] Failed to unlock task: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[TASK ERROR] {e}", file=sys.stderr)
            return 1

    if args.ingest_tasks is not None:
        try:
            filter_pat = args.ingest_tasks if args.ingest_tasks != "" else None
            res = manager.ingest_tasks(filter_pattern=filter_pat, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[INGEST] Ingested {res.get('ingested', 0)} native engine task(s) into Virtual Scheduler on '{res.get('account', 'client')}'.")
                else:
                    print(f"[INGEST ERROR] Failed to ingest engine tasks: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[INGEST ERROR] {e}", file=sys.stderr)
            return 1

    if args.force_mode is not None:
        try:
            mode_arg = None if args.force_mode.lower() == "off" else args.force_mode.capitalize()
            res = manager.set_global_force_mode(mode_arg, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[FORCE MODE] Global Priority Force Mode is now '{res.get('mode', 'Off').upper()}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[FORCE MODE ERROR] Failed to set force mode: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[FORCE MODE ERROR] {e}", file=sys.stderr)
            return 1

    # Network Profile
    if args.network_profile:
        try:
            profile = manager.get_network_profile(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(profile, indent=2))
            else:
                print(format_network_profile(profile))
            return 0
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[NETWORK PROFILE ERROR] {e}", file=sys.stderr)
            return 1

    # Memory Profile
    if args.memory_profile:
        try:
            profile = manager.get_memory_profile(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(profile, indent=2))
            else:
                print(format_memory_profile(profile))
            return 0
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[MEMORY PROFILE ERROR] {e}", file=sys.stderr)
            return 1

    # Mute Remotes
    if args.mute_remotes is not None:
        try:
            muted_state = (args.mute_remotes.lower() == "on")
            res = manager.set_network_muted(muted_state, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    state_str = "MUTED (Dropping all outbound executor remotes)" if res.get("muted") else "ACTIVE (Allowing remotes)"
                    print(f"[NETWORK] Outbound executor remotes are now {state_str} on '{res.get('account', 'client')}'.")
                else:
                    print(f"[NETWORK ERROR] Failed to set remote mute: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[NETWORK ERROR] {e}", file=sys.stderr)
            return 1

    # Purge Drawings
    if args.purge_drawings:
        try:
            res = manager.purge_orphan_drawings(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[MEMORY] Successfully purged {res.get('purged', 0)} orphan drawing objects ({res.get('remaining', 0)} remaining) on '{res.get('account', 'client')}'.")
                else:
                    print(f"[MEMORY ERROR] Failed to purge drawings: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[MEMORY ERROR] {e}", file=sys.stderr)
            return 1

    # Force GC
    if args.force_gc:
        try:
            res = manager.trigger_full_gc(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    freed = res.get("freedMb", 0.0)
                    print(f"[MEMORY] Luau Full GC cycle complete on '{res.get('account', 'client')}': Before: {res.get('beforeMb', 0.0):.2f}MB, After: {res.get('afterMb', 0.0):.2f}MB (Freed: {freed:.2f}MB).")
                else:
                    print(f"[MEMORY ERROR] Failed to trigger full GC: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[MEMORY ERROR] {e}", file=sys.stderr)
            return 1

    # Clear Memory Stats
    if args.clear_memory_stats:
        try:
            res = manager.clear_memory_registry(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[MEMORY] Successfully cleared memory allocation registry and reset statistics on '{res.get('account', 'client')}'.")
                else:
                    print(f"[MEMORY ERROR] Failed to clear memory stats: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[MEMORY ERROR] {e}", file=sys.stderr)
            return 1


    # Handle Loop Profile (--loop-list)
    if args.loop_list:
        try:
            profile = manager.get_loop_profile(account_name=args.account, timeout=args.timeout)
            if args.json:
                if args.source == "executor":
                    if "loops" in profile and isinstance(profile["loops"], list):
                        profile["loops"] = [lp for lp in profile["loops"] if isinstance(lp, dict) and lp.get("isExecutor", True) is not False]
                elif args.source == "game":
                    if "loops" in profile and isinstance(profile["loops"], list):
                        profile["loops"] = [lp for lp in profile["loops"] if isinstance(lp, dict) and lp.get("isExecutor", True) is False]
                print(json.dumps(profile, indent=2))
            else:
                print(format_loop_profile(profile, source_filter=args.source))
            return 0
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP PROFILE ERROR] {e}", file=sys.stderr)
            return 1

    # Handle Loop Pause
    if args.loop_pause:
        try:
            res = manager.set_loop_paused(args.loop_pause, paused=True, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Paused loop '{res.get('loop_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to pause loop: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    # Handle Loop Resume
    if args.loop_resume:
        try:
            res = manager.set_loop_paused(args.loop_resume, paused=False, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Resumed loop '{res.get('loop_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to resume loop: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    # Handle Loop Throttle
    if args.loop_throttle:
        loop_id, hz_str = args.loop_throttle
        try:
            target_hz = int(hz_str)
            res = manager.set_loop_frequency(loop_id, hz=target_hz, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    hz_display = f"{target_hz}Hz" if target_hz > 0 else "Max (Uncapped)"
                    print(f"[LOOP] Clamped loop '{res.get('loop_id')}' to {hz_display} on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to throttle loop: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    # Handle Loop Lock / Unlock
    if args.loop_lock:
        try:
            res = manager.set_loop_locked(args.loop_lock, locked=True, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Locked frequency for loop '{res.get('loop_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to lock loop: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    if args.loop_unlock:
        try:
            res = manager.set_loop_locked(args.loop_unlock, locked=False, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Unlocked frequency for loop '{res.get('loop_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to unlock loop: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    # Handle Loop Kill
    if args.loop_kill:
        try:
            res = manager.kill_loop(args.loop_kill, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Terminated loop '{res.get('loop_id')}' on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to kill loop: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    # Handle Loop Pause All / Resume All
    if args.loop_pause_all:
        try:
            res = manager.pause_all_loops(paused=True, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Paused all while/repeat loops on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to pause all loops: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    if args.loop_resume_all:
        try:
            res = manager.pause_all_loops(paused=False, account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Resumed all while/repeat loops on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to resume all loops: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    # Handle Loop Kill All
    if args.loop_kill_all:
        try:
            res = manager.kill_all_loops(account_name=args.account, timeout=args.timeout)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                if res.get("success"):
                    print(f"[LOOP] Terminated all {res.get('killed', 0)} loops on '{res.get('account', 'client')}'.")
                else:
                    print(f"[LOOP ERROR] Failed to kill all loops: {res.get('error')}", file=sys.stderr)
            return 0 if res.get("success") else 1
        except Exception as e:
            if args.json:
                print(json.dumps({"success": False, "error": str(e)}, indent=2))
            else:
                print(f"[LOOP ERROR] {e}", file=sys.stderr)
            return 1

    # Handle --events-follow
    if getattr(args, "events_follow", False):
        manager.stream_events(
            account_name=args.account,
            event_type=args.events_type,
            history=args.events_tail,
        )
        return 0

    # Handle --events
    if getattr(args, "events", False):
        acc, evs = manager.get_events(
            account_name=args.account,
            tail=args.events_tail,
            event_type=args.events_type,
        )
        if args.json:
            print(json.dumps({"account": acc, "count": len(evs), "events": evs}, indent=2))
        else:
            print(format_events_list(evs, acc))
        return 0

    # Handle --context / -c
    if getattr(args, "context", False):
        ctx = manager.get_live_context(
            account_name=args.account,
            events_tail=args.events_tail,
            event_type=args.events_type,
        )
        if args.json:
            print(json.dumps(ctx, indent=2))
        else:
            print(format_live_context(ctx))
        return 0

    # 11. Handle Status (or default if no other actions specified)
    clients = manager.get_all_clients()
    if args.json:
        print(json.dumps(clients, indent=2))
    else:
        print(format_status_table(clients))

    has_active = any(c.get("is_active") for c in clients.values())
    return 0 if has_active else 1


if __name__ == "__main__":
    sys.exit(main())
