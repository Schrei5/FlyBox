"""FlyBox · opt-in Gemini CLI connector; not Gemini desktop automation."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import os
from pathlib import Path
import re
import signal
import sqlite3
import sys
import threading
import time
from uuid import UUID, uuid4

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import flybox_bridge as bridge
from acp import ACP, ACPError, ACPStop, cli_environment

WORKER_NAME = "Gemini CLI"
ADAPTER = "Gemini CLI ACP (official local runtime)"
AGENT_ID = "local.flybox.gemini-cli"
STATE = Path.home() / "Library" / "Application Support" / "FlyBox" / "GeminiCLI"
CLI = Path.home() / ".local" / "bin" / "gemini"
SAFE_KEY = re.compile(r"[A-Za-z0-9_.-]{1,160}\Z")
SAFE_SID = re.compile(r"[A-Za-z0-9_-]{1,160}\Z")
SAFE_MODEL = re.compile(r"[A-Za-z0-9_.:/-]{1,160}\Z")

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
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd
    except BaseException:
        os.close(fd)
        raise

class Provider:
    def __init__(self, directory, factory, permitted):
        self.work = private_dir(directory / "session-workspace").resolve(strict=True)
        fp = directory / "ledger.sqlite3"
        fd = os.open(fp, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        os.close(fd)
        self.db = sqlite3.connect(str(fp))
        self.db.executescript("""
          CREATE TABLE IF NOT EXISTS starts (key TEXT PRIMARY KEY, operation TEXT NOT NULL, sid TEXT);
          CREATE TABLE IF NOT EXISTS owned (sid TEXT PRIMARY KEY);
        """)
        for table in ("starts", "owned"):
            if "model" not in {row[1] for row in self.db.execute(f"PRAGMA table_info({table})")}:
                self.db.execute(f"ALTER TABLE {table} ADD COLUMN model TEXT")
        self.factory = factory
        self.permitted = permitted
        self.client = None
        self.client_model = None
        self.model_choices = ()

    def connect(self, deadline, model=None):
        if self.client is not None and model != self.client_model:
            self.drop()
        if self.client is None:
            try:
                self.client = self.factory(self.work, model=model) if model else self.factory(self.work)
                self.client_model = model
                info = self.client.initialize(min(time.monotonic()+15,deadline),self.permitted)
                if not info.get("agentCapabilities",{}).get("loadSession"):
                    raise ACPError("not_resumable")
            except BaseException:
                self.drop()
                raise
        return self.client

    def observe_models(self, result):
        # An ordinary, authenticated session response contains the native list.
        # Never open a login/session solely to discover options.
        models = result.get("models")
        if not isinstance(models,dict) or not isinstance(models.get("availableModels"),list):
            self.model_choices = ()
            return None
        seen, choices = set(), []
        for item in models["availableModels"]:
            mid = item.get("modelId") if isinstance(item,dict) else None
            if not isinstance(mid,str) or not SAFE_MODEL.fullmatch(mid) or mid in seen:
                continue
            label = item.get("name")
            label = " ".join(label.split())[:120] if isinstance(label,str) else ""
            seen.add(mid)
            choices.append({"id":mid,"label":label or mid})
        self.model_choices = tuple(choices[:40])
        actual = models.get("currentModelId")
        return actual if isinstance(actual,str) and actual in {choice["id"] for choice in self.model_choices} else None

    def drop(self):
        if self.client is not None:
            self.client.close()
            self.client = None

    def close(self):
        self.drop()
        self.db.close()

    def handle(self, job,stop_requested=lambda:False):
        operation = job.get("operation")
        key = job.get("key")
        if not isinstance(key,str) or not SAFE_KEY.fullmatch(key) or not self.permitted():
            return {"status":"failed"}
        if job.get("projectPath") or job.get("preset"):
            return {"status":"unsupported"}
        if operation not in ("ensure_session", "turn"):
            return {"status":"unsupported"}
        requested_model = job.get("model")
        if requested_model is not None and (operation != "ensure_session" or not isinstance(requested_model,str) or not SAFE_MODEL.fullmatch(requested_model)):
            return {"status":"unsupported"}
        deadline = time.monotonic() + max(0,min(350,job["expiresAt"]-time.time()-1))
        digest = hashlib.sha256(key.encode()).hexdigest()
        old = self.db.execute("SELECT operation,sid,model FROM starts WHERE key=?", (digest,)).fetchone()
        if old:
            if operation == old[0] == "ensure_session" and old[1] and requested_model == old[2]:
                return {"status":"ok","sessionId":old[1],**({"model":old[2]} if old[2] else {})}
            # A previous turn may already have run. Do not try again and never
            # cache its raw output as a way to recover it.
            return {"status":"needs_user"}
        sid = job.get("sessionId")
        if operation == "turn":
            text = job.get("text")
            if not isinstance(sid,str) or not SAFE_SID.fullmatch(sid) or not isinstance(text,str) or not text.strip():
                return {"status":"failed"}
            owner = self.db.execute("SELECT model FROM owned WHERE sid=?", (sid,)).fetchone()
            if owner is None:
                return {"status":"failed"}
            requested_model = owner[0]
        began = False
        try:
            if operation == "ensure_session" and requested_model and self.model_choices and requested_model not in {choice["id"] for choice in self.model_choices}:
                return {"status":"unsupported"}
            client = self.connect(deadline, requested_model)
            if operation == "turn" and sid not in client.loaded:
                resumed = client.call("session/load", {"sessionId":sid,"cwd":str(self.work),"mcpServers":[]},
                                      min(deadline,time.monotonic()+30), permitted=self.permitted)
                observed = self.observe_models(resumed)
                if requested_model and observed != requested_model:
                    self.drop()
                    return {"status":"unsupported"}
                client.loaded.add(sid)
            with self.db:
                self.db.execute("INSERT INTO starts (key,operation,sid,model) VALUES (?,?,NULL,?)",(digest,operation,requested_model))
            began = True
            if operation == "ensure_session":
                r = client.call("session/new", {"cwd":str(self.work),"mcpServers":[]},
                                deadline, permitted=self.permitted)
                observed = self.observe_models(r)
                if requested_model and observed != requested_model:
                    self.drop()
                    return {"status":"unsupported"}
                sid = r.get("sessionId")
                if not isinstance(sid,str) or not SAFE_SID.fullmatch(sid):
                    raise ACPError("no_session_id")
                with self.db:
                    self.db.execute("INSERT INTO owned (sid,model) VALUES (?,?)",(sid,requested_model))
                    self.db.execute("UPDATE starts SET sid=? WHERE key=?", (sid,digest))
                client.loaded.add(sid)
                return {"status":"ok","sessionId":sid,**({"model":requested_model} if requested_model else {})}
            return {"status":"ok","output":client.prompt(sid,text,deadline,self.permitted,stop_requested)}
        except ACPStop as e:
            return {"status":"stopped","sessionId":sid,"stopState":e.state}
        except ACPError as e:
            self.drop()
            # Deletion is safe only when the native Gemini CLI explicitly refused
            # session creation before any session was returned for missing auth.
            if e.kind == "native_auth_required":
                self.model_choices = ()
            if e.kind == "native_auth_required" and operation == "ensure_session" and began:
                with self.db:
                    self.db.execute("DELETE FROM starts WHERE key=? AND sid IS NULL", (digest,))
            return {"status":"needs_user" if operation == "turn" or e.kind in ("native_auth_required","approval_required","interrupted") else "failed"}

def serve(root=bridge.ROOT, state=STATE, factory=None):
    os.umask(0o077)
    private_dir(state)
    try:
        guard=lock(state/"worker.lock")
    except BlockingIOError:
        print("Gemini CLI 接入已运行。",flush=True)
        return 3
    requests = private_dir(private_dir(Path(root))/"requests")
    grants = private_dir(Path(root)/"grants")
    agents = private_dir(Path(root)/"agents")
    status_path = state/"status.json"
    identity = state/"identity.json"
    old_identity = local_json(identity) or {}
    wid = canonical_uuid(old_identity.get("workerId"))
    if not wid or old_identity.get("paired") is True and not valid_grant(local_json(grants/(wid+".json")),wid):
        wid=str(uuid4())
        bridge._write(identity, {"workerId":wid,"paired":False})
    filename=wid+".json"
    grant=grants/filename
    request=requests/filename
    lane=agents/wid
    heartbeat=lane/"heartbeat.json"
    cancelled=threading.Event()
    def granted():
        return not cancelled.is_set() and valid_grant(local_json(grant),wid)
    def handle_signal(*_):
        cancelled.set()
    previous={sig:signal.signal(sig,handle_signal) for sig in (signal.SIGINT,signal.SIGTERM)}
    provider=None
    pulse_thread=None
    try:
        def launch(cwd, model=None):
            return ACP([str(CLI),"--acp","--approval-mode","default",*(["--model",model] if model else [])],cwd)
        provider=Provider(state, factory or launch, granted)
        # An auth check would require touching the user's account. Do not call
        # session/new or authenticate just to pair. Initialize uses no prompt.
        client=provider.factory(provider.work)
        try:
            hello=client.initialize(time.monotonic()+15,lambda:not cancelled.is_set())
            if not hello.get("agentCapabilities",{}).get("loadSession"):
                raise ACPError("not_resumable")
            provider.client=client
        except BaseException:
            client.close()
            raise
        if not granted():
            if local_json(grant):
                status(status_path,"wrong-grant")
                print("请撤销非 Gemini CLI 的关联授权后再配对。",flush=True)
                return 5
            bridge._write(request,{"id":wid,"version":1,"name":WORKER_NAME,"adapter":ADAPTER,"supportsProjects":False,"runtime":"cli"})
            status(status_path,"awaiting-pairing")
            print("飞盒设置 → 配对授权 → Gemini CLI · "+wid[-8:].upper()+" → 允许接入",flush=True)
            expiry=time.monotonic()+900
            while request.exists() and not granted() and not cancelled.is_set() and time.monotonic()<expiry:
                cancelled.wait(.3)
            if not granted():
                status(status_path,"not-paired")
                return 4
        bridge._write(identity,{"workerId":wid,"paired":True})
        private_dir(lane)
        inbox,outbox=private_dir(lane/"in"),private_dir(lane/"out")
        control=private_dir(lane/"cancel")
        def pulse():
            while granted():
                try:
                    bridge._write(heartbeat,{"id":wid,"version":1,"runtime":"cli","stopCommands":True,"modelChoices":provider.model_choices})
                except OSError:
                    cancelled.set()
                    break
                cancelled.wait(2.0)
        pulse_thread=threading.Thread(target=pulse,daemon=True)
        pulse_thread.start()
        status(status_path,"online")
        print("Gemini CLI 已在线。只接收未绑定项目的群任务；会话保存在 CLI。按 Control-C 断开。",flush=True)
        while granted():
            for incoming in sorted(inbox.glob("*.json"))[:32]:
                if not granted():
                    break
                job=local_json(incoming)
                if not job:
                    continue
                msgid=canonical_uuid(job.get("id"))
                expires=job.get("expiresAt")
                if not msgid or msgid+".json" != incoming.name or job.get("version") != 1:
                    continue
                if not isinstance(expires,(int,float)) or not 0 < expires-time.time() < 800:
                    incoming.unlink(missing_ok=True)
                    continue
                # Claim once; stop or crash can never trigger auto-replay.
                if not incoming.exists() or not granted():
                    continue
                try:
                    incoming.unlink()
                except FileNotFoundError:
                    continue
                result=provider.handle(job,lambda:granted() and bridge.matches_stop(local_json(control/incoming.name),job))
                if granted() and time.time()<expires:
                    bridge._write(outbox/incoming.name,{**result,"id":msgid,"version":1,"key":job.get("key")})
            cancelled.wait(.25)
        status(status_path,"offline")
        return 0
    except ACPError as e:
        status(status_path,"cli-unavailable")
        print("Gemini CLI 无法启动 ACP（"+e.kind+"）。请检查 Gemini CLI 本机版本。",flush=True)
        return 6
    finally:
        cancelled.set()
        if pulse_thread:
            pulse_thread.join()
            heartbeat.unlink(missing_ok=True)
        request.unlink(missing_ok=True)
        if provider is not None:
            provider.close()
        for sig,h in previous.items():
            signal.signal(sig,h)
        os.close(guard)

def main():
    parser=argparse.ArgumentParser(description="Gemini CLI 本机接入，不是 Gemini 桌面版。")
    parser.add_argument("action",choices=("login","serve"))
    args=parser.parse_args()
    if not CLI.is_file() or not os.access(CLI,os.X_OK):
        print("未找到本机 Gemini CLI。请先安装官方 Gemini CLI。",file=sys.stderr)
        return 2
    if args.action=="login":
        if not sys.stdin.isatty():
            print("请在 Terminal 中手动运行登录。",file=sys.stderr)
            return 2
        # Explicit external login initiated by the owner; stdin stays attached
        # to Gemini CLI so no auth consent is processed by FlyBox.
        os.umask(0o077)
        work=private_dir(private_dir(STATE)/"session-workspace")
        os.chdir(work)
        os.execve(str(CLI),[str(CLI)],cli_environment())
    try:
        return serve()
    except (OSError, ValueError, sqlite3.Error):
        print("Gemini CLI 本机接入文件暂不可用。请重新打开终端再运行。",file=sys.stderr)
        return 7

if __name__=="__main__":
    sys.exit(main())
