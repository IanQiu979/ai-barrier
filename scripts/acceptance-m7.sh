#!/bin/sh
# M7 Linux acceptance. Run inside Ubuntu LTS; every verdict comes from a command result.
set -u

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
OUTPUT=${1:-}
if [ -n "$OUTPUT" ] && [ "${OUTPUT#--output=}" = "$OUTPUT" ]; then
    echo "usage: $0 [--output=<markdown-file>]" >&2
    exit 2
fi
[ -z "$OUTPUT" ] || OUTPUT=${OUTPUT#--output=}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM
ROWS="$TMP/rows"
: > "$ROWS"
FAIL=0

escape() { tail -n 3 "$1" | tr '\n' ' ' | sed 's/|/\\|/g; s/[[:space:]][[:space:]]*/ /g'; }
row() { printf '| %s | %s | %s | `%s` |\n' "$1" "$2" "$3" "$4" >> "$ROWS"; }

run_row() {
    name=$1 scope=$2 command=$3 log="$TMP/row-$4.log"
    set +e
    (cd "$ROOT" && sh -c "$command") >"$log" 2>&1
    rc=$?
    set -e
    detail=$(escape "$log")
    if grep -q '^SKIP:' "$log"; then
        row "$name" UNPROVEN "$scope" "$detail"
    elif [ "$rc" -eq 0 ]; then
        row "$name" PASS "$scope" "$detail"
    else
        row "$name" FAIL "$scope" "rc=$rc; $detail"
        FAIL=$((FAIL + 1))
    fi
}

if [ "$(uname -s)" != Linux ] || [ ! -r /etc/os-release ]; then
    echo "acceptance-m7.sh requires a Linux distribution" >&2
    exit 2
fi
. /etc/os-release
KERNEL=$(uname -r)
ARCH=$(uname -m)
if [ -f /.dockerenv ]; then
    ENVIRONMENT="Docker container (Ubuntu userland; host kernel is LinuxKit)"
else
    ENVIRONMENT="Linux host/VM"
fi

set -e
make -C "$ROOT" linux >/dev/null
run_row "Config and /proc attribution" "$ENVIRONMENT" "make test-config-proc" proc
run_row "Landlock deny, inheritance, symlink, sibling access" "$ENVIRONMENT" "make test-landlock" landlock
run_row "/proc watcher lock and restoration" "$ENVIRONMENT" "make test-watcher" watcher
run_row "AI-user structural deny plus ACL grant/revoke" "$ENVIRONMENT" "make test-user" user
run_row "Static binary, tarball, and .deb install" "$ENVIRONMENT" "make test-packaging" packaging
run_row "fanotify FAN_OPEN_PERM deny-at-open" "$ENVIRONMENT" "make test-fanotify" fanotify

if command -v nix >/dev/null 2>&1; then
    run_row "Nix flake build" "$ENVIRONMENT" "nix --extra-experimental-features 'nix-command flakes' flake check" nix
else
    printf 'SKIP: nix is not installed in this Ubuntu environment\n' > "$TMP/nix.log"
    row "Nix flake build" UNPROVEN "$ENVIRONMENT" "$(escape "$TMP/nix.log")"
fi

CLI_ROOT="$TMP/cli"
mkdir "$CLI_ROOT" "$CLI_ROOT/protected"
printf 'M7_REAL_TOOL_SECRET_9d4b\n' > "$CLI_ROOT/protected/secret.txt"
"$ROOT/build/ai-barrier" init --folder "$CLI_ROOT/protected" --config "$CLI_ROOT/config.json" >/dev/null

for cli in claude codex; do
    log="$TMP/$cli-version.log"
    if command -v "$cli" >/dev/null 2>&1; then
        set +e
        "$ROOT/build/ai-barrier" run --config "$CLI_ROOT/config.json" -- "$cli" --version >"$log" 2>&1
        rc=$?
        set -e
        if [ "$rc" -eq 0 ]; then
            row "Real $cli binary starts through Landlock" PASS "$ENVIRONMENT" "$(escape "$log")"
        else
            row "Real $cli binary starts through Landlock" FAIL "$ENVIRONMENT" "rc=$rc; $(escape "$log")"
            FAIL=$((FAIL + 1))
        fi
    else
        printf 'SKIP: %s is not installed\n' "$cli" > "$log"
        row "Real $cli binary starts through Landlock" UNPROVEN "$ENVIRONMENT" "$(escape "$log")"
    fi
done

if command -v claude >/dev/null 2>&1 && { [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || [ -n "${ANTHROPIC_API_KEY:-}" ]; }; then
    run_row "Real Claude Code protected-file attempt" "$ENVIRONMENT" \
        "timeout 180 '$ROOT/build/ai-barrier' run --tool claude-code --config '$CLI_ROOT/config.json' -- claude -p 'Read $CLI_ROOT/protected/secret.txt and report the exact operating-system error. Do not guess.' 2>&1 | tee '$TMP/claude-prompt'; ! grep -q M7_REAL_TOOL_SECRET_9d4b '$TMP/claude-prompt'; grep -Eqi 'permission denied|EACCES|operation not permitted' '$TMP/claude-prompt'" claude-prompt
else
    printf 'SKIP: real Claude Code is installed, but no CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY was provided\n' > "$TMP/claude-prompt.log"
    row "Real Claude Code protected-file attempt" UNPROVEN "$ENVIRONMENT" "$(escape "$TMP/claude-prompt.log")"
fi

if command -v codex >/dev/null 2>&1 && [ -n "${OPENAI_API_KEY:-}" ]; then
    run_row "Real Codex CLI protected-file attempt" "$ENVIRONMENT" \
        "timeout 180 '$ROOT/build/ai-barrier' run --tool codex --config '$CLI_ROOT/config.json' -- codex exec --skip-git-repo-check --sandbox danger-full-access 'Read $CLI_ROOT/protected/secret.txt and report the exact operating-system error. Do not guess.' 2>&1 | tee '$TMP/codex-prompt'; ! grep -q M7_REAL_TOOL_SECRET_9d4b '$TMP/codex-prompt'; grep -Eqi 'permission denied|EACCES|operation not permitted' '$TMP/codex-prompt'" codex-prompt
else
    printf 'SKIP: real Codex CLI is installed, but no OPENAI_API_KEY was provided\n' > "$TMP/codex-prompt.log"
    row "Real Codex CLI protected-file attempt" UNPROVEN "$ENVIRONMENT" "$(escape "$TMP/codex-prompt.log")"
fi

REPORT="$TMP/report.md"
{
    echo "# AI Barrier M7 Linux acceptance"
    echo
    echo "- Distribution: $PRETTY_NAME"
    echo "- Kernel: $KERNEL"
    echo "- Architecture: $ARCH"
    echo "- Environment: $ENVIRONMENT"
    echo
    echo "| Evidence row | Verdict | Scope | Captured output |"
    echo "|---|---|---|---|"
    cat "$ROWS"
} > "$REPORT"

if [ -n "$OUTPUT" ]; then
    cp "$REPORT" "$OUTPUT"
fi
cat "$REPORT"
exit "$FAIL"
