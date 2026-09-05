#!/bin/sh
set -eu

if [ "$(uname -s)" != Linux ]; then echo "SKIP: Landlock requires Linux"; exit 77; fi

BIN=${AIB_BIN:-$(pwd)/build/ai-barrier}
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
mkdir "$ROOT/protected" "$ROOT/open"
printf 'landlock-secret\n' > "$ROOT/protected/secret.txt"
printf 'public\n' > "$ROOT/open/public.txt"
ln -s "$ROOT/protected/secret.txt" "$ROOT/open/secret-link"

"$BIN" init --config "$ROOT/config.json" --folder "$ROOT/protected"
test "$(cat "$ROOT/protected/secret.txt")" = landlock-secret

if "$BIN" run --config "$ROOT/config.json" -- /bin/cat "$ROOT/protected/secret.txt" >"$ROOT/direct.out" 2>"$ROOT/direct.err"; then
    echo "FAIL: Landlock allowed a direct protected read" >&2; exit 1
fi
grep -Eq 'Permission denied|Operation not permitted' "$ROOT/direct.err"

if "$BIN" run --config "$ROOT/config.json" -- /bin/sh -c "cat '$ROOT/protected/secret.txt'" >"$ROOT/child.out" 2>"$ROOT/child.err"; then
    echo "FAIL: Landlock denial was not inherited by a child" >&2; exit 1
fi
grep -Eq 'Permission denied|Operation not permitted' "$ROOT/child.err"

if "$BIN" run --config "$ROOT/config.json" -- /bin/cat "$ROOT/open/secret-link" >"$ROOT/link.out" 2>"$ROOT/link.err"; then
    echo "FAIL: Landlock allowed a symlink into the protected tree" >&2; exit 1
fi
grep -Eq 'Permission denied|Operation not permitted' "$ROOT/link.err"

test "$("$BIN" run --config "$ROOT/config.json" -- /bin/cat "$ROOT/open/public.txt")" = public
"$BIN" run --config "$ROOT/config.json" -- /bin/sh -c "printf ok > '$ROOT/open/new.txt'"
test "$(cat "$ROOT/open/new.txt")" = ok

if "$BIN" run --config "$ROOT/config.json" -- /bin/sh -c "printf leak > '$ROOT/protected/new.txt'" 2>"$ROOT/write.err"; then
    echo "FAIL: Landlock allowed a protected write" >&2; exit 1
fi
test ! -e "$ROOT/protected/new.txt"

echo "PASS: Landlock denies protected reads/writes through descendants and symlinks while siblings remain usable"
