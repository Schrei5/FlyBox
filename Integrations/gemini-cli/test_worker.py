import os
import json
import subprocess
import sys
from pathlib import Path
import tempfile
import time
import unittest
from uuid import uuid4

from acp import ACP, cli_environment
from worker import Provider, valid_grant, AGENT_ID, HERE
import flybox_bridge

def factory(cwd, overrides=None, model=None):
    return ACP([sys.executable,str(HERE/"mock_gemini.py")],cwd,{**os.environ,**(overrides or {}),**({"MOCK_MODEL":model} if model else {})})

def job(operation,key,**rest):
    return {"operation":operation,"key":key,"expiresAt":time.time()+30,**rest}

class WorkerTests(unittest.TestCase):
    def test_grant_and_process_scope(self):
        wid="417eada8-6134-4727-b44e-996156ef759a"
        obj={"id":wid,"version":1,"name":"Gemini CLI","agentId":AGENT_ID,"supportsProjects":False}
        self.assertTrue(valid_grant(obj,wid))
        self.assertFalse(valid_grant({**obj,"agentId":"com.google.GeminiMacOS"},wid))
        self.assertFalse(valid_grant({**obj,"supportsProjects":True},wid))
        os.environ["GEMINI_API_KEY"]="not-a-real-key"
        try:
            self.assertNotIn("GEMINI_API_KEY",cli_environment())
        finally:
            del os.environ["GEMINI_API_KEY"]

    def test_native_stop_exact_session(self):
        with tempfile.TemporaryDirectory() as root:
            p=Provider(Path(root),factory,lambda:True)
            try:
                sid=p.handle(job("ensure_session","create-stop"))["sessionId"]
                value=p.handle(job("turn","stop-before",sessionId=sid,text="hold-for-stop"),lambda:True)
                self.assertEqual(value["stopState"],"not_sent")
                deadline=time.monotonic()+.8
                value=p.handle(job("turn","stop-during",sessionId=sid,text="hold-for-stop"),lambda:time.monotonic()>=deadline)
                self.assertEqual(value,{"status":"stopped","sessionId":sid,"stopState":"confirmed"})
                methods=(p.work/"stub-methods").read_text().splitlines()
                self.assertEqual(methods.count("session/prompt"),1)
                self.assertEqual(methods.count("session/cancel"),1)
            finally:
                p.close()

    def test_mock_protocol_and_no_retry(self):
        with tempfile.TemporaryDirectory() as root:
            state=Path(root)
            p=Provider(state,factory,lambda:True)
            try:
                self.assertEqual(p.handle(job("ensure_session","project",projectPath="/tmp")),{"status":"unsupported"})
                self.assertEqual(p.handle(job("turn","outside",sessionId="foreign",text="fixture")),{"status":"failed"})
                create=job("ensure_session","create")
                first=p.handle(create)
                self.assertEqual(first,{"status":"ok","sessionId":"fixture-session"})
                self.assertEqual(p.handle(create),first)
                turn=job("turn","send",sessionId=first["sessionId"],text="fixture")
                self.assertEqual(p.handle(turn),{"status":"ok","output":"测试"})
                self.assertEqual(p.handle(turn),{"status":"needs_user"})
                denied=job("turn","approval",sessionId=first["sessionId"],text="permission-test")
                self.assertEqual(p.handle(denied),{"status":"needs_user"})
                self.assertEqual(p.handle(denied),{"status":"needs_user"})
            finally:
                p.close()
            p=Provider(state,factory,lambda:True)
            try:
                self.assertEqual(p.handle(turn),{"status":"needs_user"})
                self.assertEqual(p.handle(job("turn","second",sessionId=first["sessionId"],text="fixture")),{"status":"ok","output":"测试"})
                names=(p.work/"stub-methods").read_text().splitlines()
                self.assertEqual(names.count("session/new"),1)
                self.assertEqual(names.count("session/prompt"),3)
                self.assertEqual(names.count("session/load"),1)
                self.assertNotIn("authenticate",names)
            finally:
                p.close()

    def test_model_choices_from_normal_receipt_and_no_fallback(self):
        with tempfile.TemporaryDirectory() as root:
            p=Provider(Path(root),factory,lambda:True)
            try:
                self.assertEqual(p.model_choices,())
                result=p.handle(job("ensure_session","native-selected",model="mock-alt"))
                self.assertEqual(result,{"status":"ok","sessionId":"fixture-session","model":"mock-alt"})
                self.assertEqual({row["id"] for row in p.model_choices},{"mock","mock-alt"})
                self.assertEqual(p.handle(job("ensure_session","native-selected",model="mock-alt")),result)
                self.assertEqual(p.handle(job("ensure_session","unknown-native-model",model="unknown")),{"status":"unsupported"})
            finally:
                p.close()
            failing=lambda cwd,model=None:factory(cwd,{"MOCK_MODEL_MISMATCH":"1"},model=model)
            p=Provider(Path(root),failing,lambda:True)
            try:
                self.assertEqual(p.handle(job("turn","model-wrong-resume",sessionId=result["sessionId"],text="fixture")),{"status":"unsupported"})
                self.assertEqual(p.handle(job("ensure_session","model-wrong-start",model="mock-alt")),{"status":"unsupported"})
                self.assertNotIn("session/prompt",(p.work/"stub-methods").read_text())
            finally:
                p.close()

    def test_isolated_pairing_and_revoke(self):
        with tempfile.TemporaryDirectory() as root:
            base=Path(root)
            bridge=base/"bridge"
            state=base/"state"
            child=subprocess.Popen([sys.executable,"-B","-c",
                "import sys; from pathlib import Path; from test_worker import factory; from worker import serve; sys.exit(serve(Path(sys.argv[1]),Path(sys.argv[2]),factory))",
                str(bridge),str(state)],cwd=HERE,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
            def wait(what):
                deadline=time.monotonic()+7
                while time.monotonic()<deadline:
                    val=what()
                    if val:
                        return val
                    self.assertIsNone(child.poll())
                    time.sleep(.08)
                self.fail("timed out waiting for mock transport")
            try:
                pending=wait(lambda:next((bridge/"requests").glob("*.json"),None))
                req=json.loads(pending.read_text())
                self.assertEqual(req["adapter"],"Gemini CLI ACP (official local runtime)")
                self.assertFalse(req["supportsProjects"])
                lane=bridge/"agents"/req["id"]
                self.assertFalse((lane/"heartbeat.json").exists())
                grant=bridge/"grants"/pending.name
                flybox_bridge._write(grant,{"id":req["id"],"name":req["name"],"version":1,"agentId":AGENT_ID,"supportsProjects":False})
                wait(lambda:(lane/"heartbeat.json").exists())
                key=str(uuid4())
                assign={"id":key,"version":1,**job("ensure_session","fixture-transport")}
                flybox_bridge._write(lane/"in"/(key+".json"),assign)
                answer=lane/"out"/(key+".json")
                wait(lambda:answer.exists())
                self.assertEqual(json.loads(answer.read_text())["sessionId"],"fixture-session")
                grant.unlink()
                self.assertEqual(child.wait(timeout=8),0)
                self.assertFalse((lane/"heartbeat.json").exists())
            finally:
                if child.poll() is None:
                    child.terminate()
                    child.wait(timeout=5)
                child.stderr.close()

    def test_auth_required_is_not_a_success(self):
        with tempfile.TemporaryDirectory() as root:
            p=Provider(Path(root),lambda cwd:factory(cwd,{"MOCK_DENY_AUTH":"1"}),lambda:True)
            try:
                self.assertEqual(p.handle(job("ensure_session","login")),{"status":"needs_user"})
                self.assertNotIn("authenticate",(p.work/"stub-methods").read_text())
                self.assertEqual(p.db.execute("SELECT count(*) FROM owned").fetchone()[0],0)
            finally:
                p.close()

if __name__=="__main__":
    unittest.main()
