"""Minimal Google Gemini CLI ACP stdio client. No credential access or auth RPC."""
import json
import os
import queue
import subprocess
import threading
import time

MAX_LINE = 2_000_000
MAX_OUTPUT = 44_000

class ACPStop(Exception):
    def __init__(self,state):
        self.state=state

class ACPError(Exception):
    def __init__(self, kind):
        super().__init__(kind)
        self.kind = kind

def cli_environment():
    env = dict(os.environ)
    # Use Gemini CLI's selected login, never secrets inherited by FlyBox.
    for key in ("GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS",
                "GOOGLE_GEMINI_API_KEY", "GOOGLE_GENAI_API_KEY", "GOOGLE_GEMINI_BASE_URL",
                "GOOGLE_GENAI_USE_VERTEXAI", "GEMINI_CODE_ASSIST_ENDPOINT"):
        env.pop(key, None)
    home = os.path.expanduser("~")
    env["PATH"] = ":".join([os.path.join(home, ".local/bin"), "/usr/local/bin",
                            "/opt/homebrew/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"])
    return env

class ACP:
    def __init__(self, command, cwd, env=None):
        self.proc = subprocess.Popen(command, cwd=cwd, env=env or cli_environment(),
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, start_new_session=True)
        self.messages = queue.Queue(maxsize=256)
        self.closed = threading.Event()
        self.serial = 0
        self.loaded = set()
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _put(self, message):
        while not self.closed.is_set():
            try:
                self.messages.put(message, timeout=.2)
                return
            except queue.Full:
                pass

    def _read(self):
        try:
            while not self.closed.is_set():
                line = self.proc.stdout.readline(MAX_LINE+1)
                if not line:
                    break
                if len(line) > MAX_LINE:
                    self._put(ACPError("oversize"))
                    break
                try:
                    value = json.loads(line)
                except (UnicodeError, ValueError):
                    continue
                if isinstance(value, dict):
                    self._put(value)
        except (OSError, ValueError):
            pass
        finally:
            self._put(ACPError("channel_closed"))

    def _send(self, message):
        if self.closed.is_set():
            raise ACPError("channel_closed")
        try:
            self.proc.stdin.write((json.dumps({"jsonrpc": "2.0", **message}, ensure_ascii=False)+"\n").encode())
            self.proc.stdin.flush()
        except (OSError, ValueError):
            raise ACPError("channel_closed") from None

    def call(self, method, params, deadline, *, permitted=lambda: True, update=None, stop_requested=lambda:False):
        if not permitted() or time.monotonic() >= deadline:
            raise ACPError("interrupted")
        if method=="session/prompt" and stop_requested(): raise ACPStop("not_sent")
        self.serial += 1
        request_id = self.serial
        self._send({"id": request_id, "method": method, "params": params})
        denied = False
        stop_sent=False
        stop_deadline=None
        while True:
            now=time.monotonic()
            if method=="session/prompt" and stop_requested() and stop_deadline is None:
                stop_deadline=now+5
                try:
                    self._send({"method":"session/cancel","params":{"sessionId":params["sessionId"]}})
                    stop_sent=True
                except ACPError: pass
            if stop_deadline is not None and now>=stop_deadline:
                raise ACPStop("requested" if stop_sent else "unconfirmed")
            remaining = deadline-now
            if remaining <= 0 or not permitted():
                if stop_deadline is not None: raise ACPStop("requested" if stop_sent else "unconfirmed")
                if method == "session/prompt":
                    try:
                        self._send({"method": "session/cancel", "params": {"sessionId": params["sessionId"]}})
                    except ACPError:
                        pass
                raise ACPError("interrupted")
            try:
                value = self.messages.get(timeout=min(remaining,.25))
            except queue.Empty:
                continue
            if isinstance(value, ACPError):
                raise value
            incoming = value.get("method")
            if isinstance(incoming, str) and "id" in value:
                if incoming == "session/request_permission":
                    # Do not select an allow option; the user can handle approvals
                    # in their own interactive CLI rather than through FlyBox.
                    denied = True
                    self._send({"id": value["id"], "result": {"outcome": {"outcome": "cancelled"}}})
                else:
                    self._send({"id": value["id"], "error": {"code": -32601, "message": "Not supported"}})
            elif incoming == "session/update" and update is not None:
                update(value.get("params") or {})
            elif not incoming and value.get("id") == request_id:
                if stop_deadline is not None or (method=="session/prompt" and stop_requested()):
                    reason=(value.get("result") or {}).get("stopReason")
                    if reason=="cancelled": raise ACPStop("confirmed")
                    if reason=="end_turn": raise ACPStop("already_finished")
                    raise ACPStop("requested" if stop_sent else "unconfirmed")
                if denied:
                    raise ACPError("approval_required")
                if "error" in value:
                    error = value.get("error")
                    # Never expose raw provider errors; they may contain secrets.
                    code = error.get("code") if isinstance(error, dict) else None
                    raise ACPError("native_auth_required" if code in (-32000, -32001) else "native_error")
                return value.get("result") or {}

    def initialize(self, deadline, permitted=lambda: True):
        result = self.call("initialize", {
            "protocolVersion": 1,
            "clientCapabilities": {},
            "clientInfo": {"name": "flybox", "title": "FlyBox", "version": "1"},
        }, deadline, permitted=permitted)
        agent = result.get("agentInfo") or {}
        if result.get("protocolVersion") != 1 or agent.get("name") != "gemini-cli":
            raise ACPError("not_gemini")
        return result

    def prompt(self, sid, text, deadline, permitted, stop_requested=lambda:False):
        chunks = []
        remaining = MAX_OUTPUT

        def collect(event):
            nonlocal remaining
            u = event.get("update") or {}
            if event.get("sessionId") != sid or u.get("sessionUpdate") != "agent_message_chunk":
                return
            content = u.get("content") or {}
            txt = content.get("text")
            if content.get("type") == "text" and isinstance(txt, str) and remaining > 0:
                raw = txt.encode()[:remaining]
                chunks.append(raw.decode("utf-8", errors="ignore"))
                remaining -= len(raw)

        result = self.call("session/prompt", {"sessionId": sid,
            "prompt": [{"type":"text","text":text}]}, deadline, permitted=permitted, update=collect,stop_requested=stop_requested)
        if result.get("stopReason") != "end_turn":
            raise ACPError("unconfirmed_turn")
        actual = "".join(chunks).strip()
        if not actual:
            raise ACPError("missing_output")
        return actual

    def close(self):
        self.closed.set()
        try:
            self.proc.stdin.close()
        except OSError:
            pass
        try:
            self.proc.wait(timeout=1)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=1)
        try:
            self.proc.stdout.close()
        except OSError:
            pass
