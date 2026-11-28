#!/usr/bin/env bash
set -euo pipefail

mkdir -p "$BCN_E2E_HOME/.gemini/antigravity-cli" "$BCN_E2E_HOME/.gemini/config"

python3 - "$BCN_E2E_HOME" "$BCN_E2E_MODEL" "$BCN_E2E_MCP_BIN" "$BCN_E2E_MCP_LOG" "$AI_GATEWAY_BASE_URL" "$AI_API_KEY" <<'PY'
import json, os, subprocess, sys, time
from pathlib import Path

agy_home = Path(sys.argv[1])
model, mcp_bin, mcp_log, gateway_url, api_key = sys.argv[2:7]

settings_path = agy_home / ".gemini" / "antigravity-cli" / "settings.json"
settings = {
    "modelProvider": "gemini",
    "setupComplete": True,
    "onboardingComplete": True,
    "agentMode": "",
    "toolPermission": "request-review",
    "model": f"{model}-low",
}
settings_path.write_text(json.dumps(settings, indent=2) + "\n", encoding="utf-8")
os.chmod(settings_path, 0o600)

mcp_path = agy_home / ".gemini" / "config" / "mcp_config.json"
mcp_cfg = {
    "mcpServers": {
        "test": {
            "command": mcp_bin,
            "args": [],
            "env": {
                "BCN_MCP_LOG": mcp_log,
            },
        }
    }
}
mcp_path.write_text(json.dumps(mcp_cfg, indent=2) + "\n", encoding="utf-8")
os.chmod(mcp_path, 0o600)

# Let agy discover and persist test/get_value MCP tool schema before bcn starts.
schema_path = agy_home / ".gemini" / "antigravity-cli" / "mcp" / "test" / "get_value.json"
if not schema_path.is_file():
    env = os.environ.copy()
    env.update({
        "HOME": str(agy_home),
        "USERPROFILE": str(agy_home),
        "GEMINI_API_KEY": api_key,
        "GOOGLE_GEMINI_BASE_URL": gateway_url,
        "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
    })
    proc = subprocess.Popen(
        ["agy", "acp", "--process-per-session"],
        cwd=str(agy_home),
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    assert proc.stdin is not None and proc.stdout is not None

    def rpc(req_id, method, params):
        proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n")
        proc.stdin.flush()
        for line in proc.stdout:
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if msg.get("id") == req_id:
                if "result" not in msg:
                    raise RuntimeError(f"agy discovery {method} failed: {msg}")
                return msg["result"]
        raise RuntimeError(f"agy closed before replying to {method}")

    try:
        rpc(1, "initialize", {"protocolVersion": 1})
        sess = rpc(2, "session/new", {"cwd": str(agy_home), "mcpServers": []})
        deadline = time.monotonic() + 45.0
        while time.monotonic() < deadline and not schema_path.is_file():
            time.sleep(0.25)
        if not schema_path.is_file():
            raise RuntimeError(f"timed out waiting for agy MCP tool schema at {schema_path}")
        rpc(3, "session/close", {"sessionId": sess["sessionId"]})
    finally:
        proc.stdin.close()
        proc.wait(timeout=15)
PY

cat > "$BCN_E2E_ENV_FILE" <<EOF
HOME=$BCN_E2E_HOME
USERPROFILE=$BCN_E2E_HOME
GEMINI_API_KEY=$AI_API_KEY
GOOGLE_GEMINI_BASE_URL=$AI_GATEWAY_BASE_URL
AGY_CLI_DISABLE_AUTO_UPDATE=true
EOF
