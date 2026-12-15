"""FlyBox v1 local worker. Provider code supplies native operations; this module runs no shell commands."""
import json
import fcntl
import hashlib
import math
import re
import os
from pathlib import Path
import tempfile
import threading
import time
from uuid import UUID, uuid4

ROOT = Path.home() / "Library" / "Application Support" / "FlyBox" / "Bridge" / "v1"


def _dir(p):
    p.mkdir(parents=True, exist_ok=True, mode=0o700)
    if p.is_symlink() or not p.is_dir():
        raise ValueError("Expected a local private directory")
    p.chmod(0o700)
    return p


def _write(p, data):
    with tempfile.NamedTemporaryFile(dir=p.parent, prefix=".", delete=False) as handle:
        tmp = Path(handle.name)
        try:
            handle.write(json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode())
            handle.flush()
            os.fchmod(handle.fileno(), 0o600)
            os.replace(tmp, p)
        finally:
            tmp.unlink(missing_ok=True)


def _read(p):
    try:
        if p.is_symlink() or not p.is_file() or p.stat().st_size > 130_000:
            return None
        result = json.loads(p.read_text())
        return result if isinstance(result, dict) else None
    except (OSError, ValueError):
        return None


def matches_stop(command, job, now=None):
    """Exact, short-lived control for the currently owned native turn only."""
    now = time.time() if now is None else now
    return (isinstance(command,dict) and job.get("operation")=="turn"
            and command.get("version")==1 and str(command.get("id","")).lower()==str(job.get("id","")).lower()
            and command.get("key")==job.get("key") and command.get("sessionId")==job.get("sessionId")
            and isinstance(command.get("expiresAt"),(int,float)) and now < command["expiresAt"] <= now+15)


def run(name, adapter, ensure_session, turn, *, worker_id=None, supports_projects=False, root=ROOT, runtime="service", model_choices=None, turn_with_stop=None):
    """Runs in a trusted local provider worker. Save worker_id beforehand for grant reuse."""
    if runtime not in ("desktop", "cli", "service"):
        raise ValueError("Unknown runtime")
    ident = str(UUID(str(worker_id))) if worker_id else str(uuid4())
    filename = ident + ".json"
    root = _dir(Path(root))
    requests = _dir(root / "requests")
    grants = _dir(root / "grants")
    agents = _dir(root / "agents")
    request = requests / filename
    grant_path = grants / filename
    print(f"FlyBox 配对：{name} · {ident[-8:].upper()}", flush=True)
    grant = _read(grant_path)
    if not grant:
        _write(request, dict(id=ident, version=1, name=name, adapter=adapter, supportsProjects=supports_projects,runtime=runtime))
        end = time.time() + 900
        while time.time() < end and request.exists() and not grant:
            time.sleep(0.4)
            grant = _read(grant_path)
        if not grant:
            grant = _read(grant_path)
        if not grant:
            request.unlink(missing_ok=True)
            return 4
    if grant.get("id", "").lower() != ident or grant.get("version") != 1:
        return 5
    lane = _dir(agents / ident)
    incoming, outgoing = _dir(lane / "in"), _dir(lane / "out")
    controls = _dir(lane / "cancel")
    heartbeat = lane / "heartbeat.json"
    # One process for the granted worker UUID; claim key durably before native effects.
    lock_dir = _dir(lane / "claims")
    fd = os.open(lane / "worker.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    guard = os.fdopen(fd, "r+")
    try:
        fcntl.flock(guard.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        guard.close()
        return 6
    stopped = threading.Event()

    def pulse():
        while not stopped.is_set() and grant_path.is_file():
            choices = []
            if model_choices is not None:
                try:
                    candidates = model_choices() if callable(model_choices) else model_choices
                    choices = [dict(id=x["id"],label=x["label"]) for x in candidates[:128]
                               if isinstance(x,dict) and isinstance(x.get("id"),str) and isinstance(x.get("label"),str)
                               and 0 < len(x["id"].encode()) <= 220 and 0 < len(x["label"]) <= 100]
                except Exception:
                    choices = []
            _write(heartbeat, dict(id=ident, version=1, runtime=runtime,modelChoices=choices,stopCommands=turn_with_stop is not None))
            stopped.wait(3)

    thread = threading.Thread(target=pulse, daemon=True)
    thread.start()
    try:
        while grant_path.is_file():
            for path in sorted(incoming.glob("*.json")):
                if not grant_path.is_file():
                    break
                job = _read(path)
                if not job:
                    continue
                if str(job.get("id", "")).lower() + ".json" != path.name or job.get("version") != 1:
                    continue
                expiry = job.get("expiresAt")
                if not isinstance(expiry, (int,float)) or not math.isfinite(expiry) or not 0 < expiry-time.time() <= 800:
                    path.unlink(missing_ok=True)
                    continue
                key = job.get("key")
                if not isinstance(key,str) or not re.fullmatch(r"[a-zA-Z0-9_-]{1,120}",key):
                    path.unlink(missing_ok=True)
                    continue
                # Native callback is invoked only once per key, even if the worker restarts.
                # A repeated ambiguous key is held for user reconciliation, not replayed.
                try:
                    path.unlink()
                except FileNotFoundError:
                    continue
                op = job.get("operation")
                try:
                    if op not in ("ensure_session","turn"):
                        value = {"status":"unsupported"}
                    else:
                        try:
                            claim = hashlib.sha256(key.encode()).hexdigest()
                            claim_fd = os.open(lock_dir / claim,os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW,0o600)
                            try:
                                os.fsync(claim_fd)
                            finally:
                                os.close(claim_fd)
                            claimed=True
                        except FileExistsError:
                            claimed=False
                        if not claimed:
                            value={"status":"needs_user"}
                        elif not grant_path.is_file() or time.time() >= expiry:
                            value={"status":"failed"}
                        elif op == "ensure_session":
                            if job.get("projectPath") and not grant.get("supportsProjects"):
                                value={"status":"unsupported"}
                            else:
                                value=ensure_session(job)
                        else:
                            if turn_with_stop is not None:
                                stop=lambda:grant_path.is_file() and matches_stop(_read(controls/path.name),job)
                                value=turn_with_stop(job,stop)
                            else:
                                value=turn(job)
                    if not isinstance(value,dict) or value.get("status") not in {"ok","failed","needs_user","unsupported","stopped"}:
                        value={"status":"failed"}
                except Exception:
                    value={"status":"failed"}
                if time.time() < expiry and grant_path.is_file():
                    allowed={k:v for k,v in value.items() if k in ("status","sessionId","projectId","projectPath","output","model","stopState")}
                    _write(outgoing / path.name,{**allowed,"id":job["id"],"version":1,"key":key})
            time.sleep(0.25)
    finally:
        stopped.set()
        thread.join()
        heartbeat.unlink(missing_ok=True)
        guard.close()
    return 0
