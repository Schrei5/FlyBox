"""Test-only ACP stub. Writes protocol method names to a test-local fixture."""
import json
import os
import sys

def models():
    return {"availableModels":[{"modelId":"mock","name":"Default"},{"modelId":"mock-alt","name":"Alternate"}],
            "currentModelId":"mock" if os.getenv("MOCK_MODEL_MISMATCH")=="1" else os.getenv("MOCK_MODEL","mock")}

def emit(value):
    print(json.dumps({"jsonrpc":"2.0",**value}),flush=True)

held={}
for line in sys.stdin:
    request=json.loads(line)
    mid=request.get("id")
    method=request.get("method")
    p=request.get("params") or {}
    if method is None:
        continue
    with open("stub-methods","a") as f:
        f.write(method+"\n")
    if method=="initialize":
        emit({"id":mid,"result":{"protocolVersion":1,"agentInfo":{"name":"gemini-cli"},
                                   "agentCapabilities":{"loadSession":True}}})
    elif method=="session/new":
        if os.getenv("MOCK_DENY_AUTH")=="1":
            emit({"id":mid,"error":{"code":-32000,"message":"fixture secret is not surfaced"}})
        else:
            assert p["cwd"]==os.getcwd() and p["mcpServers"]==[]
            emit({"id":mid,"result":{"sessionId":"fixture-session","models":models()}})
    elif method=="session/load":
        assert p["sessionId"]=="fixture-session"
        emit({"id":mid,"result":{"models":models()}})
    elif method=="session/cancel":
        sid=p["sessionId"]
        assert sid in held
        emit({"id":held.pop(sid),"result":{"stopReason":"cancelled"}})
    elif method=="session/prompt":
        sid=p["sessionId"]
        if p["prompt"][0]["text"]=="hold-for-stop":
            held[sid]=mid
            continue
        if p["prompt"][0]["text"]=="permission-test":
            emit({"id":"r1","method":"session/request_permission","params":{"sessionId":sid,"options":[{"optionId":"allow","kind":"allow_once"}]}})
            choice=json.loads(sys.stdin.readline())
            assert choice["result"]["outcome"]=={"outcome":"cancelled"}
        emit({"method":"session/update","params":{"sessionId":"another","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ignored"}}}})
        emit({"method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"ignored thinking"}}}})
        for text in ["测", "试"]:
            emit({"method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}}})
        emit({"id":mid,"result":{"stopReason":"end_turn"}})
