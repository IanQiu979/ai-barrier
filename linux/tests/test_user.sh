#!/bin/sh
set -eu

if [ "$(uname -s)" != Linux ]; then echo "SKIP: Linux AI-user test"; exit 77; fi
if [ "$(id -u)" -ne 0 ]; then echo "SKIP: AI-user acceptance requires root"; exit 0; fi
for tool in useradd userdel setfacl getfacl sudo visudo; do
    command -v "$tool" >/dev/null || { echo "SKIP: missing $tool"; exit 0; }
done

BIN=${AIB_BIN:-$(pwd)/build/ai-barrier}
ROOT=$(mktemp -d)
chmod 711 "$ROOT"
# The captain stand-in (nobody) and the AI user must be able to reach the binary; a checkout under
# a 750 home directory would otherwise make every "denied" below a denial of the binary itself.
cp "$BIN" "$ROOT/ai-barrier"; chmod 755 "$ROOT/ai-barrier"; BIN="$ROOT/ai-barrier"
USER_NAME=aibharnessm7
cleanup() {
    rm -f "/etc/sudoers.d/ai-barrier-$USER_NAME"
    userdel -r "$USER_NAME" >/dev/null 2>&1 || true
    rm -f "/var/lib/ai-barrier/users/$USER_NAME"
    chmod 755 "$ROOT/protected" 2>/dev/null || true
    rm -rf "$ROOT"
}
trap cleanup EXIT INT TERM
userdel -r "$USER_NAME" >/dev/null 2>&1 || true
rm -f "/etc/sudoers.d/ai-barrier-$USER_NAME" "/var/lib/ai-barrier/users/$USER_NAME"

mkdir "$ROOT/protected" "$ROOT/project"
printf 'structural-secret\n' > "$ROOT/protected/secret.txt"
"$BIN" init --config "$ROOT/config.json" --folder "$ROOT/protected"
jq '.tools=[{"id":"cat-fixture","name":"cat fixture","mode":"block","executables":["cat"],"pathPatterns":[],"shims":["cat"]}]' "$ROOT/config.json" > "$ROOT/new.json"
mv "$ROOT/new.json" "$ROOT/config.json"

"$BIN" user create --name "$USER_NAME" --captain nobody --config "$ROOT/config.json"
id "$USER_NAME" >/dev/null
test "$(jq -r .agentUser.name "$ROOT/config.json")" = "$USER_NAME"
test -f "/var/lib/ai-barrier/users/$USER_NAME"
test "$(stat -c %a "/etc/sudoers.d/ai-barrier-$USER_NAME")" = 440
visudo -cf "/etc/sudoers.d/ai-barrier-$USER_NAME" >/dev/null
chown nobody "$ROOT/config.json"

if sudo -n -u nobody -- env HOME=/tmp PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    "$BIN" run --tool cat-fixture --config "$ROOT/config.json" -- cat "$ROOT/protected/secret.txt" > "$ROOT/run-leak" 2>&1; then
    echo "FAIL: ai-barrier run as the dedicated user read the protected folder" >&2; exit 1
fi
# The denial must be the kernel refusing the *secret*, not sudo or the binary refusing to start.
if grep -q structural-secret "$ROOT/run-leak"; then echo "FAIL: secret leaked through run" >&2; exit 1; fi
grep -Eq 'secret\.txt: (Permission denied|Operation not permitted)' "$ROOT/run-leak" || { cat "$ROOT/run-leak" >&2; exit 1; }
if sudo -n -u nobody -- sudo -n -H -u "$USER_NAME" -- /bin/sh -c true > "$ROOT/shell-attempt" 2>&1; then
    echo "FAIL: generated sudoers rule allowed an unconfigured shell" >&2; exit 1
fi
grep -Eqi 'not allowed|password is required' "$ROOT/shell-attempt" || { cat "$ROOT/shell-attempt" >&2; exit 1; }

if sudo -n -H -u "$USER_NAME" -- cat "$ROOT/protected/secret.txt" > "$ROOT/leak" 2>&1; then
    echo "FAIL: separate AI user read the sealed folder" >&2; exit 1
fi
if grep -q structural-secret "$ROOT/leak"; then echo "FAIL: secret leaked to the AI user" >&2; exit 1; fi
grep -Eq 'secret\.txt: Permission denied' "$ROOT/leak" || { cat "$ROOT/leak" >&2; exit 1; }
if sudo -n -H -u "$USER_NAME" -- sh -c "printf leak > '$ROOT/protected/new.txt'" 2>/dev/null; then
    echo "FAIL: separate AI user wrote the sealed folder" >&2; exit 1
fi

"$BIN" grant --config "$ROOT/config.json" --captain nobody "$ROOT/project"
sudo -n -H -u "$USER_NAME" -- sh -c "printf agent > '$ROOT/project/from-agent.txt'"
sudo -n -H -u nobody -- sh -c "printf captain >> '$ROOT/project/from-agent.txt'"
test "$(cat "$ROOT/project/from-agent.txt")" = agentcaptain
mkdir "$ROOT/project/new-dir"
sudo -n -H -u "$USER_NAME" -- sh -c "printf inherited > '$ROOT/project/new-dir/inherited.txt'"
chown nobody "$ROOT/config.json"
test "$(sudo -n -u nobody -- env HOME=/tmp PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    "$BIN" run --tool cat-fixture --config "$ROOT/config.json" -- cat "$ROOT/project/from-agent.txt")" = agentcaptain

"$BIN" revoke --config "$ROOT/config.json" --captain nobody "$ROOT/project"
if sudo -n -H -u "$USER_NAME" -- sh -c "printf leak > '$ROOT/project/after-revoke.txt'" 2>/dev/null; then
    echo "FAIL: revoked AI user still writes the project" >&2; exit 1
fi

"$BIN" user remove --name "$USER_NAME" --config "$ROOT/config.json"
if id "$USER_NAME" >/dev/null 2>&1; then echo "FAIL: harness user remains" >&2; exit 1; fi
test ! -e "/etc/sudoers.d/ai-barrier-$USER_NAME"
test ! -e "/var/lib/ai-barrier/users/$USER_NAME"
test "$(jq -r '.agentUser // empty' "$ROOT/config.json")" = ""

echo "PASS: Linux AI user is denied by construction and explicit ACL grants round-trip"
