#!/bin/bash
# M6 acceptance: a real unpacked MV3 extension in a real headless Chrome, driven by
# chrome-devtools-axi/chrome-devtools-mcp. Nothing is published and no visible browser window is opened.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AXI="$(command -v chrome-devtools-axi || true)"
[ -n "$AXI" ] || { echo "chrome-devtools-axi is required"; exit 2; }

minimum_kb=$((15 * 1024 * 1024))
available_kb=$(df -Pk "$ROOT" | awk 'NR==2 {print $4}')
[ "$available_kb" -gt "$minimum_kb" ] || { echo "disk floor breached: less than 15 GB free"; exit 2; }

SCRATCH="$(mktemp -d "$ROOT/.m6-acceptance.XXXXXX")"
SESSION="aib-m6-$$"
cleanup() {
  set +e
  CHROME_DEVTOOLS_AXI_SESSION="$SESSION" "$AXI" stop >/dev/null 2>&1
  case "$SCRATCH" in
    "$ROOT"/.m6-acceptance.*)
      chmod -R u+rwx "$SCRATCH" 2>/dev/null
      find "$SCRATCH" -depth -delete 2>/dev/null
      ;;
  esac
}
trap cleanup EXIT

echo "Running the BrowserExtension unit tests"
node --test "$ROOT/BrowserExtension/tests/core.test.js" "$ROOT/BrowserExtension/tests/content-script.test.js"
echo "  [PASS] extension core unit tests"

echo "Building AI Barrier"
(cd "$ROOT" && swift build -c release >/dev/null)
B="$ROOT/.build/release/ai-barrier"
FOLDER="$SCRATCH/Private"
MOVED="$SCRATCH/moved"
STATE="$SCRATCH/state"
CFG="$SCRATCH/config.json"
mkdir -p "$FOLDER" "$MOVED" "$STATE"
cp "$ROOT/BrowserExtension/tests/fixtures/protected.txt" "$FOLDER/protected.txt"
cp "$FOLDER/protected.txt" "$MOVED/renamed.bin"
cp "$ROOT/BrowserExtension/tests/fixtures/unrelated.txt" "$MOVED/unrelated.txt"

export AI_BARRIER_CONFIG="$CFG" AI_BARRIER_HOME="$STATE"
"$B" init --folder "$FOLDER" >/dev/null
"$B" browser refresh >/dev/null
MANIFEST="$STATE/browser-manifest.json"
PROTECTED_HASH=$(shasum -a 256 "$FOLDER/protected.txt" | awk '{print $1}')
jq -e --arg hash "$PROTECTED_HASH" '[.folderHashes[][]] | index($hash) != null' "$MANIFEST" >/dev/null
if rg -q -F "$FOLDER" "$MANIFEST"; then echo "manifest leaked a protected path"; exit 1; fi
echo "  [PASS] path-free manifest contains the protected content hash"

# chrome-devtools-mcp normally resolves through the machine-wide npx exec cache
# (~/.npm/_npx), which is shared with every other agent lane on this machine and is out of this
# task's control to modify — never write there. Install our own copy worktree-locally instead;
# scripts/chrome-mcp-extensions.mjs looks for it next to itself before falling back to that shared
# cache. This also sidesteps a corrupt shared entry (observed once: chrome-devtools-mcp-main.js
# truncated to its own package.json's contents) without touching it.
LOCAL_MCP_DIR="$ROOT/.m6-mcp-cache"
LOCAL_MCP_MAIN="$LOCAL_MCP_DIR/node_modules/chrome-devtools-mcp/build/src/bin/chrome-devtools-mcp-main.js"
if [ ! -s "$LOCAL_MCP_MAIN" ] || ! node --check "$LOCAL_MCP_MAIN" >/dev/null 2>&1; then
  echo "Installing a worktree-local chrome-devtools-mcp (never touches the shared npx cache)"
  rm -rf "$LOCAL_MCP_DIR"
  npm install --no-save --no-audit --no-fund --prefix "$LOCAL_MCP_DIR" chrome-devtools-mcp@1.8.0 >/dev/null
  node --check "$LOCAL_MCP_MAIN"
fi

# The production path: Chrome spawns `ai-barrier browser native-host` over stdio and the
# extension reads the hash manifest through chrome.runtime.sendNativeMessage. Chrome reads host
# declarations from <user-data-dir>/NativeMessagingHosts as well as the login user's Chrome
# directory, so the scratch profile registers the real host without touching the real Chrome.
PROFILE="$SCRATCH/chrome-profile"
mkdir -p "$PROFILE/NativeMessagingHosts"
"$B" browser install --extension "$ROOT/BrowserExtension" --native-host-dir "$PROFILE/NativeMessagingHosts" >/dev/null
HOST_JSON="$PROFILE/NativeMessagingHosts/dev.ai_barrier.browser.json"
[ -s "$HOST_JSON" ] || { echo "native messaging host declaration was not written"; exit 1; }
# Prove the host itself speaks Chrome's framing before Chrome is asked to: 4-byte little-endian
# length prefix in, one framed JSON object out, exit 0.
HOST_BIN=$(jq -r .path "$HOST_JSON")
host_reply=$(python3 - "$HOST_BIN" <<'PYEOF'
import json, struct, subprocess, sys
payload = json.dumps({"request": "manifest"}).encode()
out = subprocess.run([sys.argv[1]], input=struct.pack("<I", len(payload)) + payload,
                     stdout=subprocess.PIPE, check=True).stdout
length = struct.unpack("<I", out[:4])[0]
assert len(out) == length + 4, (len(out), length)
print(json.dumps(json.loads(out[4:])))
PYEOF
)
printf '%s\n' "$host_reply" | jq -e --arg hash "$PROTECTED_HASH" '.blockedHashes | index($hash) != null' >/dev/null \
  || { echo "native host did not return the protected hash:"; printf '%s\n' "$host_reply"; exit 1; }
echo "  [PASS] native messaging host answers Chrome's framing with the protected hash"

export AI_BARRIER_CHROME_AXI="$AXI"
export CHROME_DEVTOOLS_AXI_MCP_PATH="$ROOT/scripts/chrome-mcp-extensions.mjs"
export CHROME_DEVTOOLS_AXI_SESSION="$SESSION"
export CHROME_DEVTOOLS_AXI_USER_DATA_DIR="$PROFILE"

axi() { "$AXI" "$@"; }
snapshot_ref() {
  local label="$1"
  axi snapshot | tr -d '\000' | awk -v label="$label" 'index($0, "button \"" label "\"") {sub(/^uid=/, "", $1); print $1; exit}'
}
upload() { node "$ROOT/scripts/chrome-axi-upload.mjs" "$1" "$2"; }
install_extension() { node "$ROOT/scripts/chrome-axi-install-extension.mjs" "$1"; }
assert_eval() {
  local expected="$1" expression="$2" output
  output=$(axi eval "$expression" | tr -d '\000')
  printf '%s\n' "$output" | rg -q -F "$expected" || { printf '%s\n' "$output"; exit 1; }
}
# `open` and `newpage` both act on "the currently selected page", and a freshly started bridge
# starts with zero pages selected (even the initial about:blank tab) — every navigation fails
# with "no page is currently selected" until something selects one first.
axi_open() {
  local url="$1" out
  for _ in 1 2 3 4 5; do
    if out=$(axi open "$url" 2>&1); then printf '%s\n' "$out"; return 0; fi
    sleep 1
  done
  printf '%s\n' "$out" >&2
  return 1
}

axi start
first_page=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  first_page=$(axi pages | tr -d '\000' | awk -F, 'NR==2 {gsub(/[ \t]/, "", $1); print $1}')
  [ -n "$first_page" ] && break
  sleep 1
done
[ -n "$first_page" ] || { echo "no page appeared after starting the bridge"; axi pages; exit 1; }
axi selectpage "$first_page"

# `--load-extension` requires a Chrome relaunch and is not how this is verified; chrome-devtools-mcp
# exposes a real, headless-safe `install_extension` tool (CDP Extensions.loadUnpacked) instead,
# gated behind the --categoryExtensions=true our wrapper (chrome-mcp-extensions.mjs) turns on.
install_result=$(install_extension "$ROOT/BrowserExtension")
printf '%s\n' "$install_result" | rg -q -F "cpimhhlnleepplpojgbdedlmccbbmbmk" || { echo "install_extension did not report our extension's pinned ID:"; printf '%s\n' "$install_result"; exit 1; }

axi_open "chrome://extensions/?id=cpimhhlnleepplpojgbdedlmccbbmbmk" >/dev/null
extensions=$(axi snapshot | tr -d '\000')
printf '%s\n' "$extensions" | rg -q 'heading "AI Barrier"' || { echo "extension page did not show the AI Barrier heading:"; printf '%s\n' "$extensions"; exit 1; }
printf '%s\n' "$extensions" | rg -q 'Unpacked extension' || { echo "extension page did not report an unpacked install:"; printf '%s\n' "$extensions"; exit 1; }
echo "  [PASS] unpacked extension loaded with its stable ID"

# Ask the service worker, from the extension's own page context, where its blocked hashes came
# from. `native` proves the whole chain: sendNativeMessage -> Chrome host declaration -> the
# `ai-barrier browser native-host` wrapper -> the manifest. No offline import exists yet.
axi_open "chrome-extension://cpimhhlnleepplpojgbdedlmccbbmbmk/options.html" >/dev/null
assert_eval "NATIVE_SOURCE" "async () => {const stored=await chrome.storage.local.get(['blockedHashes']);const state=await chrome.runtime.sendMessage({type:'getProtectionState'});return state.source==='native'&&state.ok&&!Array.isArray(stored.blockedHashes)&&state.blockedHashes.includes('$PROTECTED_HASH')?'NATIVE_SOURCE':JSON.stringify({state,stored})}"
echo "  [PASS] extension read the manifest through the real native messaging host"

axi_open "chrome://version" >/dev/null
assert_eval "HEADLESS_OK" "() => navigator.userAgent.includes('HeadlessChrome') ? 'HEADLESS_OK' : navigator.userAgent"
echo "  [PASS] browser is headless"

axi_open "https://chatgpt.com/?ai-barrier-m6-acceptance" >/dev/null
sleep 0.5

make_input() {
  local id="$1" label="$2" seen="$3"
  axi eval "() => {document.getElementById('ai-barrier-upload-banner')?.remove();window['$seen']=[];const input=document.createElement('input');input.type='file';input.id='$id';input.setAttribute('aria-label','$label');input.addEventListener('change',event=>window['$seen'].push(...Array.from(event.target.files,file=>file.name)));document.documentElement.appendChild(input);return true}" >/dev/null
  snapshot_ref "$label"
}

uid=$(make_input "m6-protected" "M6 protected upload" "__m6Protected")
upload "$uid" "$FOLDER/protected.txt"
sleep 0.7
assert_eval "PROTECTED_BLOCKED" "() => {const input=document.getElementById('m6-protected'),banner=document.getElementById('ai-barrier-upload-banner')?.shadowRoot?.textContent||'';return window.__m6Protected.length===0&&input.files.length===0&&banner.includes('protected.txt')?'PROTECTED_BLOCKED':JSON.stringify({seen:window.__m6Protected,count:input.files.length,banner})}"
echo "  [PASS] protected file selection blocked before page code received it"

uid=$(make_input "m6-renamed" "M6 renamed upload" "__m6Renamed")
upload "$uid" "$MOVED/renamed.bin"
sleep 0.7
assert_eval "RENAMED_BLOCKED" "() => {const input=document.getElementById('m6-renamed'),banner=document.getElementById('ai-barrier-upload-banner')?.shadowRoot?.textContent||'';return window.__m6Renamed.length===0&&input.files.length===0&&banner.includes('renamed.bin')?'RENAMED_BLOCKED':JSON.stringify({seen:window.__m6Renamed,count:input.files.length,banner})}"
echo "  [PASS] renamed and moved copy blocked by the same content hash"

uid=$(make_input "m6-unrelated" "M6 unrelated upload" "__m6Unrelated")
upload "$uid" "$MOVED/unrelated.txt"
sleep 0.7
assert_eval "UNRELATED_ALLOWED" "() => {const input=document.getElementById('m6-unrelated'),banner=document.getElementById('ai-barrier-upload-banner');return window.__m6Unrelated.join(',')==='unrelated.txt'&&input.files.length===1&&!banner?'UNRELATED_ALLOWED':JSON.stringify({seen:window.__m6Unrelated,count:input.files.length,banner:banner?.shadowRoot?.textContent||null})}"
echo "  [PASS] unrelated file reached page code normally"

PROTECTED_B64=$(base64 < "$MOVED/renamed.bin" | tr -d '\n')
assert_eval "DROP_BLOCKED" "() => new Promise(resolve=>{document.getElementById('ai-barrier-upload-banner')?.remove();const target=document.createElement('div');let drops=0;target.addEventListener('drop',()=>drops++);document.documentElement.appendChild(target);const bytes=Uint8Array.from(atob('$PROTECTED_B64'),c=>c.charCodeAt(0)),transfer=new DataTransfer();transfer.items.add(new File([bytes],'dragged-renamed.bin'));target.dispatchEvent(new DragEvent('drop',{bubbles:true,cancelable:true,dataTransfer:transfer}));setTimeout(()=>{const banner=document.getElementById('ai-barrier-upload-banner')?.shadowRoot?.textContent||'';resolve(drops===0&&banner.includes('dragged-renamed.bin')?'DROP_BLOCKED':JSON.stringify({drops,banner}))},700)})"
echo "  [PASS] drag-and-drop path blocked protected content"

# Documented fallback case, exercised after the production path rather than instead of it: a
# profile with no reachable native host can still be given the path-free manifest by hand.
axi_open "chrome-extension://cpimhhlnleepplpojgbdedlmccbbmbmk/options.html" >/dev/null
manifest_input=$(snapshot_ref "Offline manifest import")
upload "$manifest_input" "$MANIFEST"
sleep 0.5
options_snapshot=$(axi snapshot | tr -d '\000')
printf '%s\n' "$options_snapshot" | rg -q 'Imported 1 blocked hashes' || { echo "options page did not report the imported manifest:"; printf '%s\n' "$options_snapshot"; exit 1; }
echo "  [PASS] offline manifest import remains available as a fallback"

# The options-page reset is the only recovery when the binary is already gone, and it is the one
# control that turns upload blocking off — so drive it for real. `confirm` is stubbed because a
# headless page has nobody to answer the dialog; the phrase gate and the handler are the real
# subjects here. This runs last: after it, this profile no longer blocks anything.
assert_eval "RESET_REFUSED_WITHOUT_PHRASE" "async () => {await chrome.storage.local.set({everConfigured:true,blockedHashes:['$PROTECTED_HASH']});window.confirm=()=>true;const input=document.getElementById('reset-phrase'),button=document.getElementById('reset');input.value='not the phrase';input.dispatchEvent(new Event('input',{bubbles:true}));button.click();await new Promise(r=>setTimeout(r,300));const after=await chrome.storage.local.get(['everConfigured','blockedHashes']);return after.everConfigured===true&&Array.isArray(after.blockedHashes)?'RESET_REFUSED_WITHOUT_PHRASE':JSON.stringify(after)}"
echo "  [PASS] options-page reset leaves its button disabled without the typed confirmation phrase"

# The disabled button alone proves nothing about the handler's own guard: force it enabled so the
# in-handler phrase check is the only thing that can refuse.
assert_eval "RESET_HANDLER_REFUSED_WITHOUT_PHRASE" "async () => {await chrome.storage.local.set({everConfigured:true,blockedHashes:['$PROTECTED_HASH']});window.confirm=()=>true;const input=document.getElementById('reset-phrase'),button=document.getElementById('reset');input.value='not the phrase';input.dispatchEvent(new Event('input',{bubbles:true}));button.disabled=false;button.click();await new Promise(r=>setTimeout(r,300));const after=await chrome.storage.local.get(['everConfigured','blockedHashes']);return after.everConfigured===true&&Array.isArray(after.blockedHashes)?'RESET_HANDLER_REFUSED_WITHOUT_PHRASE':JSON.stringify(after)}"
echo "  [PASS] options-page reset handler itself refuses a wrong phrase even when the button is enabled"

assert_eval "RESET_CLEARED_PROTECTION" "async () => {window.confirm=()=>true;const input=document.getElementById('reset-phrase'),button=document.getElementById('reset');input.value=AIBarrierCore.RESET_PHRASE;input.dispatchEvent(new Event('input',{bubbles:true}));if(button.disabled)return 'button still disabled after typing the phrase';button.click();await new Promise(r=>setTimeout(r,500));const after=await chrome.storage.local.get(['everConfigured','blockedHashes','protectionLog']);const logged=(after.protectionLog||[]).some(e=>e.event==='manual-reset');return after.everConfigured===undefined&&after.blockedHashes===undefined&&logged?'RESET_CLEARED_PROTECTION':JSON.stringify(after)}"
echo "  [PASS] options-page reset cleared the durable state and recorded it in the protection log"

available_kb=$(df -Pk "$ROOT" | awk 'NR==2 {print $4}')
[ "$available_kb" -gt "$minimum_kb" ] || { echo "disk floor breached during acceptance"; exit 1; }
echo "M6 browser acceptance passed: 14 checks"
