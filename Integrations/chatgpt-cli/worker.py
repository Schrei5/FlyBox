"""FlyBox · opt-in ChatGPT desktop connector.

Uses the Codex CLI app-server that ships inside ChatGPT.app (`codex app-server`),
so sessions are the same native threads the desktop app already stores under
~/.codex/sessions. No credential access, no private IPC, no port. Approval
requests raised by the native runtime are declined here and reported as
needs_user; the owner handles them in ChatGPT itself.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import sqlite3
import subprocess
import sys
import threading
import time
from uuid import UUID, uuid4

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import flybox_bridge as bridge  # noqa: E402

WORKER_NAME = "ChatGPT"
ADAPTER = "ChatGPT 桌面版 Codex CLI（codex app-server）"
AGENT_ID = "com.openai.codex"
STATE = Path.home() / "Library" / "Application Support" / "FlyBox" / "ChatGPTCodex"
CLI = Path("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")

SAFE_KEY = re.compile(r"[A-Za-z0-9_.-]{1,160}\Z")
SAFE_SID = re.compile(r"[A-Za-z0-9_-]{1,160}\Z")
SAFE_MODEL = re.compile(r"[A-Za-z0-9_.:/-]{1,160}\Z")
MAX_OUTPUT = 60_000
APPROVAL_REQUESTS = ("item/commandExecution/requestApproval", "item/fileChange/requestApproval")


class CodexStop(Exception):
    def __init__(self, state):
        self.state=state

class CodexError(Exception):
    def __init__(self, kind):
        super().__init__(kind)
        self.kind = kind


def canonical_uuid(raw):
    try:
        return str(UUID(str(raw)))
    except (ValueError, TypeError):
        return None


def private_dir(path):
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    st = path.lstat()
    if path.is_symlink() or not path.is_dir() or st.st_uid != os.getuid() or st.st_mode & 0o077:
        raise ValueError("Invalid private FlyBox directory")
    return path


def valid_grant(value, wid):
    return bool(value and canonical_uuid(value.get("id")) == wid and
                value.get("version") == 1 and value.get("agentId") == AGENT_ID and
                value.get("name") == WORKER_NAME and value.get("supportsProjects") is False)


def local_json(path):
    try:
        st = path.lstat()
        if path.is_symlink() or st.st_uid != os.getuid() or st.st_mode & 0o077:
            return None
        return bridge._read(path)
    except OSError:
        return None


def status(path, name):
    bridge._write(path, {"status": name, "observedAt": time.time()})


def lock(path):
    import fcntl
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd
    except BaseException:
        os.close(fd)
        raise


def cli_environment():
    """Keep the owner's own login state; drop variables that only make sense
    inside an embedding host (DSH, another Codex session)."""
    env = {key: value for key, value in os.environ.items() if not key.startswith("CODEX_")}
    env.pop("GEMINI_API_KEY", None)
    return env


class Codex:
    """Minimal newline-delimited JSON-RPC client for `codex app-server`."""

    def __init__(self, cwd, command=None):
        self.cwd = str(cwd)
        self.command = command or CLI
        self._lock = threading.Lock()
        self._next = 0
        self._waiters = {}
        self._dead = threading.Event()
        self._stderr = []
        self.on_server_request = None
        self.on_notification = None
        argv = list(self.command) if isinstance(self.command, (list, tuple)) else [str(self.command)]
        argv.append("app-server")
        try:
            self.proc = subprocess.Popen(
                argv, cwd=self.cwd, env=cli_environment(),
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, bufsize=1)
        except OSError:
            raise CodexError("cli_unavailable")
        threading.Thread(target=self._read_stdout, daemon=True).start()
        threading.Thread(target=self._read_stderr, daemon=True).start()

    def _read_stderr(self):
        for line in self.proc.stderr:
            self._stderr.append(line.strip()[:300])
            del self._stderr[:-8]

    def _read_stdout(self):
        for line in self.proc.stdout:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            if not isinstance(message, dict):
                continue
            if "method" in message and "id" in message:
                self._handle_server_request(message)
                continue
            if "id" in message:
                with self._lock:
                    waiter = self._waiters.pop(message.get("id"), None)
                if waiter is not None:
                    waiter["message"] = message
                    waiter["event"].set()
                continue
            hook = self.on_notification
            if hook is not None:
                try:
                    hook(message)
                except Exception:
                    pass
        self._dead.set()
        with self._lock:
            waiters = list(self._waiters.values())
            self._waiters.clear()
        for waiter in waiters:
            waiter["event"].set()

    def _handle_server_request(self, message):
        hook = self.on_server_request
        try:
            result = hook(message) if hook is not None else None
        except Exception:
            result = None
        reply = {"jsonrpc": "2.0", "id": message.get("id")}
        if isinstance(result, dict):
            reply["result"] = result
        else:
            reply["error"] = {"code": -32601, "message": "unsupported by FlyBox connector"}
        try:
            self._send(reply)
        except CodexError:
            pass

    def _send(self, payload):
        data = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
        try:
            with self._lock:
                self.proc.stdin.write(data + "\n")
                self.proc.stdin.flush()
        except (OSError, ValueError):
            raise CodexError("connection_lost")

    def call(self, method, params, timeout):
        if self._dead.is_set():
            raise CodexError("connection_lost")
        with self._lock:
            self._next += 1
            request_id = self._next
            waiter = {"event": threading.Event(), "message": None}
            self._waiters[request_id] = waiter
        self._send({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params})
        if not waiter["event"].wait(max(0.0, timeout)):
            with self._lock:
                self._waiters.pop(request_id, None)
            raise CodexError("timeout")
        message = waiter["message"]
        if message is None:
            raise CodexError("connection_lost")
        if "error" in message:
            raise CodexError("rpc_error")
        result = message.get("result")
        if not isinstance(result, dict):
            raise CodexError("rpc_error")
        return result

    def initialize(self, timeout):
        return self.call("initialize", {"clientInfo": {"name": "flybox-connector", "version": "1.0"},
                                        "capabilities": {}}, timeout)

    def close(self):
        try:
            if self.proc.poll() is None:
                self.proc.terminate()
                self.proc.wait(timeout=3)
        except (OSError, subprocess.TimeoutExpired):
            try:
                self.proc.kill()
            except OSError:
                pass
        for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except (OSError, ValueError):
                pass


def _agent_text(turn):
    parts = []
    for item in (turn or {}).get("items") or []:
        if not isinstance(item, dict) or item.get("type") != "agentMessage":
            continue
        text = item.get("text")
        if isinstance(text, str) and text.strip():
            parts.append(text.strip())
    return "\n\n".join(parts)[-MAX_OUTPUT:] if parts else ""


class Provider:
    def __init__(self, directory, factory, permitted):
        self.work = private_dir(directory / "session-workspace").resolve(strict=True)
        db_path = directory / "ledger.sqlite3"
        fd = os.open(db_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        os.close(fd)
        self.db = sqlite3.connect(str(db_path))
        self.db.executescript("""
          CREATE TABLE IF NOT EXISTS starts (key TEXT PRIMARY KEY, operation TEXT NOT NULL, sid TEXT);
          CREATE TABLE IF NOT EXISTS owned (sid TEXT PRIMARY KEY);
        """)
        for table in ("starts", "owned"):
            if "model" not in {row[1] for row in self.db.execute(f"PRAGMA table_info({table})")}:
                self.db.execute(f"ALTER TABLE {table} ADD COLUMN model TEXT")
        self.model_choices = ()
        self.factory = factory
        self.permitted = permitted
        self.client = None
        self.loaded = set()
        self._turn_done = threading.Event()
        self._turn = None
        self._declined = 0

    def connect(self, deadline):
        if self.client is None:
            try:
                self.client = self.factory(self.work)
                self.client.initialize(min(time.monotonic() + 15, deadline))
                self.refresh_models(deadline)
            except BaseException:
                self.drop()
                raise
        return self.client

    def refresh_models(self, deadline):
        # The app-server's own filtered catalog is the source of available model
        # ids. An advertised model still requires a matching thread receipt.
        choices, identifiers, cursor, seen_cursors = [], set(), None, set()
        try:
            for _ in range(4):
                params = {"includeHidden":False,"limit":40}
                if cursor is not None:
                    params["cursor"] = cursor
                page = self.client.call("model/list",params,min(deadline,time.monotonic()+5))
                rows = page.get("data")
                if not isinstance(rows,list):
                    break
                for row in rows:
                    model = row.get("model") if isinstance(row,dict) else None
                    if not isinstance(model,str) or not SAFE_MODEL.fullmatch(model) or model in identifiers or row.get("hidden") is not False:
                        continue
                    label = row.get("displayName")
                    label = " ".join(label.split())[:120] if isinstance(label,str) else ""
                    identifiers.add(model)
                    choices.append({"id":model,"label":label or model})
                cursor = page.get("nextCursor")
                if not isinstance(cursor,str) or not cursor or cursor in seen_cursors or len(choices)>=40:
                    break
                seen_cursors.add(cursor)
        except CodexError:
            pass
        self.model_choices = tuple(choices[:40])
        return identifiers.intersection(choice["id"] for choice in self.model_choices)

    def drop(self):
        if self.client is not None:
            try:
                self.client.close()
            finally:
                self.client = None
                self.loaded.clear()
                self.model_choices = ()

    def close(self):
        self.drop()
        self.db.close()

    # --- notifications / native approvals ---------------------------------
    def _note(self, message):
        if message.get("method") == "turn/completed":
            params = message.get("params") or {}
            turn = params.get("turn")
            if params.get("threadId") and params["threadId"] != getattr(self,"_turn_thread",None): return
            if isinstance(turn, dict):
                self._turn = turn
                self._turn_done.set()

    def _approval(self, message):
        method = message.get("method")
        params = message.get("params") or {}
        if method in APPROVAL_REQUESTS:
            self._declined += 1
            return {"decision": "decline"}
        if method == "item/permissions/requestApproval":
            self._declined += 1
            return {"permissions": {}, "scope": "turn"}
        self._declined += 1
        return None

    def _start_turn(self, sid, text, deadline, stop_requested=lambda:False):
        self._turn_done.clear()
        self._turn_thread=sid
        self._turn = None
        self._declined = 0
        client = self.client
        client.on_notification = self._note
        client.on_server_request = self._approval
        if stop_requested(): raise CodexStop("not_sent")
        started = client.call("turn/start", {
            "threadId": sid,
            "input": [{"type": "text", "text": text}],
        }, min(deadline, time.monotonic() + 30))
        turn = started.get("turn") or {}
        turn_id = turn.get("id")
        if not isinstance(turn_id, str) or not turn_id:
            raise CodexError("no_turn_id")
        stop_sent=False
        stop_deadline=None
        while not self._turn_done.wait(min(.2,max(0.0,deadline-time.monotonic()))):
            now=time.monotonic()
            if stop_requested() and stop_deadline is None:
                # Use the actual app-server turn identity, not a queued chat message.
                stop_deadline=now+5
                try:
                    client.call("turn/interrupt", {"threadId":sid,"turnId":turn_id}, min(deadline,now+3))
                    stop_sent=True
                except CodexError:
                    pass
            if stop_deadline is not None and now>=stop_deadline:
                raise CodexStop("requested" if stop_sent else "unconfirmed")
            if now>=deadline:
                if stop_deadline is not None: raise CodexStop("requested" if stop_sent else "unconfirmed")
                try: client.call("turn/interrupt",{"threadId":sid,"turnId":turn_id},now+5)
                except CodexError: pass
                raise CodexError("turn_timeout")
        done = self._turn or {}
        if stop_deadline is not None or stop_requested():
            if done.get("id") != turn_id: raise CodexStop("unconfirmed")
            if done.get("status")=="interrupted": raise CodexStop("confirmed")
            if done.get("status")=="completed": raise CodexStop("already_finished")
            raise CodexStop("requested" if stop_sent else "unconfirmed")
        if done.get("id") != turn_id: raise CodexError("unmatched_turn")
        if self._declined:
            return self._declined, done
        if done.get("status") != "completed":
            raise CodexError("turn_" + str(done.get("status") or "failed"))
        return 0, done

    def handle(self, job, stop_requested=lambda:False):
        operation = job.get("operation")
        key = job.get("key")
        if not isinstance(key, str) or not SAFE_KEY.fullmatch(key) or not self.permitted():
            return {"status": "failed"}
        if job.get("projectPath") or job.get("preset"):
            return {"status": "unsupported"}
        if operation not in ("ensure_session", "turn"):
            return {"status": "unsupported"}
        requested_model = job.get("model")
        if requested_model is not None and (operation != "ensure_session" or not isinstance(requested_model,str) or not SAFE_MODEL.fullmatch(requested_model)):
            return {"status":"unsupported"}
        deadline = time.monotonic() + max(0.0, min(350, job["expiresAt"] - time.time() - 1))
        digest = hashlib.sha256(key.encode()).hexdigest()
        old = self.db.execute("SELECT operation,sid,model FROM starts WHERE key=?", (digest,)).fetchone()
        if old:
            if operation == old[0] == "ensure_session" and old[1] and requested_model == old[2]:
                return {"status":"ok","sessionId":old[1],**({"model":old[2]} if old[2] else {})}
            # That key already ran natively. Never replay it blindly.
            return {"status": "needs_user"}
        sid = job.get("sessionId")
        if operation == "turn":
            text = job.get("text")
            if not isinstance(sid, str) or not SAFE_SID.fullmatch(sid) or not isinstance(text, str) or not text.strip():
                return {"status": "failed"}
            owned = self.db.execute("SELECT model FROM owned WHERE sid=?", (sid,)).fetchone()
            if owned is None:
                return {"status": "failed"}
            requested_model = owned[0]
        try:
            client = self.connect(deadline)
            if operation == "ensure_session" and requested_model and requested_model not in self.refresh_models(deadline):
                return {"status":"unsupported"}
            model_arg = {"model":requested_model} if requested_model else {}
            if operation == "turn" and sid not in self.loaded:
                resumed = client.call("thread/resume", {"threadId":sid,"cwd":str(self.work),**model_arg},
                                      min(deadline,time.monotonic()+30))
                if requested_model and resumed.get("model") != requested_model:
                    self.drop()
                    return {"status":"unsupported"}
                self.loaded.add(sid)
            with self.db:
                self.db.execute("INSERT INTO starts (key,operation,sid,model) VALUES (?,?,NULL,?)", (digest,operation,requested_model))
            if operation == "ensure_session":
                created = client.call("thread/start", {
                    "cwd": str(self.work),
                    "approvalPolicy": "on-request",
                    "sandbox": "workspace-write",
                    **model_arg,
                }, min(deadline, time.monotonic() + 60))
                if requested_model and created.get("model") != requested_model:
                    self.drop()
                    return {"status":"unsupported"}
                thread = created.get("thread") or {}
                sid = thread.get("id") or thread.get("sessionId")
                if not isinstance(sid, str) or not SAFE_SID.fullmatch(sid):
                    raise CodexError("no_session_id")
                with self.db:
                    self.db.execute("INSERT INTO owned (sid,model) VALUES (?,?)", (sid,requested_model))
                    self.db.execute("UPDATE starts SET sid=? WHERE key=?", (sid, digest))
                self.loaded.add(sid)
                return {"status":"ok","sessionId":sid,**model_arg}
            declined, turn = self._start_turn(sid, text, deadline, stop_requested)
            text_out = _agent_text(turn)
            if declined:
                result = {"status": "needs_user"}
                if text_out:
                    result["output"] = text_out
                return result
            return {"status": "ok", "output": text_out}
        except CodexStop as exc:
            return {"status":"stopped","sessionId":sid,"stopState":exc.state}
        except CodexError as exc:
            self.drop()
            if operation == "turn" or exc.kind in ("timeout", "turn_failed", "turn_interrupted"):
                return {"status": "needs_user"}
            return {"status": "failed"}


def serve(root=bridge.ROOT, state=STATE, factory=None):
    os.umask(0o077)
    private_dir(state)
    try:
        guard = lock(state / "worker.lock")
    except BlockingIOError:
        print("ChatGPT 接入已运行。", flush=True)
        return 3
    requests = private_dir(private_dir(Path(root)) / "requests")
    grants = private_dir(Path(root) / "grants")
    agents = private_dir(Path(root) / "agents")
    status_path = state / "status.json"
    identity = state / "identity.json"
    old_identity = local_json(identity) or {}
    wid = canonical_uuid(old_identity.get("workerId"))
    if not wid or old_identity.get("paired") is True and not valid_grant(local_json(grants / (wid + ".json")), wid):
        wid = str(uuid4())
        bridge._write(identity, {"workerId": wid, "paired": False})
    grant = grants / (wid + ".json")
    request = requests / (wid + ".json")
    lane = agents / wid
    heartbeat = lane / "heartbeat.json"
    cancelled = threading.Event()

    def granted():
        return not cancelled.is_set() and valid_grant(local_json(grant), wid)

    def handle_signal(*_):
        cancelled.set()

    previous = {sig: signal.signal(sig, handle_signal) for sig in (signal.SIGINT, signal.SIGTERM)}
    provider = None
    pulse_thread = None
    try:
        provider = Provider(state, factory or (lambda cwd: Codex(cwd)), granted)
        # Startup only proves the local runtime answers; it sends no prompt and
        # does not touch the owner's account or native history.
        probe = provider.factory(provider.work)
        try:
            probe.initialize(time.monotonic() + 20)
            provider.client = probe
        except BaseException:
            probe.close()
            raise
        if not granted():
            if local_json(grant):
                status(status_path, "wrong-grant")
                print("请撤销非 ChatGPT 的关联授权后再配对。", flush=True)
                return 5
            bridge._write(request, {"id": wid, "version": 1, "name": WORKER_NAME,
                                    "adapter": ADAPTER, "supportsProjects": False,"runtime":"cli"})
            status(status_path, "awaiting-pairing")
            print("飞盒设置 → 配对授权 → ChatGPT · " + wid[-8:].upper() + " → 允许接入", flush=True)
            expiry = time.monotonic() + 900
            while request.exists() and not granted() and not cancelled.is_set() and time.monotonic() < expiry:
                cancelled.wait(.3)
            if not granted():
                status(status_path, "not-paired")
                return 4
        bridge._write(identity, {"workerId": wid, "paired": True})
        private_dir(lane)
        provider.refresh_models(time.monotonic()+10)
        inbox, outbox = private_dir(lane / "in"), private_dir(lane / "out")
        control=private_dir(lane/"cancel")

        def pulse():
            while granted():
                try:
                    bridge._write(heartbeat, {"id":wid,"version":1,"runtime":"cli","stopCommands":True,"modelChoices":provider.model_choices})
                except OSError:
                    cancelled.set()
                    break
                cancelled.wait(2.0)

        pulse_thread = threading.Thread(target=pulse, daemon=True)
        pulse_thread.start()
        status(status_path, "online")
        print("ChatGPT 已在线。只接收未绑定项目的群任务；会话保存在 ChatGPT 原生会话里。按 Control-C 断开。", flush=True)
        while granted():
            for incoming in sorted(inbox.glob("*.json"))[:32]:
                if not granted():
                    break
                job = local_json(incoming)
                if not job:
                    continue
                msgid = canonical_uuid(job.get("id"))
                expires = job.get("expiresAt")
                if not msgid or msgid + ".json" != incoming.name or job.get("version") != 1:
                    continue
                if not isinstance(expires, (int, float)) or not 0 < expires - time.time() < 800:
                    incoming.unlink(missing_ok=True)
                    continue
                # Claim once; a crash or stop can never trigger an automatic replay.
                if not incoming.exists() or not granted():
                    continue
                try:
                    incoming.unlink()
                except FileNotFoundError:
                    continue
                result = provider.handle(job,lambda:granted() and bridge.matches_stop(local_json(control/incoming.name),job))
                if granted() and time.time() < expires:
                    bridge._write(outbox / incoming.name, {**result, "id": msgid, "version": 1, "key":job.get("key")})
            cancelled.wait(.25)
        status(status_path, "offline")
        return 0
    except CodexError as exc:
        status(status_path, "cli-unavailable")
        print("ChatGPT 桌面版 Codex CLI 无法启动（" + exc.kind + "）。请确认 ChatGPT.app 已安装且已登录。", flush=True)
        return 6
    finally:
        cancelled.set()
        if pulse_thread:
            pulse_thread.join()
            heartbeat.unlink(missing_ok=True)
        request.unlink(missing_ok=True)
        if provider is not None:
            provider.close()
        for sig, handler in previous.items():
            signal.signal(sig, handler)
        os.close(guard)


def main():
    parser = argparse.ArgumentParser(description="ChatGPT 桌面版（Codex CLI）本机接入。")
    parser.add_argument("action", choices=("serve",))
    parser.parse_args()
    if not CLI.is_file() or not os.access(CLI, os.X_OK):
        print("未找到 ChatGPT.app 内置的 Codex CLI。请先安装并登录 ChatGPT 桌面版。", file=sys.stderr)
        return 2
    try:
        return serve()
    except (OSError, ValueError, sqlite3.Error):
        print("ChatGPT 本机接入文件暂不可用。请重新打开终端再运行。", file=sys.stderr)
        return 7


if __name__ == "__main__":
    sys.exit(main())
