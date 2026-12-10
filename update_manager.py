"""Windows updater for Duplicate Cleaner. Python 3.10+, GitHub CLI, Tk."""
import hashlib
import json
import os
from pathlib import Path
import queue
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import tkinter as tk
from tkinter import ttk, messagebox

REPO = "lxhako/delete-duplicate-ios-app"
WORKFLOW = "ios-ipa.yml"
ARTIFACT = "DuplicateCleaner-iPhone-unsigned"
IPA = "DuplicateCleaner-unsigned.ipa"
INTERVAL_MS = 300_000
HOME = Path(os.environ.get("LOCALAPPDATA", str(Path.home()))) / "DuplicateCleanerUpdater"
STATE = HOME / "state.json"
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
RUN_NAME = "DuplicateCleanerUpdater"


def gh(*args):
    executable = shutil.which("gh")
    if not executable:
        raise RuntimeError("GitHub CLI not found. Install it and reopen this updater.")
    result = subprocess.run(
        [executable, *args], capture_output=True, text=True, encoding="utf-8",
        errors="replace", timeout=180,
        env={**os.environ, "GH_PROMPT_DISABLED": "1"},
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "GitHub CLI request failed.")
    return result.stdout


def verify(folder):
    ipa = folder / IPA
    checksum = folder / (IPA + ".sha256")
    if not ipa.is_file() or not checksum.is_file():
        raise ValueError("IPA or SHA-256 checksum is missing.")
    parts = checksum.read_text(encoding="utf-8").split()
    if not parts or not re.fullmatch(r"[a-fA-F0-9]{64}", parts[0]):
        raise ValueError("Invalid SHA-256 checksum.")
    digest = hashlib.sha256()
    with ipa.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != parts[0].lower():
        raise ValueError("Checksum mismatch. IPA will not be offered for installation.")
    return ipa


def latest():
    rows = json.loads(gh("run", "list", "--repo", REPO, "--workflow", WORKFLOW,
                         "--branch", "main", "--status", "success", "--limit", "30",
                         "--json", "databaseId,number,headSha,conclusion,headBranch"))
    rows = [r for r in rows if r["conclusion"] == "success" and r["headBranch"] == "main"]
    if not rows:
        raise RuntimeError("No successful iPhone IPA build found.")
    return max(rows, key=lambda r: (r["number"], r["databaseId"]))


def download(run):
    run_id = int(run["databaseId"])
    if run_id <= 0:
        raise ValueError("Invalid run ID.")
    builds = HOME / "builds"
    builds.mkdir(parents=True, exist_ok=True)
    target = builds / str(run_id)
    if target.exists():
        try:
            return verify(target)
        except (OSError, ValueError):
            pass
    with tempfile.TemporaryDirectory(prefix="download-", dir=builds) as temporary:
        staged = Path(temporary) / "artifact"
        staged.mkdir()
        gh("run", "download", str(run_id), "--repo", REPO,
           "--name", ARTIFACT, "--dir", str(staged))
        verify(staged)
        # A bad download cannot replace an existing verified build.
        if target.exists():
            shutil.rmtree(target)
        staged.rename(target)
    return verify(target)


def load_state():
    try:
        value = json.loads(STATE.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(state):
    HOME.mkdir(parents=True, exist_ok=True)
    temporary = STATE.with_suffix(".tmp")
    temporary.write_text(json.dumps(state, indent=2), encoding="utf-8")
    temporary.replace(STATE)


def startup_enabled():
    if os.name != "nt":
        return False
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as key:
            winreg.QueryValueEx(key, RUN_NAME)
        return True
    except OSError:
        return False


def set_startup(enabled):
    import winreg
    with winreg.CreateKeyEx(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as key:
        if enabled:
            executable = Path(sys.executable)
            windowless = executable.with_name("pythonw.exe")
            if windowless.is_file():
                executable = windowless
            command = subprocess.list2cmdline([str(executable), str(Path(__file__).resolve()), "--startup"])
            winreg.SetValueEx(key, RUN_NAME, 0, winreg.REG_SZ, command)
        else:
            try:
                winreg.DeleteValue(key, RUN_NAME)
            except FileNotFoundError:
                pass


class Updater:
    def __init__(self, root):
        self.root = root
        self.state = load_state()
        self.events = queue.Queue()
        self.busy = False
        self.run = None
        self.ipa = None
        self.timer = None
        self.auto = tk.BooleanVar(value=self.state.get("automatic", True))
        self.startup = tk.BooleanVar(value=startup_enabled())
        self.status = tk.StringVar(value="Ready")
        self.available = tk.StringVar(value="Not checked")
        self.installed = tk.StringVar()
        self.refresh_installed()
        root.title("Duplicate Cleaner Update Manager")
        root.geometry("630x365")
        root.minsize(530, 345)
        frame = ttk.Frame(root, padding=22)
        frame.pack(fill="both", expand=True)
        ttk.Label(frame, text="Duplicate Cleaner", font=("Segoe UI", 19, "bold")).pack(anchor="w")
        ttk.Label(frame, text="Windows update manager | Private GitHub repository").pack(anchor="w", pady=(0, 14))
        ttk.Label(frame, textvariable=self.installed).pack(anchor="w")
        ttk.Label(frame, textvariable=self.available).pack(anchor="w", pady=(5, 12))
        ttk.Checkbutton(frame, text="Automatically check and download every 5 minutes",
                        variable=self.auto, command=self.change_auto).pack(anchor="w")
        ttk.Checkbutton(frame, text="Launch when I sign in to Windows",
                        variable=self.startup, command=self.change_startup).pack(anchor="w", pady=5)
        actions = ttk.Frame(frame)
        actions.pack(fill="x", pady=12)
        self.check_button = ttk.Button(actions, text="Check and download", command=self.check)
        self.check_button.pack(side="left")
        self.open_button = ttk.Button(actions, text="Show verified IPA", command=self.open_ipa, state="disabled")
        self.open_button.pack(side="left", padx=6)
        self.mark_button = ttk.Button(actions, text="Mark installed", command=self.mark_installed, state="disabled")
        self.mark_button.pack(side="left")
        ttk.Label(frame, textvariable=self.status, wraplength=565).pack(anchor="w")
        ttk.Label(frame, text="Finish any active iPhone scan before installing. Keep the same Apple ID and bundle ID.",
                  wraplength=565).pack(anchor="w", pady=(8, 0))
        root.after(150, self.poll)
        if self.auto.get():
            root.after(300, self.check)
        if "--startup" in sys.argv:
            root.iconify()

    def refresh_installed(self):
        number = self.state.get("installed_number")
        self.installed.set("Installed build (manual confirmation): " + (f"#{number}" if number else "Unknown"))

    def persist(self):
        try:
            save_state(self.state)
        except OSError as exc:
            self.status.set("Could not save settings: " + str(exc))

    def change_auto(self):
        self.state["automatic"] = self.auto.get()
        self.persist()
        if self.auto.get():
            self.check()
        elif self.timer is not None:
            self.root.after_cancel(self.timer)
            self.timer = None

    def change_startup(self):
        try:
            set_startup(self.startup.get())
        except OSError as exc:
            self.startup.set(startup_enabled())
            messagebox.showerror("Startup", str(exc))

    def check(self):
        if self.timer is not None:
            self.root.after_cancel(self.timer)
            self.timer = None
        if self.busy:
            return
        self.busy = True
        self.check_button.configure(state="disabled")
        self.open_button.configure(state="disabled")
        self.mark_button.configure(state="disabled")
        self.status.set("Checking GitHub and verifying the latest IPA...")
        threading.Thread(target=self.worker, daemon=True).start()

    def worker(self):
        try:
            run = latest()
            ipa = download(run)
            self.events.put(("ok", run, ipa))
        except Exception as exc:
            self.events.put(("error", str(exc)))

    def poll(self):
        try:
            while True:
                event = self.events.get_nowait()
                self.busy = False
                self.check_button.configure(state="normal")
                if event[0] == "ok":
                    _, self.run, self.ipa = event
                    number = self.run["number"]
                    self.available.set(f"Latest verified build: #{number} ({self.run['headSha'][:8]})")
                    self.open_button.configure(state="normal")
                    self.mark_button.configure(state="normal")
                    installed = self.state.get("installed_number") or 0
                    if number > installed:
                        self.status.set("Update ready. Show the IPA, install with Sideloadly and then mark installed.")
                        if self.state.get("notified_id") != self.run["databaseId"]:
                            self.state["notified_id"] = self.run["databaseId"]
                            self.persist()
                            self.root.deiconify()
                            self.root.bell()
                    else:
                        self.status.set("Latest build is already marked installed.")
                else:
                    self.status.set("Check failed: " + event[1])
                    if self.ipa is not None:
                        self.open_button.configure(state="normal")
                        self.mark_button.configure(state="normal")
                if self.auto.get():
                    self.timer = self.root.after(INTERVAL_MS, self.check)
        except queue.Empty:
            pass
        self.root.after(150, self.poll)

    def open_ipa(self):
        try:
            ipa = verify(self.ipa.parent)
            subprocess.Popen(["explorer.exe", "/select,", str(ipa)])
        except Exception as exc:
            messagebox.showerror("Cannot open IPA", str(exc))

    def mark_installed(self):
        if self.run and messagebox.askyesno("Confirm installed",
                "Did Sideloadly successfully install this exact build on your iPhone?"):
            self.state["installed_number"] = self.run["number"]
            self.state["installed_run_id"] = self.run["databaseId"]
            self.persist()
            self.refresh_installed()
            self.status.set("Installation recorded locally.")


def main():
    if os.name != "nt":
        raise SystemExit("This updater is intended for Windows.")
    # One updater instance avoids simultaneous downloads and state writes.
    import ctypes
    from ctypes import wintypes
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateMutexW.argtypes = [wintypes.LPVOID, wintypes.BOOL, wintypes.LPCWSTR]
    kernel.CreateMutexW.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    handle = kernel.CreateMutexW(None, False, "Local\\DuplicateCleanerUpdater")
    error = ctypes.get_last_error()
    if not handle:
        raise OSError(error, "Could not create updater mutex.")
    if error == 183:
        kernel.CloseHandle(handle)
        return
    try:
        root = tk.Tk()
        Updater(root)
        root.mainloop()
    finally:
        kernel.CloseHandle(handle)


if __name__ == "__main__":
    main()
