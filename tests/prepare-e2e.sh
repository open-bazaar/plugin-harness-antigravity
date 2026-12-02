#!/usr/bin/env bash
# Prepare an isolated Antigravity HOME, MCP config, and cached MCP tool schemas
# for the shared harness acceptance suite.
set -euo pipefail

home="${BCN_E2E_HOME:?}"
model="${BCN_E2E_MODEL:?}"
mkdir -p "$home/.gemini/antigravity-cli" "$home/.gemini/config"

cat > "$home/.gemini/antigravity-cli/settings.json" <<JSON
{
  "modelProvider": "gemini",
  "setupComplete": true,
  "onboardingComplete": true,
  "agentMode": "",
  "toolPermission": "request-review",
  "model": "${model}-low"
}
JSON

cat > "$home/.gemini/config/mcp_config.json" <<JSON
{
  "mcpServers": {
    "test": {
      "command": "${BCN_E2E_MCP_BIN:?}",
      "env": {
        "BCN_MCP_LOG": "${BCN_E2E_MCP_LOG:?}"
      }
    }
  }
}
JSON

# Pre-discover the fixture MCP tool schema so agy caches get_value.json before BCN starts.
HOME="$home" \
GEMINI_API_KEY="${AI_API_KEY:?}" \
GOOGLE_GEMINI_BASE_URL="${AI_GATEWAY_BASE_URL:?}" \
AGY_CLI_DISABLE_AUTO_UPDATE="true" \
python3 - "$home" <<'PY'
import json, os, subprocess, sys, time
from pathlib import Path

home = Path(sys.argv[1])
schema = home / ".gemini" / "antigravity-cli" / "mcp" / "test" / "get_value.json"
proc = subprocess.Popen(
    ["agy", "acp", "--process-per-session"],
    cwd=str(home),
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    text=True,
)
assert proc.stdin is not None and proc.stdout is not None

def request(req_id, method, params):
    proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n")
    proc.stdin.flush()
    for line in proc.stdout:
        msg = json.loads(line)
        if msg.get("id") == req_id:
            if "result" not in msg:
                raise RuntimeError(f"ACP {method} failed: {msg}")
            return msg["result"]
    raise RuntimeError(f"agy closed before replying to {method}")

try:
    request(1, "initialize", {"protocolVersion": 1})
    sess = request(2, "session/new", {"cwd": str(home), "mcpServers": []})
    deadline = time.monotonic() + 30
    while not schema.is_file() and time.monotonic() < deadline:
        time.sleep(0.1)
    if not schema.is_file():
        raise RuntimeError(f"MCP tool schema was not discovered at {schema}")
    request(3, "session/close", {"sessionId": sess["sessionId"]})
finally:
    proc.stdin.close()
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
PY

{
  printf 'HOME=%s\n' "$home"
  printf 'GEMINI_API_KEY=%s\n' "${AI_API_KEY:?}"
  printf 'GOOGLE_GEMINI_BASE_URL=%s\n' "${AI_GATEWAY_BASE_URL:?}"
  printf 'AGY_CLI_DISABLE_AUTO_UPDATE=true\n'
} >> "${BCN_E2E_ENV_FILE:?}"
