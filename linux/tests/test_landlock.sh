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

# Documented limit (FINDINGS §20.1): Landlock grants are hierarchical, so an ancestor of a protected
# folder gets no MAKE_* rule of its own (one would also apply inside the protected tree). New entries
# directly in that ancestor are therefore denied, while its existing files stay writable and every
# sibling subtree is unrestricted. Pin that shape so a policy change cannot silently widen or narrow it.
if "$BIN" run --config "$ROOT/config.json" -- /bin/sh -c "printf x > '$ROOT/new-in-ancestor.txt'" 2>"$ROOT/ancestor.err"; then
    echo "FAIL: Landlock allowed creating a new entry directly in the protected folder's parent (policy widened?)" >&2; exit 1
fi
test ! -e "$ROOT/new-in-ancestor.txt"
printf 'old\n' > "$ROOT/existing-in-ancestor.txt"
"$BIN" run --config "$ROOT/config.json" -- /bin/sh -c "printf new >> '$ROOT/existing-in-ancestor.txt'"
test "$(cat "$ROOT/existing-in-ancestor.txt")" = "old
new"

echo "PASS: Landlock denies protected reads/writes through descendants and symlinks while siblings remain usable"
