#!/bin/sh
# Tests check_listeners.sh on copies of this workspace, with and without mistakes. Run it from the workspace root.
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
# A small copy of the workspace, and a cache for it.
mkdir "$dir/w"; cp -R check_listeners.sh package.lock lib examples "$dir/w/"
sed 's/, "tests", "crash_tests"//' workspace.blood > "$dir/w/workspace.blood"
export BLOOD_DB="$dir/store"
shop="$dir/w/examples/shop"; notify="$shop/notify/notify.blood"; bad=0
check() { got=$(cd "$dir/w" && sh ./check_listeners.sh "$@" 2>&1); code=$?; }
# expect <what> <exit code> <text of the last answer>
expect() {
  if [ $code = "$2" ] && printf '%s\n' "$got" | grep -qF -- "$3"; then echo "ok   $1"
  else echo "FAIL $1: exit $code instead of $2, or not: $3"; printf '%s\n' "$got" | tail -20; bad=1; fi
}
cp -R "$shop" "$dir/shop"

# The release is the first one of the changelog.
release=$(sed -n 's/^## v\([0-9.]*\).*/\1/p' CHANGELOG.md | head -n 1)
for p in tx tx_pg events events_log; do
  if grep -qF "version: \"$release\"" lib/$p/package.blood; then echo "ok   lib/$p has the version of the changelog"
  else echo "FAIL lib/$p does not have version $release"; bad=1; fi
done

# `orders` publishes and does not listen.
check; expect "complete modules, one with no listeners" 0 "ok: 4 listeners, each one is provided somewhere in a function outside the tests"
expect "  and the limit is stated" 0 "limit: this does not prove that they run"
expect "  and the version of the changelog" 0 "check_listeners.sh $release"
check app.main; expect "complete modules, by program" 0 "ok: 4 listeners, each one is provided somewhere in the programs named"

cat >> "$notify" <<'X'

@derive(events.AfterCommit)
pub fn forgotten(_e: orders.OrderPlaced) {}
@derive(events.InTransaction)
pub fn spare(_e: orders.OrderPlaced) {}
pub bundle Spare = { spare.Listener }
@derive(events.Independent)
pub fn tested(_e: orders.OrderPlaced) {}
@derive(events.AfterCommitWithoutTx)
pub fn elsewhere(_e: orders.OrderPlaced) {}
fn nothing() {}
pub fn other_program() { provide { events.internal.UpperListeners.None, elsewhere.Listener } { nothing() } }
X
cat > "$shop/notify/notify_tests.blood" <<'X'
namespace notify
@derive(events.Independent)
pub fn only_for_tests(_e: orders.OrderPlaced) {}
test "provides two" { provide { events.internal.UpperListeners.None, tested.Listener, only_for_tests.Listener } { nothing() } }
X
check
expect "a listener in no bundle" 1 "missing: notify.forgotten, in module notify (examples/shop/notify/notify.blood:"
expect "  why" 1 "it is in no bundle"
expect "a listener in a bundle that no program provides" 1 "it is in notify.Spare, but no program provides that"
expect "a listener that only a test provides" 1 "missing: notify.tested"
expect "nothing else" 1 "3 of 9 listeners would never run"
check app.main
expect "a listener that only another program provides" 1 "missing: notify.elsewhere"

# Around code that publishes nothing: the compiler does not say it, so the answer is `ok` with the limit.
rm -r "$shop"; cp -R "$dir/shop" "$shop"
cat >> "$shop/app/main.blood" <<'X'

@derive(events.Independent)
pub fn isolated(_e: orders.OrderPlaced) {}
fn noop() {}
fn unrelated() { provide { events.internal.UpperListeners.None, isolated.Listener } { noop() } }
X
check app.main; expect "a listener provided by a function that the program does not call" 1 "missing: app.isolated"
sed 's/^        migrate()?$/        migrate()?; unrelated()/' "$shop/app/main.blood" > "$dir/f" && cp "$dir/f" "$shop/app/main.blood"
check app.main; expect "a listener provided around other code is not detected" 0 "ok: 5 listeners"
expect "  and the limit is stated" 0 "limit: this does not prove that they run"

echo 'fn broken() { nowhere() }' >> "$notify"
check; expect "code that does not compile" 2 "the workspace does not compile"

rm -r "$shop"; cp -R "$dir/shop" "$shop"
for f in "$notify" "$shop/inventory/inventory.blood"; do
  sed '/^@derive(events\./d; s/, [a-z_]*\.Listener//g; s/{ [a-z_]*\.Listener }/{ Nothing.Here }/' "$f" > "$dir/f" && cp "$dir/f" "$f"
done
# A bundle cannot be empty.
printf '\npub service Nothing { fn nothing() }\npub layer Nothing.Here: Nothing { fn nothing() {} }\n' >> "$shop/inventory/inventory.blood"
check; expect "no listeners at all" 0 "ok: there are no listeners"
exit $bad
