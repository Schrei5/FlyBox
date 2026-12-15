import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import flybox_bridge
from worker import Provider, Codex, valid_grant, cli_environment, AGENT_ID, HERE

MOCK = str(HERE / "mock_codex.py")


def factory(cwd):
    return Codex(cwd, [sys.executable, MOCK])


def job(operation, key, **rest):
    return {"operation": operation, "key": key, "expiresAt": time.time() + 30, **rest}


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.methods = Path(self._tmp.name) / "methods.txt"
        self.methods.write_text("")
        os.environ["MOCK_METHODS"] = str(self.methods)

    def test_grant_and_environment_scope(self):
        wid = "417eada8-6134-4727-b44e-996156ef759a"
        obj = {"id": wid, "version": 1, "name": "ChatGPT", "agentId": AGENT_ID,
               "supportsProjects": False}
        self.assertTrue(valid_grant(obj, wid))
        self.assertFalse(valid_grant({**obj, "agentId": "bridge-" + wid}, wid))
        self.assertFalse(valid_grant({**obj, "supportsProjects": True}, wid))
        self.assertFalse(valid_grant({**obj, "name": "ChatGPT CLI"}, wid))
        os.environ["CODEX_THREAD_ID"] = "host-thread"
        try:
            self.assertNotIn("CODEX_THREAD_ID", cli_environment())
        finally:
            del os.environ["CODEX_THREAD_ID"]

    def test_native_session_and_turn(self):
        p = Provider(Path(self._tmp.name), factory, lambda: True)
        try:
            self.assertEqual(p.handle(job("ensure_session", "project", projectPath="/tmp")),
                             {"status": "unsupported"})
            self.assertEqual(p.handle(job("turn", "outside", sessionId="foreign-thread", text="x")),
                             {"status": "failed"})
            create = job("ensure_session", "create")
            first = p.handle(create)
            self.assertEqual(first, {"status": "ok", "sessionId": "fixture-thread-0001"})
            self.assertEqual(p.handle(create), first)
            turn = job("turn", "send", sessionId=first["sessionId"], text="fixture")
            self.assertEqual(p.handle(turn), {"status": "ok", "output": "测试"})
            self.assertEqual(p.handle(turn), {"status": "needs_user"})
            # A restarted worker must not replay the finished key, but a fresh
            # key continues the same native thread.
            p.close()
            p = Provider(Path(self._tmp.name), factory, lambda: True)
            self.assertEqual(p.handle(turn), {"status": "needs_user"})
            second = job("turn", "second", sessionId=first["sessionId"], text="again")
            self.assertEqual(p.handle(second), {"status": "ok", "output": "测试"})
            names = self.methods.read_text().splitlines()
            self.assertEqual(names.count("thread/start"), 1)
            self.assertEqual(names.count("thread/resume"), 1)
            self.assertEqual(names.count("turn/start"), 2)
            self.assertEqual(names.count("initialize"), 2)
        finally:
            p.close()

    def test_native_stop_exact_turn(self):
        p=Provider(Path(self._tmp.name),factory,lambda:True)
        try:
            s=p.handle(job("ensure_session","create-stop"))["sessionId"]
            stopped=p.handle(job("turn","stop-before",sessionId=s,text="hold-for-stop"),lambda:True)
            self.assertEqual(stopped["stopState"],"not_sent")
            deadline=time.monotonic()+.8
            value=p.handle(job("turn","stop-during",sessionId=s,text="hold-for-stop"),lambda:time.monotonic()>=deadline)
            self.assertEqual(value,{"status":"stopped","sessionId":s,"stopState":"confirmed"})
            names=self.methods.read_text().splitlines()
            self.assertEqual(names.count("turn/start"),1)
            self.assertEqual(names.count("turn/interrupt"),1)
        finally:
            p.close()

    def test_native_approval_is_declined_not_approved(self):
        os.environ["MOCK_APPROVAL"] = "1"
        try:
            p = Provider(Path(self._tmp.name), factory, lambda: True)
            try:
                created = p.handle(job("ensure_session", "create"))
                result = p.handle(job("turn", "approval", sessionId=created["sessionId"], text="touch"))
                self.assertEqual(result["status"], "needs_user")
                self.assertIn("权限未获批准", result.get("output", ""))
                self.assertIn("response", self.methods.read_text().splitlines())
            finally:
                p.close()
        finally:
            del os.environ["MOCK_APPROVAL"]

    def test_native_model_catalog_exact_receipts_and_resume(self):
        p=Provider(Path(self._tmp.name),factory,lambda:True)
        try:
            unknown=p.handle(job("ensure_session","hidden-model",model="hidden"))
            self.assertEqual(unknown,{"status":"unsupported"})
            want=job("ensure_session","model-create",model="mock-alt")
            result=p.handle(want)
            self.assertEqual(result,{"status":"ok","sessionId":"fixture-thread-0001","model":"mock-alt"})
            self.assertEqual(p.handle(want),result)
            self.assertEqual(p.handle({**want,"model":"mock"}),{"status":"needs_user"})
            self.assertEqual({row["id"] for row in p.model_choices},{"mock","mock-alt"})
        finally:
            p.close()
        old=os.environ.pop("MOCK_MODEL_MISMATCH",None)
        os.environ["MOCK_MODEL_MISMATCH"]="1"
        p=Provider(Path(self._tmp.name),factory,lambda:True)
        try:
            turn=job("turn","model-resume-mismatch",sessionId=result["sessionId"],text="mock only")
            self.assertEqual(p.handle(turn),{"status":"unsupported"})
            self.assertEqual(p.handle(job("ensure_session","model-create-mismatch",model="mock-alt")),{"status":"unsupported"})
            self.assertNotIn("turn/start",self.methods.read_text())
        finally:
            p.close()
            if old is None:
                os.environ.pop("MOCK_MODEL_MISMATCH",None)
            else:
                os.environ["MOCK_MODEL_MISMATCH"]=old

    def test_pairing_transport_and_revoke(self):
        base = Path(self._tmp.name)
        root = base / "bridge"
        state = base / "state"
        child = subprocess.Popen(
            [sys.executable, "-B", "-c",
             "import sys; from pathlib import Path; from test_worker import factory;"
             "from worker import serve; sys.exit(serve(Path(sys.argv[1]),Path(sys.argv[2]),factory))",
             str(root), str(state)], cwd=HERE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

        def wait(what):
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                value = what()
                if value:
                    return value
                self.assertIsNone(child.poll())
                time.sleep(.08)
            self.fail("timed out waiting for mock transport")

        try:
            pending = wait(lambda: next((root / "requests").glob("*.json"), None))
            req = json.loads(pending.read_text())
            self.assertEqual(req["name"], "ChatGPT")
            self.assertFalse(req["supportsProjects"])
            lane = root / "agents" / req["id"]
            self.assertFalse((lane / "heartbeat.json").exists())
            grant = root / "grants" / pending.name
            flybox_bridge._write(grant, {"id": req["id"], "name": req["name"], "version": 1,
                                         "agentId": AGENT_ID, "supportsProjects": False})
            wait(lambda: (lane / "heartbeat.json").exists())
            key = str(uuid4())
            flybox_bridge._write(lane / "in" / (key + ".json"), {"id": key, "version": 1,
                                                                 **job("ensure_session", "tx")})
            answer = lane / "out" / (key + ".json")
            wait(lambda: answer.exists())
            self.assertEqual(json.loads(answer.read_text())["sessionId"], "fixture-thread-0001")
            grant.unlink()
            self.assertEqual(child.wait(timeout=8), 0)
            self.assertFalse((lane / "heartbeat.json").exists())
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=5)
            child.stderr.close()


if __name__ == "__main__":
    unittest.main()
