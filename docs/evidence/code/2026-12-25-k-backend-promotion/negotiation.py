"""Exercise the optional side-question handshake against an isolated ACP process."""
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path("scripts/kact").resolve()))
from session_contracts import Peer


def verify(binary):
    for client in ({}, {"aster/btw": False}, {"aster/btw": True},
                   {"aster/btw": "true"}, {"aster/btw": 1}, {"aster/btw": []}):
        with tempfile.TemporaryDirectory(prefix="ACP 能力 ") as home:
            peer = Peer(binary, Path(home).resolve())
            try:
                params = dict(protocolVersion=1, clientCapabilities={})
                if client:
                    params["_meta"] = client
                reply = peer.rpc("initialize", params)
                assert reply["id"] == peer.request and reply["jsonrpc"] == "2.0"
                if not isinstance(client.get("aster/btw", False), bool):
                    assert reply["error"]["code"] == -32602 and "result" not in reply
                elif client.get("aster/btw"):
                    assert reply["result"]["_meta"]["aster/btw"] is True
                else:
                    assert "aster/btw" not in reply["result"]["_meta"]
            finally:
                peer.close()
        print("PASS", client)


if __name__ == "__main__":
    verify(Path(sys.argv[1]).resolve(strict=True))
