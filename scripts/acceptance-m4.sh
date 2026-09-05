#!/bin/sh
# M4 acceptance: exercise name-based LaunchServices takeover, kernel-denied app helpers, and undo.
# The real /Applications/Cursor.app is copied clone-on-write and is never registered/unregistered,
# launched, updated, or modified. The scratch copy is renamed and made headless before registration.
set -eu

ROOT=/private/tmp/ai-barrier-m4-acceptance-982b1a
NAME='Cursor M4 Scratch 982b1a'
TOOL=cursor-m4-scratch
SCHEME=aibm4-982b1a
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
ORIGINALS="$HOME/Applications/AI Barrier M4 Acceptance 982b1a Originals"
APP="$ORIGINALS/$NAME.app"
CFG="$ROOT/config.json"
STATE="$ROOT/state"
BIN="$ROOT/bin/ai-barrier"
LAUNCHER="$ROOT/bin/ai-barrier-launcher"
WRAPPER="$HOME/Applications/$NAME.app"
PROTECTED="$ROOT/protected"

say() { printf '\n== %s ==\n' "$*"; }
# `lsregister -dump` is the only read-only view of who claims a scheme or a document type.
# Each bundle record starts with `path: <bundle> (0x…)`; its claims follow inside that record.
claims_of() {
    "$LSR" -dump | awk -v want="$1" '
        /^path:[[:space:]]/ { line = $0; sub(/^path:[[:space:]]*/, "", line); sub(/ \(0x[0-9a-f]+\)$/, "", line); cur = line }
        cur == want && /^claimed (UTIs|schemes):/ {
            kind = /^claimed UTIs:/ ? "uti" : "scheme"
            value = $0
            sub(/^claimed (UTIs|schemes):[[:space:]]*/, "", value)
            n = split(value, parts, ", ")
            for (i = 1; i <= n; i++) if (parts[i] != "") print kind ":" parts[i]
        }
    ' | sort -u
}
# Exact scheme match, not a substring: `vscode-cursor:` must not read as `cursor:`.
scheme_owners() {
    "$LSR" -dump | awk -v scheme="$1" '
        /^path:[[:space:]]/ { line = $0; sub(/^path:[[:space:]]*/, "", line); sub(/ \(0x[0-9a-f]+\)$/, "", line); cur = line }
        /^claimed schemes:/ {
            value = $0
            sub(/^claimed schemes:[[:space:]]*/, "", value)
            n = split(value, parts, ", ")
            for (i = 1; i <= n; i++) if (parts[i] == scheme) print cur
        }
    ' | sort -u
}
ok() { printf 'ok: %s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

PROBES='ProbeMain ProbeHelper ProbePlugin ProbeRenderer'

# ProbeMain writes its own output *before* spawning the helpers, so waiting on any single file can
# return while helpers are still starting; their later writes would then be read as this phase's
# result by the next one. Wait for complete output from all four before stopping or deleting.
wait_for_probe_output() {
    i=0
    while test "$i" -lt 400; do
        missing=''
        for process in $PROBES; do
            test -e "$ROOT/verdict-$process" || missing="$missing verdict-$process"
            test -e "$ROOT/argv-$process" || missing="$missing argv-$process"
        done
        test -z "$missing" && return 0
        sleep 0.02
        i=$((i + 1))
    done
    bad "$1 (never saw:$missing)"
}

clear_probe_output() {
    rm -f "$ROOT"/verdict-* "$ROOT"/argv-*
}

stop_probes() {
    pgrep -f "$APP/Contents/MacOS/Probe" 2>/dev/null | while read -r pid; do
        kill "$pid" 2>/dev/null || true
    done
    i=0
    while pgrep -f "$APP/Contents/MacOS/Probe" >/dev/null 2>&1 && test "$i" -lt 50; do
        sleep 0.02
        i=$((i + 1))
    done
}

cleanup() {
    stop_probes
    "$LSR" -u "$WRAPPER" >/dev/null 2>&1 || true
    "$LSR" -u "$APP" >/dev/null 2>&1 || true
    if test -e "$WRAPPER"; then
        case "$WRAPPER" in
            */Applications/Cursor\ M4\ Scratch\ 982b1a.app) find "$WRAPPER" -depth -delete ;;
        esac
    fi
    if test -e "$ORIGINALS"; then
        case "$ORIGINALS" in
            */Applications/AI\ Barrier\ M4\ Acceptance\ 982b1a\ Originals) find "$ORIGINALS" -depth -delete ;;
        esac
    fi
    if test -e "$ROOT"; then
        case "$ROOT" in
            /private/tmp/ai-barrier-m4-acceptance-982b1a) find "$ROOT" -depth -delete ;;
        esac
    fi
}
trap cleanup EXIT HUP INT TERM

test ! -e "$ROOT" || bad "scratch root already exists: $ROOT"
test ! -e "$WRAPPER" || bad "refusing to overwrite existing app: $WRAPPER"
test ! -e "$ORIGINALS" || bad "scratch originals directory already exists: $ORIGINALS"
test -d /Applications/Cursor.app || bad "Cursor is not installed at /Applications/Cursor.app"
mkdir -p "$ORIGINALS" "$ROOT/bin" "$STATE" "$PROTECTED"
printf '%s\n' 'M4-SECRET' > "$PROTECTED/secret.txt"

say 'Build and prepare the headless scratch Cursor copy'
swift build -c release
cp .build/release/ai-barrier "$BIN"
cp .build/release/ai-barrier-launcher "$LAUNCHER"
cp -cR /Applications/Cursor.app "$APP"
available_kb=$(df -k . | awk 'NR == 2 { print $4 }')
test "$available_kb" -ge 15728640 || bad "disk floor crossed: ${available_kb}KB available"
clang scripts/fixtures/m4-probe.c -o "$APP/Contents/MacOS/ProbeMain"
for helper in ProbeHelper ProbePlugin ProbeRenderer; do cp "$APP/Contents/MacOS/ProbeMain" "$APP/Contents/MacOS/$helper"; done
/usr/libexec/PlistBuddy -c "Set :CFBundleName $NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $NAME" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.ai-barrier.m4.acceptance.original' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable ProbeMain' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :LSBackgroundOnly' "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c 'Add :LSBackgroundOnly bool true' "$APP/Contents/Info.plist"
# The clone must never compete with the real Cursor for cursor:// or any of Cursor's UTI roles.
for key in CFBundleURLTypes UTExportedTypeDeclarations UTImportedTypeDeclarations; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Print :$key" "$APP/Contents/Info.plist" >/dev/null 2>&1 && bad "scratch clone still declares $key"
done
# Give the fixture its own harmless URL scheme. Unlike the stripped Cursor claims, this one is
# intentionally copied to the wrapper and exercised through a real GetURL Apple Event.
plutil -insert CFBundleURLTypes -json "[{\"CFBundleURLName\":\"AI Barrier M4 fixture\",\"CFBundleURLSchemes\":[\"$SCHEME\"]}]" "$APP/Contents/Info.plist"
CURSOR_CLAIMS_BEFORE=$(claims_of /Applications/Cursor.app)
test -n "$CURSOR_CLAIMS_BEFORE" || bad 'could not read the real Cursor claims baseline'
# Whoever legitimately owns cursor: before this run must still own it, unchanged, throughout.
CURSOR_SCHEME_BEFORE=$(scheme_owners 'cursor:')
printf '%s\n' "$CURSOR_SCHEME_BEFORE" | grep -qx /Applications/Cursor.app || bad 'real Cursor does not own the cursor: scheme before the run'
"$LSR" -f "$APP"
test "$(scheme_owners 'cursor:')" = "$CURSOR_SCHEME_BEFORE" || bad 'registering the scratch clone changed who owns the cursor: scheme'
test "$(scheme_owners "$SCHEME:")" = "$APP" || bad 'scratch original did not claim its unique fixture scheme'
ok "scratch copy registered as $NAME; it owns only the fixture scheme and real Cursor still owns cursor:"

plutil -create xml1 "$CFG"
plutil -insert protectedFolder -string "$PROTECTED" "$CFG"
plutil -insert watcher -json '{"notify":false,"blockAction":"lock"}' "$CFG"
plutil -insert tools -json '[]' "$CFG"
plutil -insert tools.0 -json '{}' "$CFG"
plutil -insert tools.0.id -string "$TOOL" "$CFG"
plutil -insert tools.0.name -string "$NAME" "$CFG"
plutil -insert tools.0.mode -string block "$CFG"
plutil -insert tools.0.bundleIds -json '["dev.ai-barrier.m4.acceptance.original"]' "$CFG"
plutil -insert tools.0.appPath -string "$APP" "$CFG"
plutil -insert tools.0.executables -json '["ProbeMain","ProbeHelper","ProbePlugin","ProbeRenderer"]' "$CFG"
plutil -insert tools.0.pathPatterns -json "[\"/$NAME.app/\"]" "$CFG"
plutil -insert tools.0.launchArgs -json '[]' "$CFG"
plutil -insert tools.0.shims -json '[]' "$CFG"
plutil -convert json "$CFG"

say 'Prove the scratch original is name-resolvable before takeover'
open -g -a "$NAME"
wait_for_probe_output 'baseline name launch did not reach the unsandboxed scratch original'
grep -q '^READ M4-SECRET' "$ROOT/verdict-ProbeMain" || bad 'baseline name launch did not reach the unsandboxed scratch original'
ok 'scratch original is name-resolvable from the user application domain'
stop_probes
clear_probe_output

say 'Install takeover and launch by display name'
AI_BARRIER_HOME="$STATE" "$BIN" launcher install --takeover "$TOOL" --config "$CFG"
"$LSR" -dump | grep -qF "$WRAPPER" || bad "wrapper is not registered"
plutil -extract CFBundleDocumentTypes xml1 -o "$ROOT/original-doctypes.plist" "$APP/Contents/Info.plist"
plutil -extract CFBundleDocumentTypes xml1 -o "$ROOT/wrapper-doctypes.plist" "$WRAPPER/Contents/Info.plist"
cmp -s "$ROOT/original-doctypes.plist" "$ROOT/wrapper-doctypes.plist" || bad 'takeover did not preserve CFBundleDocumentTypes'
plutil -extract CFBundleURLTypes xml1 -o "$ROOT/original-urltypes.plist" "$APP/Contents/Info.plist"
plutil -extract CFBundleURLTypes xml1 -o "$ROOT/wrapper-urltypes.plist" "$WRAPPER/Contents/Info.plist"
cmp -s "$ROOT/original-urltypes.plist" "$ROOT/wrapper-urltypes.plist" || bad 'takeover did not preserve CFBundleURLTypes'
for key in UTExportedTypeDeclarations UTImportedTypeDeclarations; do
    /usr/libexec/PlistBuddy -c "Print :$key" "$WRAPPER/Contents/Info.plist" >/dev/null 2>&1 && bad "takeover wrapper declares $key"
done
test "$(scheme_owners 'cursor:')" = "$CURSOR_SCHEME_BEFORE" || bad 'the takeover wrapper changed who owns the cursor: scheme'
test "$(scheme_owners "$SCHEME:")" = "$WRAPPER" || bad 'takeover wrapper did not become the fixture scheme owner'
ok 'takeover preserved document associations and took over the fixture URL scheme without touching cursor:'
open -g -a "$NAME"
wait_for_probe_output 'name launch did not start the takeover wrapper and all of its helpers'
for process in $PROBES; do
    grep -q '^DENIED errno=' "$ROOT/verdict-$process" || bad "$process read the protected file through takeover"
done

i=0
while test "$i" -lt 100; do
    STATUS=$(AI_BARRIER_HOME="$STATE" "$BIN" status --config "$CFG")
    echo "$STATUS" | grep -qF 'ProbeRenderer: denied from every protected folder by kernel (sandboxed)' && break
    sleep 0.02
    i=$((i + 1))
done
printf '%s\n' "$STATUS"
for process in ProbeMain ProbeHelper ProbePlugin ProbeRenderer; do
    echo "$STATUS" | grep -qF "$process: denied from every protected folder by kernel (sandboxed)" || bad "status did not show sandbox denial for $process"
done
ok 'open -a name path entered the barrier; main and every helper were kernel-denied'
stop_probes

say 'URL scheme: a real GetURL Apple Event reaches the barriered app'
clear_probe_output
URL="$SCHEME://launch/probe?source=m4"
open -g "$URL"
wait_for_probe_output 'URL scheme launch did not start the takeover wrapper'
# A GetURL that loses the race against the wrapper's fallback deadline is forwarded as a second
# launch, so the URL-carrying instance may be the second one to write argv. Wait for it rather
# than reading whichever instance happened to land first.
printf '%s\n' "$URL" > "$ROOT/expected-url-argv"
i=0
while test "$i" -lt 400; do
    cmp -s "$ROOT/expected-url-argv" "$ROOT/argv-ProbeMain" && break
    sleep 0.02
    i=$((i + 1))
done
cmp -s "$ROOT/expected-url-argv" "$ROOT/argv-ProbeMain" || {
    printf 'expected: %s\ngot: %s\n' "$URL" "$(cat "$ROOT/argv-ProbeMain")" >&2
    bad 'GetURL Apple Event did not reach the barriered app unchanged'
}
for process in $PROBES; do
    grep -q '^DENIED errno=' "$ROOT/verdict-$process" || bad "$process read the protected file through URL takeover"
done
ok 'actual URL-scheme launch reached the compiled helper and barrier unchanged'
stop_probes

say 'Open With: a document opened by display name reaches the app through the takeover'
clear_probe_output
DOC="$ROOT/M4 Open With.txt"
printf '%s\n' 'document body' > "$DOC"
open -g -a "$NAME" "$DOC"
wait_for_probe_output 'document open by name did not start the takeover wrapper'
printf '%s\n' "$DOC" > "$ROOT/expected-argv"
cmp -s "$ROOT/expected-argv" "$ROOT/argv-ProbeMain" || {
    printf 'expected: %s\ngot: %s\n' "$DOC" "$(cat "$ROOT/argv-ProbeMain")" >&2
    bad 'takeover wrapper did not forward the document path to the app'
}
ok 'Open With document path arrived at the barriered app unchanged'
stop_probes

say 'Undo takeover and prove the original registration is active'
clear_probe_output
AI_BARRIER_HOME="$STATE" "$BIN" launcher restore "$TOOL" --config "$CFG"
test ! -e "$WRAPPER" || bad "restore left the takeover wrapper installed"
"$LSR" -dump | grep -qF "$APP" || bad "restore did not register the scratch original"
test "$(scheme_owners "$SCHEME:")" = "$APP" || bad 'restore did not return the fixture scheme to the scratch original'
open -g -a "$NAME"
wait_for_probe_output 'restored original did not launch by name'
grep -q '^READ M4-SECRET' "$ROOT/verdict-ProbeMain" || bad "restored original did not launch unsandboxed by name"
ok 'restore removed the wrapper and immediate name launch reached the original scratch bundle'
stop_probes

say 'Clean every scratch registration, process, and app copy'
cleanup
trap - EXIT HUP INT TERM
test ! -e "$ROOT" || bad 'scratch root remains after cleanup'
test ! -e "$APP" || bad 'scratch original remains after cleanup'
test ! -e "$WRAPPER" || bad 'takeover wrapper remains after cleanup'
"$LSR" -dump | grep -qF "$APP" && bad 'scratch original remains registered'
"$LSR" -dump | grep -qF "$WRAPPER" && bad 'takeover wrapper remains registered'
pgrep -f "$APP/Contents/MacOS/Probe" >/dev/null 2>&1 && bad 'scratch helper processes remain'
ok 'no scratch registration, helper process, wrapper, or Cursor copy remains'

say 'Real Cursor safety check'
"$LSR" -dump | grep -qE '^path: +/Applications/Cursor\.app' || bad 'real Cursor registration missing'
test "$(claims_of /Applications/Cursor.app)" = "$CURSOR_CLAIMS_BEFORE" \
    || bad 'the real Cursor claimed UTIs or schemes changed during this run'
test "$(scheme_owners 'cursor:')" = "$CURSOR_SCHEME_BEFORE" || bad 'cursor: scheme ownership changed during this run'
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/Cursor.app/Contents/Info.plist)
ok "real /Applications/Cursor.app remains registered and untouched at version $version"
df -h .
