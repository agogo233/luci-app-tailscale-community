#!/bin/sh
# Tests for root/usr/libexec/tailscale-update.
#
# The worker downloads and replaces system binaries, so its pieces are
# exercised in a sandbox: the status file format (line based with the run id
# last, like the firewall worker), layout selection between the opkg package
# and the standalone install, ELF validation, backup/rollback, the version
# self-check that triggers the rollback, and the idempotent standalone init.
#
# Every path the worker touches is pointed at the sandbox before any function
# runs. reset_test() never deletes a path derived from the current variable
# values: variables are assigned first and only fixed sandbox subdirectories
# are removed, so a code path that selects /usr/bin cannot turn a reset into a
# deletion outside the sandbox.
#
# Run: sh tests/init/update-worker-test.sh

set -u

REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORKER="$REPO_ROOT/luci-app-tailscale-community/root/usr/libexec/tailscale-update"

[ -f "$WORKER" ] || { echo "cannot find $WORKER" >&2; exit 1; }

passes=0
failures=0

check() {
	local desc="$1"
	shift
	if "$@" >/dev/null 2>&1; then
		passes=$((passes + 1))
	else
		echo "  FAIL: $desc"
		failures=$((failures + 1))
	fi
}

check_false() {
	local desc="$1"
	shift
	if "$@" >/dev/null 2>&1; then
		echo "  FAIL: $desc"
		failures=$((failures + 1))
	else
		passes=$((passes + 1))
	fi
}

check_eq() {
	local desc="$1" got="$2" want="$3"
	if [ "$got" = "$want" ]; then
		passes=$((passes + 1))
	else
		echo "  FAIL: $desc (got '$got', want '$want')"
		failures=$((failures + 1))
	fi
}

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

# Load the worker's functions only. main must never run inside a test: it
# would replace the host's binaries. Dropping the final main call keeps the
# functions and path variables available for direct calls; the top level
# RUN_ID="$1" is defaulted because sourcing passes no positional argument.
sed -e '/^main "\$@"$/d' \
	-e 's|^RUN_ID="\$1"$|RUN_ID="${RUN_ID:-0}"|' \
	"$WORKER" > "$SANDBOX/worker-functions.sh"
# shellcheck disable=SC1090
. "$SANDBOX/worker-functions.sh"

FAKEBIN="$SANDBOX/fakebin"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/hexdump" <<'EOF'
#!/bin/sh
printf '%s' "${FAKE_HEXDUMP_MAGIC:-7f454c46}"
EOF
cat > "$FAKEBIN/wget" <<'EOF'
#!/bin/sh
out=''
while [ $# -gt 0 ]; do
	case "$1" in
		-O) out="$2"; shift 2 ;;
		-T) shift 2 ;;
		*) shift ;;
	esac
done
[ -n "${FAKE_WGET_FAIL:-}" ] && exit 1
[ -n "$out" ] || exit 1
printf 'fake-binary-download' > "$out"
exit 0
EOF
chmod +x "$FAKEBIN/hexdump" "$FAKEBIN/wget"
PATH="$FAKEBIN:$PATH"
export PATH

# Safe defaults before the first test: nothing may point at a system path.
STATE_FILE="$SANDBOX/state"
LOCK_DIR="$SANDBOX/lock.d"
CLI_DIR="$SANDBOX/bin-cli"
DAEMON_DIR="$SANDBOX/bin-daemon"
CLI_TARGET="$CLI_DIR/tailscale"
DAEMON="$DAEMON_DIR/tailscaled"
BACKUP_DIR="$SANDBOX/backup"
PKG_INIT="$SANDBOX/tailscale.init"
STANDALONE_INIT="$SANDBOX/tailscaled.init"
RUN_ID=77
STEP=test
REPLACED=0
mkdir -p "$CLI_DIR" "$DAEMON_DIR"

# Put every path back into the sandbox. Variables are assigned BEFORE the
# removals, and the removals use literal sandbox paths only, so a previous
# case that selected /usr/bin or /usr/sbin cannot leak into a deletion.
reset_test() {
	STATE_FILE="$SANDBOX/state"
	LOCK_DIR="$SANDBOX/lock.d"
	CLI_DIR="$SANDBOX/bin-cli"
	DAEMON_DIR="$SANDBOX/bin-daemon"
	CLI_TARGET="$CLI_DIR/tailscale"
	DAEMON="$DAEMON_DIR/tailscaled"
	BACKUP_DIR="$SANDBOX/backup"
	PKG_INIT="$SANDBOX/tailscale.init"
	STANDALONE_INIT="$SANDBOX/tailscaled.init"
	REPO=dummy
	BASE_URL="http://example.invalid"
	RUN_ID=77
	STEP=test
	REPLACED=0
	unset FAKE_WGET_FAIL FAKE_HEXDUMP_MAGIC
	rm -rf "$SANDBOX/bin-cli" "$SANDBOX/bin-daemon" "$SANDBOX/backup" "$SANDBOX/lock.d"
	rm -f "$SANDBOX/state" "$SANDBOX/tailscale.init" "$SANDBOX/tailscaled.init"
	mkdir -p "$CLI_DIR" "$DAEMON_DIR"
}

echo "test: write_state keeps the four line format and folds a message"
reset_test
write_state running download "Downloading tailscale binaries"
check_eq "state is line 1" "$(sed -n 1p "$STATE_FILE")" "running"
check_eq "step is line 2" "$(sed -n 2p "$STATE_FILE")" "download"
check_eq "message is line 3" "$(sed -n 3p "$STATE_FILE")" "Downloading tailscale binaries"
check_eq "run id is the last line" "$(tail -n1 "$STATE_FILE")" "77"
write_state failed verify "$(printf 'line1\nline2\r')"
check_eq "newline in message is folded" "$(sed -n 3p "$STATE_FILE")" "line1 line2"
check_eq "run id stays on line 4" "$(wc -l < "$STATE_FILE" | tr -d ' ')" "4"

echo "test: the layout follows the init script that owns the service"
reset_test
: > "$PKG_INIT"
select_layout
check_eq "package init selects /usr/sbin CLI" "$CLI_TARGET" "$CLI_PKG"
check_eq "package init keeps the /usr/sbin daemon" "$DAEMON" "/usr/sbin/tailscaled"
# close the window in which select_layout pointed at system paths: every
# later case may only see sandbox paths, no matter how the tests evolve
CLI_DIR="$SANDBOX/bin-cli"
DAEMON_DIR="$SANDBOX/bin-daemon"
CLI_TARGET="$CLI_DIR/tailscale"
DAEMON="$DAEMON_DIR/tailscaled"
reset_test
select_layout
check_eq "no package init selects the /usr/bin CLI" "$CLI_TARGET" "$CLI_STANDALONE"
check_eq "no package init keeps the /usr/sbin daemon" "$DAEMON" "/usr/sbin/tailscaled"
CLI_DIR="$SANDBOX/bin-cli"
DAEMON_DIR="$SANDBOX/bin-daemon"
CLI_TARGET="$CLI_DIR/tailscale"
DAEMON="$DAEMON_DIR/tailscaled"

echo "test: a good download is validated and stays in a temp file"
reset_test
FAKE_HEXDUMP_MAGIC=7f454c46
export FAKE_HEXDUMP_MAGIC
download_bin tailscale "$CLI_DIR"
unset FAKE_HEXDUMP_MAGIC
check "downloaded temp file exists" test -s "$CLI_DIR/.tailscale.new"
check "downloaded temp file is executable" test -x "$CLI_DIR/.tailscale.new"

echo "test: a non-ELF download is rejected and cleaned up"
reset_test
FAKE_HEXDUMP_MAGIC=3c68746d
export FAKE_HEXDUMP_MAGIC
( download_bin tailscale "$CLI_DIR" ) >/dev/null 2>&1
rc=$?
unset FAKE_HEXDUMP_MAGIC
check "non-ELF download exits non-zero" test "$rc" -ne 0
check_eq "non-ELF download reports failed state" "$(sed -n 1p "$STATE_FILE")" "failed"
check "temp file is removed after rejection" test ! -e "$CLI_DIR/.tailscale.new"

echo "test: a failed wget is reported and leaves no temp file"
reset_test
FAKE_WGET_FAIL=1
export FAKE_WGET_FAIL
( download_bin tailscaled "$DAEMON_DIR" ) >/dev/null 2>&1
rc=$?
unset FAKE_WGET_FAIL
check "failed download exits non-zero" test "$rc" -ne 0
check_eq "failed download reports failed state" "$(sed -n 1p "$STATE_FILE")" "failed"
check "failed download leaves no temp file" test ! -e "$DAEMON_DIR/.tailscaled.new"

echo "test: backup_current and rollback restore the previous binaries"
reset_test
printf 'old-cli' > "$CLI_TARGET"
printf 'old-daemon' > "$DAEMON"
backup_current
check "cli is backed up" test -f "$BACKUP_DIR/tailscale"
check "daemon is backed up" test -f "$BACKUP_DIR/tailscaled"
printf 'new-cli' > "$CLI_TARGET"
printf 'new-daemon' > "$DAEMON"
rollback
check_eq "cli is restored" "$(cat "$CLI_TARGET")" "old-cli"
check_eq "daemon is restored" "$(cat "$DAEMON")" "old-daemon"

echo "test: rollback with no backup removes a freshly installed binary"
reset_test
printf 'new' > "$CLI_TARGET"
rollback
check "cli is removed when there was nothing to back up" test ! -e "$CLI_TARGET"

echo "test: the version self-check gates the update"
reset_test
cat > "$CLI_TARGET" <<'EOF'
#!/bin/sh
[ "$1" = version ] && echo "1.107.344-test"
EOF
cat > "$DAEMON" <<'EOF'
#!/bin/sh
[ "$1" = --version ] && echo "1.107.344"
EOF
chmod +x "$CLI_TARGET" "$DAEMON"
check "working binaries pass verification" verify_binaries
cat > "$DAEMON" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$DAEMON"
check_false "a daemon that cannot report its version fails verification" verify_binaries
rm -f "$DAEMON"
check_false "a missing daemon fails verification" verify_binaries

echo "test: the standalone init writer is idempotent"
reset_test
ensure_standalone_init
check "standalone init is written" test -f "$STANDALONE_INIT"
check "standalone init is executable" test -x "$STANDALONE_INIT"
check "standalone init carries the firewall marker" grep -q 'TS_DEBUG_FIREWALL_MODE' "$STANDALONE_INIT"
printf '#!/bin/sh\n# TS_DEBUG_FIREWALL_MODE\n' > "$STANDALONE_INIT"
before=$(cat "$STANDALONE_INIT")
ensure_standalone_init
check_eq "a marked init is left alone" "$(cat "$STANDALONE_INIT")" "$before"

echo
echo "passed: $passes  failed: $failures"
[ "$failures" -eq 0 ]
