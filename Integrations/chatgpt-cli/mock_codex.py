"""Mock `codex app-server` for the FlyBox connector tests.

Speaks the same newline-delimited JSON-RPC subset the connector uses:
initialize, thread/start, thread/resume, turn/start, turn/interrupt. No model
call, no network, no credential use.
"""
import json
import os
from pathlib import Path
import sys
import threading
import time

METHODS = Path(os.environ.get("MOCK_METHODS", "/tmp/flybox-mock-codex-methods"))
STATE = {"threads": set(), "turn": 0, "held": {}}
LOCK = threading.Lock()


def record(name):
    with LOCK:
        with open(METHODS, "a", encoding="utf-8") as fh:
            fh.write(name + "\n")


def send(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def respond(request_id, result):
    send({"jsonrpc": "2.0", "id": request_id, "result": result})


def notify(method, params):
    send({"jsonrpc": "2.0", "method": method, "params": params})


def make_thread(thread_id):
    return {"id": thread_id, "sessionId": thread_id, "cwd": os.getcwd(), "model": "mock",
            "modelProvider": "openai", "status": {"type": "idle"}, "turns": []}


def run_turn(thread_id, prompt, request_id):
    STATE["turn"] += 1
    turn_number = STATE["turn"]
    turn_id = "turn-%d" % turn_number

    def worker():
        time.sleep(0.05)
        notify("turn/started", {"threadId": thread_id, "turn": {
            "id": turn_id, "status": "inProgress", "items": [], "error": None}})
        if os.environ.get("MOCK_APPROVAL") == "1":
            approve_id = 9000 + turn_number
            decision = {}
            with LOCK:
                DECISIONS[approve_id] = decision
            send({"jsonrpc": "2.0", "id": approve_id, "method": "item/commandExecution/requestApproval",
                  "params": {"threadId": thread_id, "turnId": turn_id, "itemId": "cmd-1",
                             "startedAtMs": 0, "command": "touch /tmp/flybox-outside",
                             "cwd": os.getcwd()}})
            deadline = time.time() + 5
            while time.time() < deadline and "value" not in decision:
                time.sleep(0.05)
        text = "权限未获批准" if os.environ.get("MOCK_APPROVAL") == "1" else "测试"
        notify("item/completed", {"threadId": thread_id, "turnId": turn_id, "item": {
            "type": "agentMessage", "id": "msg-1", "text": text}})
        notify("turn/completed", {"threadId": thread_id, "turn": {
            "id": turn_id, "status": "completed", "items": [
                {"type": "agentMessage", "id": "msg-1", "text": text}], "error": None}})

    if isinstance(prompt,list) and prompt and prompt[0].get("text")=="hold-for-stop":
        STATE["held"][(thread_id,turn_id)]=True
    else:
        threading.Thread(target=worker, daemon=True).start()
    respond(request_id, {"turn": {"id": turn_id, "status": "inProgress", "items": [], "error": None}})


DECISIONS = {}


def main():
    for line in sys.stdin:
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if "method" not in message:
            # A response from the connector: native approval answer.
            with LOCK:
                slot = DECISIONS.get(message.get("id"))
                if slot is not None:
                    slot["value"] = message.get("result")
            record("response")
            continue
        method = message.get("method")
        request_id = message.get("id")
        params = message.get("params") or {}
        record(method)
        if method == "initialize":
            respond(request_id, {"userAgent": "mock-codex", "codexHome": os.path.expanduser("~/.codex"),
                                 "platformFamily": "unix", "platformOs": "macos"})
        elif method == "model/list":
            if params.get("cursor") == "continue":
                respond(request_id, {"data":[{"model":"mock-alt","displayName":"Alternate","hidden":False}],"nextCursor":None})
            else:
                respond(request_id, {"data":[{"model":"mock","displayName":"Default native","hidden":False},
                                              {"model":"hidden","displayName":"Invisible","hidden":True}],"nextCursor":"continue"})
        elif method == "thread/start":
            thread_id = "fixture-thread-0001"
            STATE["threads"].add(thread_id)
            observed = "mock" if os.environ.get("MOCK_MODEL_MISMATCH") == "1" else params.get("model") or "mock"
            respond(request_id, {"thread":make_thread(thread_id),"model":observed})
            notify("thread/started", {"thread": make_thread(thread_id)})
        elif method == "thread/resume":
            thread_id = params.get("threadId")
            if not (isinstance(thread_id, str) and thread_id.startswith("fixture-")):
                send({"jsonrpc": "2.0", "id": request_id,
                      "error": {"code": -32600, "message": "no rollout found for thread id " + str(thread_id)}})
            else:
                observed = "mock" if os.environ.get("MOCK_MODEL_MISMATCH") == "1" else params.get("model") or "mock"
                respond(request_id, {"thread":make_thread(thread_id),"model":observed})
        elif method == "turn/start":
            run_turn(params.get("threadId"), params.get("input"), request_id)
        elif method == "turn/interrupt":
            pair=(params.get("threadId"),params.get("turnId"))
            if pair in STATE["held"]:
                del STATE["held"][pair]
                respond(request_id,{})
                notify("turn/completed",{"threadId":pair[0],"turn":{"id":pair[1],"status":"interrupted","items":[]}})
            else:
                send({"jsonrpc":"2.0","id":request_id,"error":{"code":-32000,"message":"invalid turn target"}})
        else:
            send({"jsonrpc": "2.0", "id": request_id,
                  "error": {"code": -32601, "message": "unknown method " + str(method)}})


if __name__ == "__main__":
    main()
