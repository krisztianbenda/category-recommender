#!/usr/bin/env bash
# One-time macOS setup (run with sudo from the repository root, after scripts/fetch-models.sh):
#   - creates the hidden service account `_catrec` and its folders (mode 700)
#   - builds the service and installs it to /opt/catrec/service
#   - installs the launchd units and the pf egress anchor
#
#   sudo deploy/macos/setup.sh [--config /opt/catrec/home/config.yaml] [--port 8443]
#   sudo deploy/macos/setup.sh --account-only     only the account and its folders, for the PKI step
#
# `_catrec` is a role account, like macOS's own `_www`: no password, no login shell, its own group,
# and a home outside /Users. It never appears in Users & Groups or at the login window.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
ACCOUNT=_catrec
HOME_DIR=/opt/catrec/home
CONFIG="$HOME_DIR/config.yaml"
ACCOUNT_ONLY=0
PORT=8443
MODELS_DIR="${CATREC_MODELS_DIR:-/opt/catrec/models}"
SERVICE_DIR=/opt/catrec/service
LLM_FILE=qwen3-8b-instruct-q4_k_m.gguf
LLM_ALIAS=qwen3-8b-instruct-q4_k_m
EMBED_FILE=bge-m3-q8_0.gguf
EMBED_ALIAS=bge-m3-q8_0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --llm-file) LLM_FILE="$2"; LLM_ALIAS="${2%.gguf}"; shift 2 ;;
    --account-only) ACCOUNT_ONLY=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# 1. Service account and its folders. UID and GID are the same, the first free one in 450-499,
#    the range macOS keeps for role accounts.
if ! id "$ACCOUNT" >/dev/null 2>&1; then
  used="$({ dscl . -list /Users UniqueID; dscl . -list /Groups PrimaryGroupID; } | awk '{print $2}')"
  ID=""
  for n in $(seq 450 499); do
    grep -qx "$n" <<<"$used" || { ID="$n"; break; }
  done
  [[ -n "$ID" ]] || { echo "no free UID/GID in 450-499 for $ACCOUNT" >&2; exit 1; }
  dscl . -create "/Groups/$ACCOUNT" PrimaryGroupID "$ID"
  dscl . -create "/Groups/$ACCOUNT" RealName "catrec service"
  dscl . -create "/Groups/$ACCOUNT" Password '*'
  dscl . -create "/Users/$ACCOUNT" UniqueID "$ID"
  dscl . -create "/Users/$ACCOUNT" PrimaryGroupID "$ID"
  dscl . -create "/Users/$ACCOUNT" RealName "catrec service"
  dscl . -create "/Users/$ACCOUNT" UserShell /usr/bin/false
  dscl . -create "/Users/$ACCOUNT" NFSHomeDirectory "$HOME_DIR"
  dscl . -create "/Users/$ACCOUNT" Password '*'
  dscl . -create "/Users/$ACCOUNT" IsHidden 1
  dscacheutil -flushcache
  id "$ACCOUNT" >/dev/null 2>&1 || { echo "could not create $ACCOUNT" >&2; exit 1; }
fi
install -d -o "$ACCOUNT" -g "$ACCOUNT" -m 700 "$HOME_DIR" "$HOME_DIR/data" /var/log/catrec
if [[ $ACCOUNT_ONLY == 1 ]]; then
  echo "$ACCOUNT and $HOME_DIR are ready. Next: the PKI step, then the config."
  exit 0
fi

[[ -f "$CONFIG" ]] || { echo "no config at $CONFIG: copy deploy/config.example.yaml there and fill it in first" >&2; exit 1; }
chown "$ACCOUNT:$ACCOUNT" "$CONFIG"
chmod 600 "$CONFIG"

LLAMA_SERVER="$(command -v llama-server || true)"
# Homebrew's node@24 is keg-only, so it is usually not on PATH. Prefer it: a node from a home
# folder (nvm, fnm) cannot be run by _catrec, which has no access to anyone's home.
NODE=/opt/homebrew/opt/node@24/bin/node
[[ -x "$NODE" ]] || NODE="$(command -v node || true)"
for bin in "$LLAMA_SERVER" "$NODE"; do
  [[ "$bin" != /Users/* ]] || { echo "$bin is in a home folder, which $ACCOUNT cannot reach (brew install llama.cpp node@24)" >&2; exit 1; }
done
[[ -x "$LLAMA_SERVER" ]] || { echo "llama-server not found (brew install llama.cpp)" >&2; exit 1; }
[[ -x "$NODE" ]] || { echo "node not found (Node.js 24 LTS: brew install node@24)" >&2; exit 1; }
for f in "$LLM_FILE" "$EMBED_FILE"; do
  [[ -f "$MODELS_DIR/$f" ]] || { echo "missing $MODELS_DIR/$f (run scripts/fetch-models.sh)" >&2; exit 1; }
done
fdesetup status | grep -q "FileVault is On" || echo "WARNING: FileVault is off; the service will refuse to start with storage.encryption=filevault" >&2

# 2. Build and install the service (no network needed once node_modules is present).
(cd "$REPO/service" && sudo -u "${SUDO_USER:-$USER}" npm ci && sudo -u "${SUDO_USER:-$USER}" npm run build)
install -d -m 755 "$SERVICE_DIR"
rsync -a --delete "$REPO/service/dist" "$REPO/service/node_modules" "$REPO/service/package.json" "$SERVICE_DIR/"
chown -R root:wheel "$SERVICE_DIR"

# 3. launchd units.
fill() {
  sed -e "s|__LLAMA_SERVER__|$LLAMA_SERVER|g" -e "s|__NODE__|$NODE|g" \
      -e "s|__MODELS_DIR__|$MODELS_DIR|g" -e "s|__LLM_FILE__|$LLM_FILE|g" -e "s|__LLM_ALIAS__|$LLM_ALIAS|g" \
      -e "s|__EMBED_FILE__|$EMBED_FILE|g" -e "s|__EMBED_ALIAS__|$EMBED_ALIAS|g" \
      -e "s|__SERVICE_DIR__|$SERVICE_DIR|g" -e "s|__CONFIG__|$CONFIG|g" -e "s|__PORT__|$PORT|g" "$1"
}
for unit in com.catrec.pf com.catrec.llm com.catrec.embeddings com.catrec.service; do
  fill "$REPO/deploy/macos/launchd/$unit.plist" > "/Library/LaunchDaemons/$unit.plist"
  chown root:wheel "/Library/LaunchDaemons/$unit.plist"
  chmod 644 "/Library/LaunchDaemons/$unit.plist"
done

# 4. pf egress anchor.
fill "$REPO/deploy/macos/pf/catrec.conf" > /etc/pf.anchors/catrec
if ! grep -q 'anchor "catrec"' /etc/pf.conf; then
  cp /etc/pf.conf "/etc/pf.conf.catrec-backup.$(date +%Y%m%d%H%M%S)"
  printf '\nanchor "catrec"\nload anchor "catrec" from "/etc/pf.anchors/catrec"\n' >> /etc/pf.conf
fi
pfctl -nf /etc/pf.conf # syntax check
pfctl -E -f /etc/pf.conf 2>/dev/null || true

for unit in com.catrec.pf com.catrec.llm com.catrec.embeddings com.catrec.service; do
  launchctl bootout system "/Library/LaunchDaemons/$unit.plist" 2>/dev/null || true
  launchctl bootstrap system "/Library/LaunchDaemons/$unit.plist"
done

echo "Installed. Check: sudo launchctl list | grep catrec ; sudo pfctl -a catrec -sr"
echo "Config: $CONFIG (owned by $ACCOUNT, mode 600). Edit it with: sudo -e $CONFIG"
