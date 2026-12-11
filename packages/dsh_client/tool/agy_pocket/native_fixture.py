import json, pathlib, sys

state=pathlib.Path(sys.argv[1]) / "synthetic_engine_state.json"
mode=sys.argv[2] if len(sys.argv)>2 else "ok"

def emit(obj):
    print(json.dumps({"jsonrpc":"2.0", **obj}), flush=True)

def chunk(sid, text):
    emit({"method":"session/update", "params":{"sessionId":sid, "update":{
        "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}}})

for line in sys.stdin:
    msg=json.loads(line)
    m=msg["method"]
    ident=msg["id"]
    p=msg["params"]
    if m=="initialize":
        result={"protocolVersion":1,"agentCapabilities":{"loadSession":True,
                   "promptCapabilities":{"embeddedContext":True}, "sessionCapabilities":{"list":{}}}}
    elif m=="session/new":
        result={"sessionId":"fixture-agy-session"}
    elif m=="session/prompt":
        assert p["sessionId"]=="fixture-agy-session"
        resource=p["prompt"][1]["resource"]
        assert resource["mimeType"]=="text/plain" and resource["uri"].endswith("/selected.txt")
        code=resource["text"].strip().split("=",1)[1]
        output="读取="+code
        chunk("different-session","WRONG")
        chunk(p["sessionId"],output)
        state.write_text(json.dumps({"id":p["sessionId"],"answer":output}))
        result={"stopReason":"cancelled" if mode=="cancel" else "end_turn"}
    elif m=="session/load":
        saved=json.loads(state.read_text())
        assert saved["id"]==p["sessionId"]
        chunk(saved["id"], saved["answer"])
        result={}
    else:
        emit({"id":ident,"error":{"code":-32601}})
        continue
    emit({"id":ident,"result":result})
