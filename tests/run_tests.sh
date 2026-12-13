#!/bin/bash
# Plain-bash test suite. Runs against a temp copy of the repo with stub binaries
# first on PATH; nothing touches the network, systemd or the real machine.
# Root-only paths are exercised under `fakeroot` (required for those tests).
#
# Usage: tests/run_tests.sh

set -uo pipefail
REPO="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REAL_BASH="$(command -v bash)"
# The operator account: FAHClient runs as the owner of install.sh, so fixtures need a non-root owner.
U="$(id -u)"; UN="$(id -un)"; export U UN
[[ $U != 0 ]] || { echo "run the tests as a normal user (root-only paths use fakeroot)"; exit 1; }

pass=0 fail=0
ok()   { pass=$((pass + 1)); echo "  ok   $1"; }
nok()  { fail=$((fail + 1)); echo "  FAIL $1"; [[ -n ${2:-} ]] && sed 's/^/       | /' <<<"$2"; }

# expect NAME EXPECTED_EXIT [grep-pattern-in-output] -- uses $out and $rc
expect() {
	local name="$1" want="$2" pat="${3:-}"
	if [[ $rc != "$want" ]]; then nok "$name (exit $rc, wanted $want)" "$out"; return; fi
	if [[ -n $pat ]] && ! grep -qE -- "$pat" <<<"$out"; then nok "$name (missing /$pat/)" "$out"; return; fi
	ok "$name"
}
expect_log() { # NAME FILE PATTERN  /  NAME FILE !PATTERN
	local name="$1" file="$2" pat="$3"
	if [[ $pat == '!'* ]]; then
		! grep -qE -- "${pat#!}" "$file" 2>/dev/null && ok "$name" || nok "$name (unexpected /${pat#!}/)" "$(cat "$file")"
	else
		grep -qE -- "$pat" "$file" 2>/dev/null && ok "$name" || nok "$name (missing /$pat/)" "$(cat "$file" 2>/dev/null)"
	fi
}

# --- fixture ---------------------------------------------------------------
STUBS="$TMP/stubs"
mkdir -p "$STUBS"
CALLS="$TMP/calls.log"
mkstub() { printf '#!%s\n%s\n' "$REAL_BASH" "$2" >"$STUBS/$1"; chmod +x "$STUBS/$1"; }
rec='echo "$(basename "$0") $*" >>"$CALLS"'
mkstub sleep      "$rec; /usr/bin/sleep 0.2"
mkstub wakeonlan  "$rec"
mkstub ping       "$rec; [[ \${PING_FAIL:-0} == 1 ]] && exit 1; exit 0"
mkstub nc         "$rec; [[ \${NC_FAIL:-0} == 1 ]] && exit 1; exit 0"
mkstub cpupower   "$rec; exit \${CPUPOWER_RC:-0}"
mkstub systemctl  "$rec"
mkstub poweroff_stub "$rec"
mkstub FAHClient  "$rec; [[ \${1:-} == --send-unpause && \${UNPAUSE_FAIL:-0} == 1 ]] && exit 1; [[ \${1:-} == --send-pause && -n \${PAUSE_TOUCH:-} ]] && touch \"\$PAUSE_TOUCH\"; [[ \${1:-} == --send-* ]] && exit 0; [[ \${FAH_DIES:-0} == 1 ]] && exit 1; exec /usr/bin/sleep 2 >/dev/null 2>&1"
mkstub runuser    "$rec; shift; shift; shift; exec \"\$@\""
mkstub ps         'if [[ -n ${FAKE_PS_FILE:-} && -e $FAKE_PS_FILE ]]; then cat "$FAKE_PS_FILE"; else printf "%s\n" "${FAKE_PS:-}"; fi'
mkstub pgrep      'for a; do :; done; for p in ${FAKE_PROCS:-}; do [[ $p == "$a" ]] && exit 0; done; exit 1'
mkstub gpu_hook   "$rec; exit \${GPU_RC:-0}"
mkstub cpu_hook   "$rec; exit \${CPU_RC:-0}"
export CALLS

new_proj() { # -> $P (fresh copy of the repo, path containing a space)
	P="$TMP/my proj $RANDOM"
	mkdir -p "$P"
	(cd "$REPO" && tar --exclude=.git --exclude=tests --exclude=dist --exclude=conf/config.json --exclude=deploy/conf/space-heater.conf -cf - .) | tar -xf - -C "$P"
	mkdir -p "$P/conf"
	: >"$CALLS"
}
run() { out="$("$@" 2>&1 </dev/null)"; rc=$?; }
env_run() { # run a command with stubs first on PATH
	PATH="$STUBS:$PATH" run "$@"
}

good_controller_conf() {
	cat >"$P/conf/config.json" <<'EOF'
{"hostname":"box.lan","host_mac":"aa:bb:cc:dd:ee:ff","startup_timeout":1,"wake_delay":5,"ping_interval":1,"ping_timeout":2,"ssh_port":2222}
EOF
}
good_deploy_conf() {
	: >"$P/deploy/conf/config.xml"
	cat >"$P/deploy/conf/space-heater.conf" <<EOF
FAH_CONFIG="conf/config.xml"
RUN_SECONDS=100
POWEROFF_CMD="$STUBS/poweroff_stub --now"
FAH_ARGS="--gpu=true"
STARTUP_DELAY=0
EOF
	chmod 644 "$P/deploy/conf/space-heater.conf"
}
fr() { # run under fakeroot with stubs first on PATH; the install dir (and scripts/, conf/) and install.sh appear owned by $U
	local a dir=""
	for a in "$@"; do
		if [[ -f $a/install.sh ]]; then dir="$a"; break
		elif [[ -f $a && -f "$(dirname "$a")/install.sh" ]]; then dir="$(dirname "$a")"; break
		elif [[ -f $a && -f "$(dirname "$(dirname "$a")")/install.sh" ]]; then dir="$(dirname "$(dirname "$a")")"; break; fi
	done
	if [[ -n $dir ]]; then
		PATH="$STUBS:$PATH" run fakeroot -- "$REAL_BASH" -c 'chown "$U" "$1" "$1/scripts" "$1/conf" "$1/install.sh"; shift; exec "$@"' _ "$dir" "$@"
	else
		PATH="$STUBS:$PATH" run fakeroot -- "$@"
	fi
}

# ============================== controller ==================================
echo "die: message does not include the exit-code argument"
new_proj
env_run "$P/scripts/wake.sh" --check;                      expect "no stray exit code in message" 2 "does not exist: .+ \(copy conf/config.json.template to conf/config.json, or pass a path\)$"

echo "controller: config validation"
new_proj
env_run "$P/scripts/wake.sh" --check;                      expect "missing default config -> exit 2" 2 "config file does not exist"
echo '{bad' >"$P/conf/config.json"
env_run "$P/scripts/wake.sh" --check;                      expect "invalid JSON -> exit 2" 2 "not a valid JSON object.*(parse error|Invalid)"
echo '{"hostname":"-oProxyCommand=x","host_mac":"zz","startup_timeout":0,"typo_key":1}' >"$P/conf/config.json"
env_run "$P/scripts/wake.sh" --check
expect "bad values reported together" 2 "hostname.*not a valid"
grep -q "host_mac" <<<"$out" && grep -q "startup_timeout" <<<"$out" && grep -q "typo_key" <<<"$out" && ok "all problems listed at once" || nok "all problems listed at once" "$out"
good_controller_conf
env_run "$P/scripts/wake.sh" --check;                      expect "valid config --check -> 0" 0 "OK"
(cd / && env_run "$P/scripts/wake.sh" --check);            expect "works from another cwd" 0
ln -s "$P/scripts/wake.sh" "$TMP/wake-link"
env_run "$TMP/wake-link" --check;                  expect "works via symlink" 0

echo "controller: config file argument"
new_proj; good_controller_conf
cp "$P/conf/config.json" "$TMP/alt.json"; sed -i 's/box.lan/alt.lan/' "$TMP/alt.json"
rm "$P/conf/config.json"
env_run "$P/scripts/wake.sh" --check "$TMP/alt.json";      expect "explicit config works with no default present" 0 "alt.json"
(cd "$TMP" && env_run "$P/scripts/wake.sh" "$TMP/alt.json" --check); expect "flag order does not matter" 0
(cd "$TMP" && env_run "$P/scripts/wake.sh" --check alt.json);        expect "relative config path is relative to cwd" 0
good_controller_conf
SPACE_HEATER_CONFIG="$TMP/alt.json" env_run "$P/scripts/wake.sh" --check; expect "env var used when no arg" 0 "alt.json"
SPACE_HEATER_CONFIG="$TMP/nope.json" env_run "$P/scripts/wake.sh" --check "$TMP/alt.json"; expect "arg wins over env var" 0
env_run "$P/scripts/wake.sh" --check "$TMP/nope.json";     expect "nonexistent file -> 2, no traceback" 2 "does not exist: .*nope.json"
env_run "$P/scripts/wake.sh" --check "$TMP";               expect "directory -> 2" 2 "is a directory"
: >"$TMP/empty.json"
env_run "$P/scripts/wake.sh" --check "$TMP/empty.json";    expect "empty file -> 2" 2 "is empty"
echo '[1,2]' >"$TMP/arr.json"
env_run "$P/scripts/wake.sh" --check "$TMP/arr.json";      expect "JSON non-object -> 2" 2 "not a valid JSON object"
cp "$TMP/alt.json" "$TMP/locked.json"; chmod 000 "$TMP/locked.json"
if [[ $EUID -ne 0 ]]; then
	env_run "$P/scripts/wake.sh" --check "$TMP/locked.json"; expect "unreadable file -> 2" 2 "not readable"
fi
env_run "$P/scripts/wake.sh" --check "$TMP/alt.json" "$TMP/arr.json"; expect "two config files -> 2" 2 "more than one config"
env_run "$P/scripts/wake.sh" --bogus;                      expect "unknown option -> 2" 2 "unknown option: --bogus"
env_run "$P/scripts/wake.sh" --help;                       expect "--help -> 0" 0 "usage: wake.sh"
env_run "$P/scripts/wake.sh" "$TMP/nope.json";             expect "bad config: no WoL sent" 2
expect_log "WoL not sent on config error" "$CALLS" "!wakeonlan"
: >"$CALLS"; env_run "$P/scripts/wake.sh" "$TMP/alt.json"; expect "full run with explicit config" 0 "alt.lan"

echo "controller: dependency checks"
mkdir -p "$TMP/emptybin" "$TMP/corebin"
for c in readlink dirname basename mkdir; do ln -sf "$(command -v "$c")" "$TMP/corebin/$c"; done   # only what lib/common.sh needs to start
out="$(/usr/bin/env -i PATH="$TMP/corebin" "$REAL_BASH" "$P/scripts/wake.sh" --check 2>&1)"; rc=$?
expect "all missing deps listed" 3 "jq \(apt package: jq\)"
grep -q "wakeonlan" <<<"$out" && grep -q "netcat-openbsd" <<<"$out" && ok "lists every missing binary + package" || nok "lists every missing binary + package" "$out"

echo "controller: wake flow"
new_proj; good_controller_conf
env_run "$P/scripts/wake.sh";                              expect "happy path -> 0" 0 "is up"
expect_log "WoL sent to configured MAC" "$CALLS" "wakeonlan aa:bb:cc:dd:ee:ff"
expect_log "uses wake_delay" "$CALLS" "sleep 5"
expect_log "uses configured ssh port" "$CALLS" "nc -zv -w 2 box.lan 2222"
touch "$P/wake.hold"; : >"$CALLS"
env_run "$P/scripts/wake.sh";                              expect "hold file -> exit 1" 1 "hold file"
expect_log "hold file: no WoL sent" "$CALLS" "!wakeonlan"
rm "$P/wake.hold"
PING_FAIL=1 env_run "$P/scripts/wake.sh";                  expect "ping never answers -> exit 1" 1 "did not answer ping"
NC_FAIL=1 env_run "$P/scripts/wake.sh";                    expect "ssh closed -> exit 1" 1 "SSH port"

echo "controller: lib/common.sh safeguard"
P_KEEP="$P"; new_proj; P_LIB="$P"; P="$P_KEEP"
LIBF="$P_LIB/lib/common.sh"
run "$REAL_BASH" "$LIBF"; expect "bash lib/common.sh refused -> 2" 2 "library and cannot be run directly"
[[ ! -x $LIBF ]] && ok "lib/common.sh is not executable" || nok "lib/common.sh is not executable"
run "$REAL_BASH" -c "cd '$P/lib' && bash common.sh"; expect "refused from its own directory too" 2 "cannot be run directly"
run "$REAL_BASH" -c '. "$1"; echo "root=$PROJECT_DIR"; declare -F require_cmds load_config >/dev/null && echo funcs-ok' _ "$LIBF"
expect "sourcing works and sets PROJECT_DIR" 0 "root=$P_LIB"
grep -q funcs-ok <<<"$out" && ok "sourcing defines the helpers" || nok "sourcing defines the helpers" "$out"
ln -s "$LIBF" "$TMP/common-link.sh"; run "$REAL_BASH" "$TMP/common-link.sh"; expect "refused via a symlink too" 2 "cannot be run directly"
run "$REAL_BASH" -c '. "$1"; echo "root=$PROJECT_DIR"' _ "$TMP/common-link.sh"; expect "PROJECT_DIR resolves through a symlink" 0 "root=$P_LIB\$"

echo "shared: deploy/scripts/common.sh safeguard"
CM="$P_LIB/deploy/scripts/common.sh"
run "$REAL_BASH" "$CM"; expect "bash deploy/scripts/common.sh refused -> 2" 2 "library and cannot be run directly"
[[ ! -x $CM ]] && ok "deploy/scripts/common.sh is not executable" || nok "deploy/scripts/common.sh is not executable"
run "$REAL_BASH" -c '. "$1"; DIE_LOG="$2/d/x.log" DIE_TAG="[t] "; ( die "boom" 7 ) 2>&1; echo "rc=$?"; cat "$2/d/x.log"' _ "$CM" "$TMP"
expect "die logs to DIE_LOG with DIE_TAG, exits with its code" 0 'ERROR: boom'
grep -q 'rc=7' <<<"$out" && grep -qE '^\[[0-9-]+ [0-9:]+\] \[t\] ERROR: boom' <<<"$out" && ok "die exit code and log line" || nok "die exit code and log line" "$out"
run "$REAL_BASH" -c '. "$1"; for f in log warn die require_cmds resolve_path log_line; do declare -F $f >/dev/null || exit 1; done; resolve_path a /b; resolve_path /c /b; l="$(mktemp)"; log_line "$l" hi; cat "$l"; rm -f "$l"' _ "$CM"
expect "common.sh provides the shared helpers" 0 "/b/a"
expect "resolve_path keeps absolute paths" 0 "^/c"
expect "log_line writes a timestamped line" 0 '^\[[0-9-]+ [0-9:]+\] hi'

echo "deploy: lib.sh safeguard"
DL="$P_LIB/deploy/scripts/lib.sh"
run "$REAL_BASH" "$DL"; expect "bash deploy/scripts/lib.sh refused -> 2" 2 "library and cannot be run directly"
chmod 755 "$DL"; run "$DL"; expect "executing it (mode 755, as install.sh sets) is refused too" 2 "cannot be run directly"
run "$REAL_BASH" -c "cd '$P_LIB/deploy/scripts' && bash lib.sh"; expect "refused from its own directory" 2 "cannot be run directly"
run "$REAL_BASH" -c '. "$1"; declare -F load_conf require_cmds >/dev/null && echo sourced-ok' _ "$DL"; expect "sourcing still works" 0 "sourced-ok"

echo "controller: cronjob"
rm -rf "$P/log"
out="$(/usr/bin/env -i PATH="$TMP/corebin" "$REAL_BASH" "$P/cronjob.sh" "$P/conf/config.json" 2>&1)"; rc=$?
expect "cronjob with missing dependencies -> 3" 3 "missing required commands"
grep -qE '^\[[0-9-]+ [0-9:]+\] \[config.json\] ERROR: missing required commands' "$P/log/space-heater.log" && ok "missing dependencies are logged" || nok "missing dependencies are logged" "$(cat "$P/log/space-heater.log" 2>&1)"
rm -rf "$P/log"
CJ="$P/conf/config.json"
env_run "$P/cronjob.sh";                           expect "cronjob without an argument -> 2" 2 "usage: cronjob.sh CONFIG_FILE"
env_run "$P/cronjob.sh" "$CJ" "$TMP/alt.json";     expect "cronjob with two arguments -> 2" 2 "exactly one argument"
env_run "$P/cronjob.sh" --check;                   expect "cronjob rejects an option -> 2" 2 "exactly one argument"
env_run "$P/cronjob.sh" "$CJ";                     expect "cronjob happy path -> 0" 0
[[ -f $P/log/space-heater.log ]] && ok "log dir auto-created" || nok "log dir auto-created"
grep -qE '^\[[0-9-]+ [0-9:]+\] \[config.json\] INFO' "$P/log/space-heater.log" && ok "wake.sh lines timestamped and tagged with the config name" || nok "wake.sh lines timestamped and tagged" "$(cat "$P/log/space-heater.log")"
PING_FAIL=1 env_run "$P/cronjob.sh" "$CJ";         expect "cronjob propagates failure" 1
lockid="$(cksum <<<"$(realpath "$CJ")")"
( flock -n 9 ) 9>"$P/log/.cronjob-${lockid%% *}.lock" && ok "lock released after a failed run" || nok "lock released after a failed run"
grep -q "did not answer ping" "$P/log/space-heater.log" && ok "stderr captured in log" || nok "stderr captured in log"
grep -qE '^\[[0-9-]+ [0-9:]+\] \[config.json\] cronjob: starting' "$P/log/space-heater.log" && grep -qE '^\[[0-9-]+ [0-9:]+\] \[config.json\] cronjob: finished \(exit 1\)' "$P/log/space-heater.log" && ok "start and exit status logged with timestamps" || nok "start and exit status logged" "$(cat "$P/log/space-heater.log")"
# Several cronjobs, different configs: each runs its own host, with its own lock and tag.
: >"$CALLS"; env_run "$P/cronjob.sh" "$TMP/alt.json"; expect "second config runs" 0
expect_log "second config woke its own host" "$CALLS" "alt.lan"
grep -qE '\] \[alt.json\] cronjob: finished \(exit 0\)' "$P/log/space-heater.log" && ok "second config logged under its own tag" || nok "second config logged under its own tag" "$(tail -5 "$P/log/space-heater.log")"
exec 8>"$P/log/.cronjob-${lockid%% *}.lock"; flock -n 8
env_run "$P/cronjob.sh" "$CJ";                     expect "same config while locked is skipped -> 1" 1
grep -q "\[config.json\] previous run with this config still active" "$P/log/space-heater.log" && ok "skip is logged" || nok "skip is logged"
env_run "$P/cronjob.sh" "$TMP/alt.json";           expect "a different config is not blocked by that lock" 0
exec 8>&-
env_run "$P/cronjob.sh" "$CJ";                     expect "lock released -> runs again" 0
rm -f "$P/conf/config.json" "$P/log/space-heater.log"
env_run "$P/cronjob.sh" "$CJ";                     expect "cronjob with a missing config -> 2" 2 "does not exist"
grep -qE '^\[[0-9-]+ [0-9:]+\] \[config.json\] ERROR: .*does not exist' "$P/log/space-heater.log" && ok "pre-flight failure is logged with a timestamp and tag" || nok "pre-flight failure is logged" "$(cat "$P/log/space-heater.log" 2>&1)"
good_controller_conf

# ================================ deploy ====================================
command -v fakeroot >/dev/null || { echo "fakeroot missing: cannot run root-path tests"; exit 1; }

echo "deploy: config validation"
new_proj
env_run "$P/deploy/scripts/startup.sh" --check;            expect "missing conf -> 2" 2 "config file not found"
good_deploy_conf
env_run "$P/deploy/scripts/startup.sh" --check;            expect "valid conf --check -> 0" 0 "OK"
(cd / && env_run "$P/deploy/scripts/startup.sh" --check);  expect "relative FAH_CONFIG works from other cwd" 0
printf 'FAH_USER=nobody-here-xyz\nCPU_GOVERNOR=fast\nRUN_SECONDS=abc\nBOGUS=1\nFAH_ARGS="--config=/x"\nFAH_CONFIG=nope.xml\nSEND_FINISH_AT=middle\n' >"$P/deploy/conf/space-heater.conf"
env_run "$P/deploy/scripts/startup.sh" --check;            expect "bad conf -> 2" 2 "FAH_USER was removed"
for k in "CPU_GOVERNOR was removed" "RUN_SECONDS must" "unknown key 'BOGUS'" "must not contain --config" "FAH_CONFIG is not a readable" "SEND_FINISH_AT must"; do
	grep -q "$k" <<<"$out" && ok "reports: $k" || nok "reports: $k" "$out"
done
good_deploy_conf
chmod 666 "$P/deploy/conf/space-heater.conf"
fr "$P/deploy/scripts/startup.sh" --check;                 expect "root refuses group/world-writable conf" 2 "not group/world-writable"
chmod 644 "$P/deploy/conf/space-heater.conf"
echo 'GPU_SETUP_SCRIPT="missing_hook.sh"' >>"$P/deploy/conf/space-heater.conf"
env_run "$P/deploy/scripts/startup.sh" --check;            expect "missing GPU hook -> 2" 2 "GPU_SETUP_SCRIPT is not an executable"
good_deploy_conf; export FAKE_PROCS="" FAKE_PS=""
out="$(/usr/bin/env -i PATH="$TMP/emptybin:/usr/bin" "$REAL_BASH" "$P/deploy/scripts/shutdown_timer.sh" --check 2>&1)"; rc=$?
expect "FAHClient/pgrep-less host: deps listed" 3 "FAHClient \(Folding@home"

echo "deploy: startup"
new_proj; good_deploy_conf
env_run "$P/deploy/scripts/startup.sh";                    expect "non-root refused" 1 "must be run as root"
fr "$P/deploy/scripts/startup.sh";                         expect "startup happy path -> 0" 0 "FAHClient running"
expect_log "no hooks configured: cpupower is not called by the scripts" "$CALLS" "!cpupower"
expect_log "FAHClient started as the owner of install.sh" "$CALLS" "runuser -u $UN -- FAHClient --config="
expect_log "FAHClient gets config + derived chdir + FAH_ARGS" "$CALLS" "FAHClient --config=.*/deploy/conf/config.xml --chdir=.*/deploy --gpu=true"
expect_log "no GPU hook -> skipped" "$CALLS" "!gpu_hook"
echo "$out" | grep -q "skipping GPU setup" && ok "logs GPU skip" || nok "logs GPU skip" "$out"
echo "$out" | grep -q "skipping CPU setup" && ok "logs CPU skip" || nok "logs CPU skip" "$out"
mkdir -p "$TMP/chd"; echo "FAH_ARGS=\"--chdir=$TMP/chd\"" >>"$P/deploy/conf/space-heater.conf"; : >"$CALLS"
fr "$P/deploy/scripts/startup.sh"
expect_log "user --chdir not duplicated" "$CALLS" "!--chdir=.*/deploy "
expect_log "FAH unpaused after start, as the FAH user" "$CALLS" "runuser -u $UN -- FAHClient --send-unpause"
: >"$CALLS"; UNPAUSE_FAIL=1 fr "$P/deploy/scripts/startup.sh"
expect "unpause failure is a warning, startup still succeeds" 0 "could not send unpause"
# FAH-user access checks in load_conf (run via runuser; the stub runs them as the real user).
good_deploy_conf; chmod 444 "$P/deploy/conf/config.xml"
fr "$P/deploy/scripts/startup.sh" --check;                 expect "read-only config.xml: warning only, still valid" 0 "not writable by the FAH user"
chmod 755 "$P/deploy/conf/config.xml"
chmod 555 "$P/deploy"
fr "$P/deploy/scripts/startup.sh" --check;                 expect "unwritable FAHClient chdir -> 2" 2 "not writable by the FAH user"
chmod 755 "$P/deploy"
echo "FAH_ARGS=\"--chdir=$TMP/no-such-chdir\"" >>"$P/deploy/conf/space-heater.conf"
fr "$P/deploy/scripts/startup.sh" --check;                 expect "--chdir that is not a directory -> 2" 2 "--chdir is not a directory"
good_deploy_conf; : >"$CALLS"
fr "$P/deploy/scripts/startup.sh" --check
expect_log "access checked as the FAH user, not as root" "$CALLS" "runuser -u $UN -- test -r .*/conf/config.xml"
out="$(SPACE_HEATER_CONF="$P/deploy/conf/space-heater.conf" "$REAL_BASH" -c '. "$1/lib.sh"; load_conf && echo loaded' _ "$P/deploy/scripts" 2>&1)"; rc=$?
[[ $rc == 0 ]] && grep -q loaded <<<"$out" && ok "non-root run as the FAH user also checks access" || nok "non-root access check" "rc=$rc $out"
chmod 000 "$P/deploy/conf/config.xml"
out="$(SPACE_HEATER_CONF="$P/deploy/conf/space-heater.conf" "$REAL_BASH" -c '. "$1/lib.sh"; load_conf' _ "$P/deploy/scripts" 2>&1)"; rc=$?
[[ $rc == 2 ]] && grep -q "config.xml" <<<"$out" && ok "unreadable config.xml -> 2" || nok "unreadable config.xml -> 2" "rc=$rc $out"
chmod 644 "$P/deploy/conf/config.xml"
good_deploy_conf; ln -sf "$STUBS/gpu_hook" "$P/deploy/gpu_hook.sh"
echo 'GPU_SETUP_SCRIPT="gpu_hook.sh"' >>"$P/deploy/conf/space-heater.conf"; : >"$CALLS"
fr "$P/deploy/scripts/startup.sh";                         expect "GPU hook ok -> 0" 0
expect_log "GPU hook invoked" "$CALLS" "gpu_hook"
: >"$CALLS"; GPU_RC=7 fr "$P/deploy/scripts/startup.sh";   expect "GPU hook failure aborts" 1 "GPU setup hook failed"
expect_log "FAH not started after hook failure" "$CALLS" "!FAHClient"
good_deploy_conf; : >"$CALLS"
good_deploy_conf
ln -sf "$STUBS/cpu_hook" "$P/deploy/cpu_hook.sh"; ln -sf "$STUBS/gpu_hook" "$P/deploy/gpu_hook.sh"
printf 'CPU_SETUP_SCRIPT="cpu_hook.sh"\nGPU_SETUP_SCRIPT="gpu_hook.sh"\n' >>"$P/deploy/conf/space-heater.conf"; : >"$CALLS"
fr "$P/deploy/scripts/startup.sh";                         expect "CPU + GPU hooks ok -> 0" 0 "Running CPU setup hook"
order="$(grep -nE '^(cpu_hook.sh|gpu_hook.sh|FAHClient) ' "$CALLS" | sed -E 's/^[0-9]+:([^ ]+).*/\1/' | tr '\n' ' ')"
[[ $order == "cpu_hook.sh gpu_hook.sh FAHClient FAHClient " ]] && ok "order: CPU hook, GPU hook, then FAHClient, then its unpause" || nok "hook order" "$order"
: >"$CALLS"; CPU_RC=5 fr "$P/deploy/scripts/startup.sh";   expect "CPU hook failure aborts" 1 "CPU setup hook failed \(exit 5\)"
expect_log "after a CPU hook failure neither the GPU hook nor FAH runs" "$CALLS" "!(gpu_hook|FAHClient)"
echo 'CPU_SETUP_SCRIPT="missing_cpu.sh"' >>"$P/deploy/conf/space-heater.conf"
env_run "$P/deploy/scripts/startup.sh" --check;            expect "missing CPU hook -> 2" 2 "CPU_SETUP_SCRIPT is not an executable"
mkdir -p "$TMP/nocpu"
for c in readlink dirname stat sed id; do ln -sf "$(command -v "$c")" "$TMP/nocpu/$c"; done
for c in runuser FAHClient; do ln -sf "$STUBS/$c" "$TMP/nocpu/$c"; done
good_deploy_conf
out="$(/usr/bin/env -i PATH="$TMP/nocpu" "$REAL_BASH" "$P/deploy/scripts/startup.sh" --check 2>&1)"; rc=$?
expect "cpupower is not a dependency any more" 0 "OK"
good_deploy_conf; touch "$P/deploy/fah.hold"; : >"$CALLS"
fr "$P/deploy/scripts/startup.sh";                         expect "hold file blocks startup" 1 "hold file"
FAH_DIES=1 fr "$P/deploy/scripts/startup.sh" >/dev/null 2>&1; rm -f "$P/deploy/fah.hold"
FAH_DIES=1 fr "$P/deploy/scripts/startup.sh";              expect "FAHClient dying at launch is fatal" 1 "exited right after launch"

echo "deploy: shutdown timer"
new_proj; good_deploy_conf
export FAKE_PROCS="FAHClient" FAKE_PS=""
fr "$P/deploy/scripts/shutdown_timer.sh" 42;               expect "default: finish, wait, poweroff -> 0" 0 "Executing shutdown"
expect_log "sleeps the CLI-provided seconds" "$CALLS" "sleep 42"
expect_log "finish sent as the owner of install.sh" "$CALLS" "runuser -u $UN -- FAHClient --send-finish"
expect_log "poweroff invoked" "$CALLS" "poweroff_stub --now"
fr "$P/deploy/scripts/shutdown_timer.sh";                  expect "RUN_SECONDS from conf" 0
expect_log "uses RUN_SECONDS=100" "$CALLS" "sleep 100"
fr "$P/deploy/scripts/shutdown_timer.sh" 0;                expect "SECONDS=0 rejected" 2 "must be >= 1"
env_run "$P/deploy/scripts/shutdown_timer.sh" 5;           expect "non-root refused" 1 "must be run as root"
: >"$CALLS"; touch "$P/deploy/fah.hold"
fr "$P/deploy/scripts/shutdown_timer.sh" 5;                expect "hold file cancels shutdown (exit 0)" 0 "Shutdown cancelled: hold file"
expect_log "no poweroff when held" "$CALLS" "!poweroff_stub"
rm "$P/deploy/fah.hold"; : >"$CALLS"
FAKE_PS="root     sshd: /usr/sbin/sshd -D
root     sshd: testuser [priv]
sshd     sshd: unknown [net]" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "root/priv/pre-auth sshd processes are not holds" 0 "Executing shutdown"
: >"$CALLS"
FAKE_PS="testuser    sshd: testuser@pts/0" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "non-root ssh session holds" 0 "active non-root SSH session"
expect_log "no poweroff with ssh session" "$CALLS" "!poweroff_stub"
echo 'CHECK_SSH_HOLD=0' >>"$P/deploy/conf/space-heater.conf"; : >"$CALLS"
FAKE_PS="testuser    sshd: testuser@pts/0" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "CHECK_SSH_HOLD=0 ignores ssh" 0 "Executing shutdown"
good_deploy_conf; : >"$CALLS"
FAKE_PROCS="FAHClient SCREEN" fr "$P/deploy/scripts/shutdown_timer.sh" 5; expect "screen holds" 0 "screen/tmux"
FAKE_PROCS="" fr "$P/deploy/scripts/shutdown_timer.sh" 5;  expect "start mode: FAH not running is an error" 1 "FAHClient is not running"
echo 'SEND_FINISH_AT="end"' >>"$P/deploy/conf/space-heater.conf"; : >"$CALLS"
fr "$P/deploy/scripts/shutdown_timer.sh" 5;                expect "end mode -> 0" 0 "Executing shutdown"
if [[ $(grep -nE 'sleep 5$|--send-finish' "$CALLS" | head -2 | tr '\n' ' ') =~ sleep.*send-finish ]]; then ok "end mode: finish sent after the sleep"; else nok "end mode: finish sent after the sleep" "$(cat "$CALLS")"; fi
FAKE_PROCS="" fr "$P/deploy/scripts/shutdown_timer.sh" 5;  expect "end mode: FAH gone is tolerated" 0 "Executing shutdown"
echo 'FINISH_GRACE=30' >>"$P/deploy/conf/space-heater.conf"
FAKE_PROCS="FAHClient FAHCoreWrapper" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "grace expires with core running -> shuts down anyway" 0 "still running after grace"

echo "deploy: PAUSE_GRACE"
good_deploy_conf; echo 'PAUSE_GRACE=2' >>"$P/deploy/conf/space-heater.conf"; : >"$CALLS"
FAKE_PROCS="FAHClient" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "no core running: nothing to pause, shuts down" 0 "nothing to pause"
expect_log "no core: no pause sent" "$CALLS" "!--send-pause"
: >"$CALLS"; FAKE_PROCS="FAHClient FAHCoreWrapper" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "core never exits: bounded wait, shuts down anyway" 0 "still running after 2s"
expect_log "pause sent as the FAH user" "$CALLS" "runuser -u $UN -- FAHClient --send-pause"
if [[ $(grep -nE -- '--send-pause|poweroff_stub' "$CALLS" | tr '\n' ' ') =~ send-pause.*poweroff_stub ]]; then ok "pause precedes power-off"; else nok "pause precedes power-off" "$(cat "$CALLS")"; fi
: >"$CALLS"; touch "$P/deploy/fah.hold"; FAKE_PROCS="FAHClient FAHCoreWrapper" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "hold cancels shutdown" 0 "hold file"
expect_log "held host is not paused" "$CALLS" "!--send-pause"
rm -f "$P/deploy/fah.hold"
: >"$CALLS"; PAUSE_TOUCH="$P/deploy/fah.hold" FAKE_PROCS="FAHClient FAHCoreWrapper" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "hold appearing during the pause wait cancels power-off" 0 "appeared while waiting"
expect_log "no power-off after a late hold" "$CALLS" "!poweroff_stub"
rm -f "$P/deploy/fah.hold"
good_deploy_conf; : >"$CALLS"; FAKE_PROCS="FAHClient FAHCoreWrapper" fr "$P/deploy/scripts/shutdown_timer.sh" 5
expect "PAUSE_GRACE unset: shuts down without pausing" 0 "Executing shutdown"
expect_log "default sends no pause" "$CALLS" "!--send-pause"
echo 'PAUSE_GRACE=abc' >>"$P/deploy/conf/space-heater.conf"
env_run "$P/deploy/scripts/shutdown_timer.sh" --check;     expect "invalid PAUSE_GRACE -> 2" 2 "PAUSE_GRACE must"

echo "deploy: POWEROFF_CMD"
new_proj; good_deploy_conf
out="$(SPACE_HEATER_CONF="$P/deploy/conf/space-heater.conf" "$REAL_BASH" -c '. "$1/lib.sh"; load_conf; echo "${POWEROFF_ARGV[*]}"' _ "$P/deploy/scripts")"
[[ $out == "$STUBS/poweroff_stub --now" ]] && ok "custom POWEROFF_CMD (with args) parsed" || nok "custom POWEROFF_CMD parsed" "$out"
sed -i '/^POWEROFF_CMD=/d' "$P/deploy/conf/space-heater.conf"
out="$(SPACE_HEATER_CONF="$P/deploy/conf/space-heater.conf" "$REAL_BASH" -c '. "$1/lib.sh"; load_conf; echo "${POWEROFF_ARGV[*]}"' _ "$P/deploy/scripts")"
[[ $out == "systemctl poweroff" ]] && ok "POWEROFF_CMD defaults to 'systemctl poweroff'" || nok "POWEROFF_CMD default" "$out"
echo 'POWEROFF_CMD="no_such_poweroff_cmd"' >>"$P/deploy/conf/space-heater.conf"
env_run "$P/deploy/scripts/shutdown_timer.sh" --check;     expect "unknown POWEROFF_CMD binary -> 3" 3 "no_such_poweroff_cmd"
echo 'POWEROFF_CMD=""' >>"$P/deploy/conf/space-heater.conf"
env_run "$P/deploy/scripts/shutdown_timer.sh" --check;     expect "empty POWEROFF_CMD -> 2" 2 "POWEROFF_CMD must not be empty"

echo "deploy: SIGTERM cancels pending shutdown"
new_proj; good_deploy_conf
cat >"$STUBS/sleep" <<EOF
#!$REAL_BASH
echo "sleep \$*" >>"\$CALLS"
exec /usr/bin/sleep 5
EOF
export FAKE_PROCS="FAHClient"; : >"$CALLS"
# exec keeps the pid, so we can signal the script itself rather than fakeroot.
PATH="$STUBS:$PATH" fakeroot -- "$REAL_BASH" -c 'd="$(dirname "$2")"; dd="$(dirname "$d")"; chown "$U" "$dd" "$dd/scripts" "$dd/conf" "$dd/install.sh"; echo $$ >"$1"; exec "$2" 300' _ "$TMP/sig.pid" "$P/deploy/scripts/shutdown_timer.sh" >"$TMP/sig.out" 2>&1 </dev/null &
job=$!
for _ in $(seq 50); do grep -q "sleep 300" "$CALLS" && break; /usr/bin/sleep 0.1; done
kill -TERM "$(cat "$TMP/sig.pid")" 2>/dev/null; wait "$job"; rc=$?
out="$(cat "$TMP/sig.out")"
expect "SIGTERM -> exit 0" 0 "cancelled"
expect_log "no poweroff after SIGTERM" "$CALLS" "!poweroff_stub"
mkstub sleep "$rec; /usr/bin/sleep 0.2"

echo "deploy: shutdown_now.sh (end early)"
export SPACE_HEATER_PIDFILE="$TMP/timer.pid"
PSF="$TMP/ps.file"; export FAKE_PS_FILE="$PSF"
SSH_LINE="testuser    sshd: testuser@pts/0"
mkstub logger "$rec"
mkstub setsid "$rec; exec /usr/bin/setsid \"\$@\""
start_timer() { # long timer under fakeroot (exec keeps the pid); sets $job, waits until it is sleeping
	mkstub sleep "$rec; [[ \${1:-} == 300 ]] && exec /usr/bin/sleep 20; exec /usr/bin/sleep \"\$@\""
	: >"$CALLS"; rm -f "$SPACE_HEATER_PIDFILE"
	PATH="$STUBS:$PATH" fakeroot -- "$REAL_BASH" -c 'd="$(dirname "$1")"; dd="$(dirname "$d")"; chown "$U" "$dd" "$dd/scripts" "$dd/conf" "$dd/install.sh"; exec "$1" 300' _ "$P/deploy/scripts/shutdown_timer.sh" >"$TMP/early.out" 2>&1 </dev/null &
	job=$!
	for _ in $(seq 50); do grep -q "sleep 300" "$CALLS" && break; /usr/bin/sleep 0.1; done
}
stop_timer() { kill -TERM "$(cat "$SPACE_HEATER_PIDFILE" 2>/dev/null)" 2>/dev/null; wait "$job" 2>/dev/null; }
new_proj; good_deploy_conf; SN="$P/deploy/scripts/shutdown_now.sh"
rm -f "$SPACE_HEATER_PIDFILE" "$PSF"
fr "$SN";                                           expect "no timer running -> 1" 1 "no running shutdown timer"
env_run "$SN";                                      expect "non-root refused" 1 "must be run as root"
fr "$SN" --wait abc;                                expect "bad --wait -> 2" 2 "--wait must be an integer"
fr "$SN" --wait;                                    expect "--wait without a value -> 2" 2 "--wait needs"
fr "$SN" --bogus;                                   expect "unknown argument -> 2" 2 "unknown argument"
fr "$SN" --help;                                    expect "--help -> 0" 0 "usage: shutdown_now.sh"
echo $$ >"$SPACE_HEATER_PIDFILE"
fr "$SN";                                           expect "stale pid file (pid is not a timer) -> 1" 1 "no running shutdown timer"

# Holds that shutdown_now.sh cannot clear are refused up front: the timer would only cancel.
export FAKE_PROCS="FAHClient"; touch "$P/deploy/fah.hold"
start_timer
fr "$SN" -y;                                        expect "hold file -> refused" 1 "cannot clear: hold file"
rm -f "$P/deploy/fah.hold"
FAKE_PROCS="FAHClient SCREEN" fr "$SN" -y;        expect "screen/tmux server -> refused" 1 "cannot clear: screen/tmux"
# Confirmation: no answer (stdin closed) and "n" both cancel; nothing is started.
: >"$CALLS"
fr "$SN";                                           expect "no answer (stdin closed) -> cancelled" 1 "cancelled; nothing was done"
fr "$REAL_BASH" -c 'echo n | "$1"' _ "$SN";         expect "answering n -> cancelled" 1 "cancelled; nothing was done"
grep -q "Continue? \[y/N\]" <<<"$out" && ok "asks for confirmation" || nok "asks for confirmation" "$out"
grep -q "MUST end" <<<"$out" && nok "no SSH warning when no session is open" "$out" || ok "no SSH warning when no session is open"
echo "$SSH_LINE" >"$PSF"
fr "$REAL_BASH" -c 'echo n | "$1"' _ "$SN";         expect "warns that the SSH session must end" 1 "SSH session is open.*MUST end"
rm -f "$PSF"
! grep -q '^setsid' "$CALLS" && ok "declining starts no watcher" || nok "declining starts no watcher" "$(cat "$CALLS")"
stop_timer

# Main case: an SSH session is open. The timer must keep waiting until it is gone, then
# run the NORMAL sequence (finish at end, hold checks, pause, power-off), not skip it.
# (The fakeroot command stays alive until then: its helper daemon exits with it.)
echo 'PAUSE_GRACE=2' >>"$P/deploy/conf/space-heater.conf"; echo 'SEND_FINISH_AT="end"' >>"$P/deploy/conf/space-heater.conf"
export FAKE_PROCS="FAHClient FAHCoreWrapper"; echo "$SSH_LINE" >"$PSF"
start_timer
fr "$REAL_BASH" -c '"$1" -y --wait 30; /usr/bin/sleep 2; kill -0 "$(cat "$3")" && echo TIMER-STILL-WAITING; grep -q "Early end" "$4" && echo ENDED-TOO-SOON; rm -f "$2"; /usr/bin/sleep 6' _ "$SN" "$PSF" "$SPACE_HEATER_PIDFILE" "$TMP/early.out"
expect "returns at once and the session can end -> 0" 0 "Log out now"
grep -q "TIMER-STILL-WAITING" <<<"$out" && ok "timer keeps waiting while the SSH session is open" || nok "timer keeps waiting while the SSH session is open" "$out"
grep -q "ENDED-TOO-SOON" <<<"$out" && nok "timer not signalled while the session is open" "$out" || ok "timer not signalled while the session is open"
wait "$job"; rc=$?; out="$(<"$TMP/early.out")"
expect "after logout the timer runs its sequence -> 0" 0 "Early end requested: skipping the rest of the wait"
grep -q "Executing shutdown" <<<"$out" && ok "power-off command run by the timer" || nok "power-off command run by the timer" "$out"
expect_log "finish is sent at the end as usual (SEND_FINISH_AT=end)" "$CALLS" "--send-finish"
expect_log "pause still sent before power-off" "$CALLS" "--send-pause"
expect_log "the watcher logged that it ended the sleep" "$CALLS" "logger .*ended the shutdown timer's sleep"
grep -q "Shutdown cancelled" <<<"$out" && nok "no hold cancellation" "$out" || ok "no hold cancellation"
[[ ! -e $SPACE_HEATER_PIDFILE ]] && ok "pid file removed when the timer exits" || nok "pid file removed when the timer exits"
[[ $(grep -c "poweroff_stub" "$CALLS") == 1 ]] && ! grep -q "POWEROFF_ARGV" "$P/deploy/scripts/shutdown_now.sh" && ok "power-off ran once, from the timer (shutdown_now.sh has no power-off code)" || nok "power-off ran once, from the timer" "$(cat "$CALLS")"

# The session never ends: the watcher gives up, the timer is left alone.
echo "$SSH_LINE" >"$PSF"
start_timer
fr "$REAL_BASH" -c '"$1" -y --wait 2 >/dev/null; /usr/bin/sleep 5; kill -0 "$(cat "$2")" && echo TIMER-STILL-WAITING; grep -q "Early end" "$3" && echo ENDED-ANYWAY' _ "$SN" "$SPACE_HEATER_PIDFILE" "$TMP/early.out"
grep -q "TIMER-STILL-WAITING" <<<"$out" && ok "gave up: timer still waiting" || nok "gave up: timer still waiting" "$out"
grep -q "ENDED-ANYWAY" <<<"$out" && nok "gave up: timer not signalled" "$out" || ok "gave up: timer not signalled"
expect_log "giving up is logged" "$CALLS" "logger .*still open after 2s"
stop_timer

# CHECK_SSH_HOLD=0: sessions do not matter, so the sleep is ended at once.
echo 'CHECK_SSH_HOLD=0' >>"$P/deploy/conf/space-heater.conf"
start_timer
fr "$REAL_BASH" -c '"$1" -y --wait 30 >/dev/null; /usr/bin/sleep 5' _ "$SN"
wait "$job"; out="$(<"$TMP/early.out")"
grep -q "Executing shutdown" <<<"$out" && ok "CHECK_SSH_HOLD=0: ended without waiting for the session" || nok "CHECK_SSH_HOLD=0: ended without waiting" "$out"
# Answering y on stdin proceeds exactly like -y.
start_timer
fr "$REAL_BASH" -c 'echo y | "$1" --wait 5; /usr/bin/sleep 5' _ "$SN"
expect "answering y proceeds" 0 "Continue\? \[y/N\]"
wait "$job"; out="$(<"$TMP/early.out")"
grep -q "Early end requested" <<<"$out" && ok "y: the timer's sleep was ended" || nok "y: the timer's sleep was ended" "$out"
unset FAKE_PS_FILE; rm -f "$PSF"
unset SPACE_HEATER_PIDFILE
export FAKE_PROCS="FAHClient" FAKE_PS=""
mkstub sleep "$rec; /usr/bin/sleep 0.2"

echo "deploy: install"
new_proj; good_deploy_conf
mkdir -p "$TMP/units"
UNIT_DIR="$TMP/units" env_run "$P/deploy/install.sh" --no-systemctl
expect "install rejects a path with spaces -> 2" 2 "must be absolute"
P2="$TMP/proj-nospace"; rm -rf "$P2"; cp -r "$P" "$P2"
UNIT_DIR="$TMP/units" env_run "$P2/deploy/install.sh" --no-systemctl; expect "install (no spaces) -> 0" 0 "Wrote"
grep -q "ExecStart=$P2/deploy/run.sh" "$TMP/units/space-heater.service" && ok "unit has absolute ExecStart for copied dir" || nok "unit ExecStart" "$(cat "$TMP/units/space-heater.service")"
grep -q '@DEPLOY_DIR@' "$TMP/units/space-heater.service" && nok "no placeholders left" || ok "no placeholders left"
systemd-analyze verify "$TMP/units/space-heater.service" >"$TMP/verify.out" 2>&1
grep -vE "not executable|Failed to prepare|No such file" "$TMP/verify.out" | grep -qi "error\|invalid\|unknown" && nok "systemd-analyze verify" "$(cat "$TMP/verify.out")" || ok "systemd-analyze verify (no unit syntax errors)"
UNIT_DIR="$TMP/units" env_run "$P2/deploy/install.sh" --no-systemctl; expect "install is idempotent" 0
UNIT_DIR="$TMP/units" env_run "$P2/deploy/install.sh" --uninstall --no-systemctl; expect "uninstall -> 0" 0 "Removed"
[[ ! -e $TMP/units/space-heater.service ]] && ok "unit removed" || nok "unit removed"
rm "$P2/deploy/conf/space-heater.conf"
UNIT_DIR="$TMP/units" env_run "$P2/deploy/install.sh" --no-systemctl; expect "install refuses without valid conf" 2 "config file not found"
[[ ! -e $TMP/units/space-heater.service ]] && ok "no unit written on failed pre-flight" || nok "no unit written on failed pre-flight"

echo "deploy: install secures the directory for its owner (as root)"
UNIT_DIR="$TMP/units" env_run "$P2/deploy/install.sh" --no-systemctl
grep -q "skipping ownership/permission hardening" <<<"$out" && ok "non-root install warns that hardening is skipped" || nok "non-root warning" "$out"
sec_proj() { # fresh copy under a root-safe (755) parent; sets D and PAR
	new_proj; good_deploy_conf
	PAR="$TMP/sec-$RANDOM"; mkdir -p "$PAR"; chmod 755 "$PAR"
	cp -r "$P/deploy" "$PAR/"; D="$PAR/deploy"
	: >"$CALLS"
}
sec_proj
mkdir -p "$D/data"; echo x >"$D/extra.txt"; chmod 666 "$D/extra.txt"; chmod 775 "$D"; chmod 664 "$D/conf/space-heater.conf"; chmod 700 "$D/data"
# The directory belongs to the operator ($U, group 2000); ownership must be trusted as it lands, never changed.
UNIT_DIR="$TMP/units" fr "$REAL_BASH" -c 'chown "$U:2000" "$1" "$1/extra.txt" "$1/conf/space-heater.conf"; chown 4321:4321 "$1/data"; "$1/install.sh" --no-systemctl && echo --- && stat -c "%u:%g %a %n" "$1" "$1/extra.txt" "$1/run.sh" "$1/conf/space-heater.conf" "$1/conf/space-heater.conf.template" "$1/conf/config.xml.template" "$1/data"' _ "$D"
expect "install as root succeeds" 0 "Secured .*trusted owner uid $U; ownership unchanged"
for pat in "$U:2000 755 .*/deploy$" "$U:2000 644 .*/extra.txt" "0:0 755 .*/run.sh" "$U:2000 600 .*/space-heater.conf" "[0-9]+:[0-9]+ 600 .*/space-heater.conf.template" "[0-9]+:[0-9]+ 600 .*/config.xml.template" "4321:4321 700 .*/data"; do
	grep -qE "^$pat" <<<"$out" && ok "owner kept, modes set: $pat" || nok "owner kept, modes set: $pat" "$out"
done

sec_proj; echo x >"$D/extra.txt"; chmod 666 "$D/extra.txt"
UNIT_DIR="$TMP/units" fr "$REAL_BASH" -c 'chown "$U" "$1"; chown 1234 "$1/extra.txt"; "$1/install.sh" --no-systemctl; r=$?; echo ---; stat -c "%u %a" "$1/extra.txt"; exit $r' _ "$D"
expect "file owned by a third user: refused, no chown" 1 "neither root nor the owner .*uid $U"
grep -q "extra.txt (uid 1234)" <<<"$out" && ok "refusal names the file and its uid" || nok "refusal names the file" "$out"
grep -q "^1234 666$" <<<"$out" && ok "refusal changed nothing (owner and mode intact)" || nok "refusal changed nothing" "$out"
sec_proj
UNIT_DIR="$TMP/units" fr "$REAL_BASH" -c 'chown 0 "$1"; chown "$U" "$1/run.sh"; "$1/install.sh" --no-systemctl' _ "$D"
expect "root-owned dir: a file owned by a regular user is refused" 1 "run.sh \(uid $U\)"
sec_proj; chmod 777 "$PAR"
UNIT_DIR="$TMP/units" fr "$D/install.sh" --no-systemctl;   expect "world-writable parent refused" 1 "cannot secure .*parent directories"
sec_proj; chmod 775 "$PAR"
UNIT_DIR="$TMP/units" fr "$D/install.sh" --no-systemctl;   expect "group-writable parent refused" 1 "cannot secure"
sec_proj
UNIT_DIR="$TMP/units" fr "$REAL_BASH" -c 'chown 1234 "$1"; "$2/install.sh" --no-systemctl' _ "$PAR" "$D"
expect "parent owned by a third user refused" 1 "cannot secure"
sec_proj
UNIT_DIR="$TMP/units" fr "$REAL_BASH" -c 'chown "$U" "$1" "$2"; "$2/install.sh" --no-systemctl' _ "$PAR" "$D"
expect "operator-owned parent (user directory) accepted" 0 "Secured"
sec_proj
UNIT_DIR="$TMP/units" fr "$REAL_BASH" -c 'chown "$U" "$2"; chown 1234 "$1"; "$2/install.sh" --no-systemctl' _ "$PAR" "$D"
expect "parent owned by someone other than the operator refused" 1 "cannot secure"
sec_proj; chmod 1777 "$PAR"
UNIT_DIR="$TMP/units" fr "$D/install.sh" --no-systemctl;   expect "root-owned sticky parent (like /tmp) accepted" 0 "Secured"

echo "deploy: FAHClient user = owner of install.sh; conf ownership rule"
sec_proj
UNIT_DIR="$TMP/units" fr "$D/install.sh" --no-systemctl;   expect "install succeeds; FAHClient user is derived, not configured" 0 "Secured"
grep -q "FAH_USER\|owns " <<<"$out" && nok "install.sh no longer warns about FAH_USER" "$out" || ok "install.sh prints no FAH_USER ownership warning"
sec_proj
fr "$REAL_BASH" -c 'chown 0 "$1/install.sh"; "$1/scripts/startup.sh" --check' _ "$D"
expect "install.sh owned by root: FAHClient cannot run as root" 2 "install.sh is owned by root, but FAHClient cannot run as root"
sec_proj
fr "$REAL_BASH" -c 'chown "$U" "$1" "$1/conf/space-heater.conf"; "$1/scripts/startup.sh" --check' _ "$D";  expect "root accepts conf owned by the dir owner" 0 "OK"
fr "$REAL_BASH" -c 'chown "$U" "$1"; chown 1234 "$1/conf/space-heater.conf"; "$1/scripts/startup.sh" --check' _ "$D"; expect "root refuses conf owned by a third user" 2 "owned by root or by the owner"

echo "deploy: install replaces existing installs"
sec_proj; U1="$TMP/units-ex1"; rm -rf "$U1"; mkdir -p "$U1/multi-user.target.wants" "$U1/space-heater.service.d"
printf '[Service]\nExecStart=/old/place/run.sh\n' >"$U1/space-heater.service"
ln -s "$U1/space-heater.service" "$U1/multi-user.target.wants/space-heater.service"
UNIT_DIR="$U1" env_run "$D/install.sh" --no-systemctl;      expect "install over an existing unit -> 0" 0 "Found existing install: .*ExecStart=/old/place/run.sh"
for pat in "runs from /old/place, not" "Removed stale enablement link" "drop-in directory .* left in place" "Wrote $U1/space-heater.service"; do
	grep -q "$pat" <<<"$out" && ok "reports: $pat" || nok "reports: $pat" "$out"
done
grep -q "ExecStart=$D/run.sh" "$U1/space-heater.service" && ok "unit now points at the new directory" || nok "unit now points at the new directory" "$(cat "$U1/space-heater.service")"
[[ ! -e $U1/multi-user.target.wants/space-heater.service && ! -L $U1/multi-user.target.wants/space-heater.service ]] && ok "stale enablement link removed" || nok "stale link removed"
[[ -d $U1/space-heater.service.d ]] && ok "drop-in directory preserved" || nok "drop-in directory preserved"
UNIT_DIR="$U1" env_run "$D/install.sh" --no-systemctl;      expect "reinstall from the same directory -> 0, no 'different directory' warning" 0 "Found existing install"
grep -q "runs from" <<<"$out" && nok "same directory is not flagged" "$out" || ok "same directory is not flagged"
ln -s "$U1/space-heater.service" "$U1/multi-user.target.wants/space-heater.service"
UNIT_DIR="$U1" env_run "$D/install.sh" --uninstall --no-systemctl;  expect "uninstall also clears stale enablement links" 0 "Removed stale enablement link"
[[ ! -e $U1/space-heater.service && ! -L $U1/multi-user.target.wants/space-heater.service ]] && ok "uninstall removed unit and link" || nok "uninstall removed unit and link"
UNIT_DIR="$U1" env_run "$D/install.sh" --uninstall --no-systemctl;  expect "uninstall with nothing installed -> 0" 0 "No existing install found"

sec_proj; printf '[Service]\nExecStart=/old/place/run.sh\n' >"$U1/space-heater.service"; sed -i 's/^RUN_SECONDS=.*/RUN_SECONDS=abc/' "$D/conf/space-heater.conf"
UNIT_DIR="$U1" env_run "$D/install.sh" --no-systemctl;      expect "failed pre-flight -> 2" 2 "RUN_SECONDS must"
grep -q "/old/place/run.sh" "$U1/space-heater.service" && ok "failed pre-flight leaves the existing install untouched" || nok "existing install untouched"

echo "deploy: install drives systemctl in order when replacing a running service"
sec_proj; U2="$TMP/units-ex2"; rm -rf "$U2"; mkdir -p "$U2"; printf '[Service]\nExecStart=/old/place/run.sh\n' >"$U2/space-heater.service"
UNIT_DIR="$U2" fr "$D/install.sh"
expect "install with systemctl (stub) -> 0" 0 "The existing service is running; stopping it"
seq="$(grep -E '^systemctl ' "$CALLS" | sed -E 's/^systemctl ([a-z-]+).*/\1/' | tr '\n' ' ')"
[[ $seq == "is-active disable reset-failed daemon-reload daemon-reload enable " ]] && ok "systemctl order: stop/disable/reset, reload, write, reload, enable" || nok "systemctl order" "$seq"
expect_log "disable --now used to stop and disable" "$CALLS" "systemctl disable --now space-heater.service"

echo "dist: dist.sh (deploy files + the configs you pass, no deploy/ level)"
new_proj
mkdir -p "$P/.git" "$P/log" "$P/dist"
echo x >"$P/.git/HEAD"; echo x >"$P/log/space-heater.log"
echo x >"$P/wake.hold"; echo x >"$P/deploy/fah.hold"; echo x >"$P/deploy/x.swp"
echo '{"host_mac":"secret"}' >"$P/conf/real-host.conf"
# Stray site files in deploy/ must never be picked up automatically.
echo STRAY >"$P/deploy/conf/space-heater.conf"; echo STRAY >"$P/deploy/conf/config.xml"
mkdir -p "$P/deploy/work/00" "$P/deploy/cores"; echo big >"$P/deploy/work/00/data.bin"; echo x >"$P/deploy/cores/core.bin"
HC="$TMP/host.conf"; FX="$TMP/folding.xml"; echo '<config><user v="u"/></config>' >"$FX"
printf 'FAH_CONFIG="conf/config.xml"\nRUN_SECONDS=100\nPOWEROFF_CMD="%s --now"\nSTARTUP_DELAY=0\n' "$STUBS/poweroff_stub" >"$HC"
TGZ="$TMP/dist out/space-heater.tar.gz"
run "$P/scripts/dist.sh" "$TGZ";                                   expect "no flags -> 2" 2 "--conf FILE is required"
run "$P/scripts/dist.sh" --conf "$HC" "$TGZ";                      expect "--conf only -> 2" 2 "--fah-config FILE is required"
run "$P/scripts/dist.sh" --fah-config "$FX" "$TGZ";                expect "--fah-config only -> 2" 2 "--conf FILE is required"
run "$P/scripts/dist.sh" --minimal --fah-config "$FX" "$TGZ";      expect "--minimal with only --fah-config -> 2" 2 "--fah-config needs --conf"
run "$P/scripts/dist.sh" --conf "$TMP/nope" --fah-config "$FX" "$TGZ"; expect "unreadable --conf -> 2" 2 "not a readable file"
run "$P/scripts/dist.sh" --conf;                                   expect "flag without a value -> 2" 2 "needs a file argument"
run "$P/scripts/dist.sh" --bogus;                                  expect "unknown option -> 2" 2 "unknown option"
[[ ! -e $TGZ ]] && ok "no archive left behind on failure" || nok "no archive left behind on failure"
run "$P/scripts/dist.sh" --conf "$HC" --fah-config "$FX" "$TGZ";   expect "dist.sh builds the tarball" 0 "Wrote"
[[ -s $TGZ ]] && ok "tarball exists" || nok "tarball exists"
[[ $(stat -c %a "$TGZ") == 600 ]] && ok "tarball is mode 600 (may hold a passkey)" || nok "tarball is mode 600" "$(stat -c %a "$TGZ")"
LIST="$(tar -tzf "$TGZ" 2>&1)"
[[ -z $(grep -v '^space-heater-deploy/' <<<"$LIST") ]] && ok "everything is under space-heater-deploy/" || nok "everything is under space-heater-deploy/" "$LIST"
for f in install.sh run.sh scripts/startup.sh scripts/shutdown_timer.sh scripts/shutdown_now.sh scripts/lib.sh scripts/common.sh scripts/cpu_setup.sh scripts/gpu_setup.sh conf/config.xml.template conf/space-heater.conf.template conf/space-heater.service.template README.md conf/space-heater.conf conf/config.xml; do
	grep -qx "space-heater-deploy/$f" <<<"$LIST" && ok "contains $f" || nok "contains $f" "$LIST"
done
for f in scripts/wake.sh cronjob.sh lib/common.sh scripts/dist.sh docs/SETUP.md conf/config.json.template conf/real-host.conf tests/run_tests.sh wake.hold log/space-heater.log .git/HEAD fah.hold x.swp deploy/install.sh space-heater.conf config.xml work/00/data.bin cores/core.bin; do
	grep -qx "space-heater-deploy/$f" <<<"$LIST" && nok "excludes $f" "$LIST" || ok "excludes $f"
done
X="$TMP/extract-$RANDOM"; mkdir -p "$X"; tar -xzf "$TGZ" -C "$X"
cmp -s "$HC" "$X/space-heater-deploy/conf/space-heater.conf" && ok "ships the file given to --conf (not the stray one)" || nok "ships the file given to --conf"
cmp -s "$FX" "$X/space-heater-deploy/conf/config.xml" && ok "ships the --fah-config file at FAH_CONFIG" || nok "ships the --fah-config file at FAH_CONFIG"
[[ $(stat -c %a "$X/space-heater-deploy/conf/space-heater.conf" "$X/space-heater-deploy/conf/config.xml" | tr '\n' ' ') == "600 600 " ]] && ok "shipped configs are mode 600" || nok "shipped configs are mode 600"
[[ -x $X/space-heater-deploy/install.sh && -x $X/space-heater-deploy/run.sh && -x $X/space-heater-deploy/scripts/cpu_setup.sh ]] && ok "scripts keep their executable bit" || nok "scripts keep their executable bit"
(cd "$X/space-heater-deploy" && PATH="$STUBS:$PATH" ./run.sh --check >"$X/out" 2>&1; echo $? >"$X/rc"); [[ $(<"$X/rc") == 0 ]] && ok "extracted copy is self-contained and its config validates (--check)" || nok "extracted copy passes --check" "rc=$(<"$X/rc") $(<"$X/out")"
# FAH_CONFIG must be a relative path inside the install directory.
for bad in "/etc/fah/config.xml" "../config.xml" "a/../../config.xml"; do
	sed "s|^FAH_CONFIG=.*|FAH_CONFIG=\"$bad\"|" "$HC" >"$TMP/bad.conf"
	run "$P/scripts/dist.sh" --conf "$TMP/bad.conf" --fah-config "$FX" "$TGZ"; expect "FAH_CONFIG '$bad' -> 2" 2 "relative path inside the install directory"
done
sed 's|^RUN_SECONDS=.*|RUN_SECONDS=abc|' "$HC" >"$TMP/bad.conf"
run "$P/scripts/dist.sh" --conf "$TMP/bad.conf" --fah-config "$FX" "$TGZ"; expect "invalid conf -> 2, not built" 2 "RUN_SECONDS must"
# --minimal: configs are not required and nothing is picked up from deploy/.
rm -f "$TGZ"; run "$P/scripts/dist.sh" --minimal "$TGZ";            expect "--minimal alone -> 0" 0 "must already be in place"
LIST="$(tar -tzf "$TGZ")"
grep -qE 'space-heater-deploy/conf/(space-heater.conf|config.xml)$' <<<"$LIST" && nok "--minimal ships no config (stray ones ignored)" "$LIST" || ok "--minimal ships no config (stray ones ignored)"
grep -qx "space-heater-deploy/install.sh" <<<"$LIST" && ok "--minimal still ships the scripts" || nok "--minimal still ships the scripts"
run "$P/scripts/dist.sh" -minimal "$TGZ";                           expect "-minimal accepted too" 0 "Wrote"
run "$P/scripts/dist.sh" --minimal --conf "$HC" "$TGZ";             expect "--minimal --conf ships just the conf" 0 "Wrote"
LIST="$(tar -tzf "$TGZ")"
grep -qx "space-heater-deploy/conf/space-heater.conf" <<<"$LIST" && ! grep -q 'conf/config.xml$' <<<"$LIST" && ok "--minimal still ships the flags you pass" || nok "--minimal still ships the flags you pass" "$LIST"
run "$P/scripts/dist.sh" --minimal "$P/deploy/inside.tar.gz";       expect "output inside deploy/ -> 0" 0
tar -tzf "$P/deploy/inside.tar.gz" | grep -q "inside.tar.gz" && nok "in-project output excluded from archive" || ok "in-project output excluded from archive"
leftover=("$P"/deploy/inside.tar.gz.*); [[ -e ${leftover[0]} ]] && nok "no temp file left behind" "${leftover[*]}" || ok "no temp file left behind"
rm -f "$P/deploy/inside.tar.gz"
run "$P/scripts/dist.sh" --minimal "$P/x.tgz" "extra";              expect "too many args -> 2" 2 "usage"
mkdir -p "$TMP/adir"; run "$P/scripts/dist.sh" --minimal "$TMP/adir"; expect "directory as output -> 2" 2 "is a directory"
run "$P/scripts/dist.sh" --minimal;                                 expect "default output path -> 0" 0 "$P/space-heater.tar.gz"
[[ -s $P/space-heater.tar.gz ]] && ok "default output created in the project root" || nok "default output created in the project root"
mv "$P/deploy" "$P/deploy.gone"; run "$P/scripts/dist.sh" --minimal "$P/y.tgz"; expect "missing deploy dir -> 1" 1 "no deploy directory"; mv "$P/deploy.gone" "$P/deploy"
leftover=("${TMPDIR:-/tmp}"/tmp.*/space-heater-deploy); [[ -e ${leftover[0]} ]] && nok "staging directory cleaned up" "${leftover[*]}" || ok "staging directory cleaned up"

echo "deploy: shipped cpu_setup.sh"
CS="$REPO/deploy/scripts/cpu_setup.sh"; CF="$TMP/cpufs"; rm -rf "$CF"
mk_cpu() { mkdir -p "$CF/cpu$1/cpufreq"; echo "${3:-powersave}" >"$CF/cpu$1/cpufreq/scaling_governor"; echo "${2:-performance powersave}" >"$CF/cpu$1/cpufreq/scaling_available_governors"; }
mk_cpu 0; mk_cpu 1; mkdir -p "$CF/cpufreq" "$CF/cpuidle"
out="$(CPU_SYSFS_DIR="$CF" "$CS" 2>&1)"; rc=$?
[[ $rc == 0 && $(<"$CF/cpu0/cpufreq/scaling_governor") == performance && $(<"$CF/cpu1/cpufreq/scaling_governor") == performance ]] && ok "sets performance on every CPU" || nok "sets performance on every CPU" "rc=$rc $out"
grep -q "2 CPU" <<<"$out" && ok "reports CPU count (non-cpuN entries ignored)" || nok "reports CPU count" "$out"
out="$(CPU_SYSFS_DIR="$CF" "$CS" 2>&1)"; [[ $? == 0 ]] && ok "idempotent" || nok "idempotent" "$out"
mk_cpu 2 "powersave schedutil"
out="$(CPU_SYSFS_DIR="$CF" "$CS" 2>&1)"; rc=$?
[[ $rc == 1 ]] && grep -q "not available for .*cpu2" <<<"$out" && ok "governor not offered -> 1, names the CPU" || nok "governor not offered" "rc=$rc $out"
[[ $(<"$CF/cpu0/cpufreq/scaling_governor") == performance ]] && ok "other CPUs still set" || nok "other CPUs still set"
rm -rf "$CF"; mkdir -p "$CF"
out="$(CPU_SYSFS_DIR="$CF" "$CS" 2>&1)"; rc=$?
[[ $rc == 0 ]] && grep -q "no cpufreq interface" <<<"$out" && ok "no cpufreq (e.g. VM) -> 0 with a note" || nok "no cpufreq" "rc=$rc $out"
mk_cpu 0; chmod 444 "$CF/cpu0/cpufreq/scaling_governor"
out="$(CPU_SYSFS_DIR="$CF" "$CS" 2>&1)"; rc=$?
[[ $rc == 1 ]] && grep -q "cannot write" <<<"$out" && ok "unwritable governor -> 1" || nok "unwritable governor" "rc=$rc $out"
[[ -x $CS ]] && ok "cpu_setup.sh is executable" || nok "cpu_setup.sh is executable"
grep -q '^CPU_SETUP_SCRIPT="scripts/cpu_setup.sh"' "$REPO/deploy/conf/space-heater.conf.template" && ok "template enables the shipped hook" || nok "template enables the shipped hook"

echo "deploy: config.xml.template"
CX="$REPO/deploy/conf/config.xml.template"
if command -v xmllint >/dev/null; then xmllint --noout "$CX" 2>/dev/null && ok "config.xml.template is well-formed XML" || nok "config.xml.template is well-formed XML" "$(xmllint --noout "$CX" 2>&1)"; fi
grep -q "<power v='full'/>" "$CX" && ok "template sets power full" || nok "template sets power full"
grep -q "<gpu v='true'/>" "$CX" && ! grep -qE "^\s*<slot .*type='CPU'" "$CX" && ok "template enables GPUs and has no CPU slot" || nok "template enables GPUs and has no CPU slot"
for k in user team passkey; do grep -q "<!-- <$k v=" "$CX" && ok "template documents commented-out $k" || nok "template documents $k"; done
! grep -E "<(user|team|passkey) v=" "$CX" | grep -qv "^\s*<!--" && ok "no identity values are active or committed" || nok "identity values must stay commented out"

echo "conf: conf/fah/config.xml.template (one GPU, full power, no CPU)"
FT="$REPO/conf/fah/config.xml.template"
[[ -f $FT ]] && ok "template exists" || nok "template exists"
if command -v xmllint >/dev/null; then xmllint --noout "$FT" 2>&1 && ok "well-formed XML" || nok "well-formed XML"; else ok "xmllint missing; skipped"; fi
active="$(sed -e ':a;N;$!ba;s/<!--[^>]*-->//g' "$FT" 2>/dev/null)"
grep -q "<power v='full'/>" <<<"$active" && ok "power full" || nok "power full" "$active"
[[ $(grep -c "<slot " <<<"$active") == 1 ]] && grep -q "<slot id='0' type='GPU'/>" <<<"$active" && ok "exactly one GPU slot" || nok "exactly one GPU slot" "$active"
grep -q "type='CPU'" <<<"$active" && nok "no CPU slot" || ok "no CPU slot"
grep -q "<cpu v='false'/>" <<<"$active" && ok "cpu folding off" || nok "cpu folding off"
for k in user team passkey; do grep -q "<$k v='[^']*'/>" <<<"$active" && ok "active <$k> entry" || nok "active <$k> entry" "$active"; done
grep -q "<user v='YOUR_" <<<"$active" && grep -q "<passkey v='YOUR_" <<<"$active" && ok "user and passkey are placeholders" || nok "user and passkey are placeholders"
[[ $(stat -c %a "$FT") == 600 ]] && ok "template is mode 600" || nok "template is mode 600" "$(stat -c %a "$FT")"
new_proj; HC2="$TMP/h2.conf"; printf 'FAH_CONFIG="conf/config.xml"\nRUN_SECONDS=100\nPOWEROFF_CMD="%s --now"\nSTARTUP_DELAY=0\n' "$STUBS/poweroff_stub" >"$HC2"
run "$P/scripts/dist.sh" --conf "$HC2" --fah-config "$FT" "$TMP/ph.tgz"; expect "dist refuses the unedited template" 2 "placeholders"
sed "s/YOUR_USERNAME/someone/; s/YOUR_PASSKEY_32_HEX_CHARACTERS/00000000000000000000000000000000/" "$FT" >"$TMP/filled.xml"
run "$P/scripts/dist.sh" --conf "$HC2" --fah-config "$TMP/filled.xml" "$TMP/ph.tgz"; expect "dist accepts it once filled in" 0 "Wrote"

echo "deploy: shipped gpu_setup.sh"
GS="$REPO/deploy/scripts/gpu_setup.sh"; GB="$TMP/gpubin"; mkdir -p "$GB"; : >"$GB/calls"
for c in nvidia-settings nvidia-smi nvidia-xconfig; do printf '#!/bin/sh\necho "%s $*" >>"%s/calls"\n' "$c" "$GB" >"$GB/$c"; chmod 755 "$GB/$c"; done
out="$(PATH="$GB:$PATH" "$GS" 2>&1)"; rc=$?
[[ $rc == 0 ]] && ok "gpu_setup.sh exits 0" || nok "gpu_setup.sh exits 0" "rc=$rc $out"
[[ ! -s $GB/calls ]] && ok "gpu_setup.sh runs no nvidia tools (comments only)" || nok "gpu_setup.sh is a no-op" "$(<"$GB/calls")"
[[ -x $GS ]] && ok "gpu_setup.sh is executable" || nok "gpu_setup.sh is executable"
grep -q '^GPU_SETUP_SCRIPT="scripts/gpu_setup.sh"' "$REPO/deploy/conf/space-heater.conf.template" && ok "template enables the shipped GPU hook" || nok "template enables the shipped GPU hook"

echo "deploy: install checks the CPU/GPU hook location"
sec_proj; HK="$TMP/hook-$RANDOM"; mkdir -p "$HK"; printf '#!/bin/bash\nexit 0\n' >"$HK/hook.sh"; chmod 755 "$HK/hook.sh"; chmod 777 "$HK"
echo "GPU_SETUP_SCRIPT=\"$HK/hook.sh\"" >>"$D/conf/space-heater.conf"
UNIT_DIR="$TMP/units" fr "$D/install.sh" --no-systemctl;   expect "hook in a world-writable dir refused" 1 "GPU_SETUP_SCRIPT runs as root"
chmod 755 "$HK"
UNIT_DIR="$TMP/units" fr "$D/install.sh" --no-systemctl;   expect "hook in a root-only dir accepted" 0 "Secured"
sec_proj; HK2="$TMP/hook2-$RANDOM"; mkdir -p "$HK2"; printf '#!/bin/bash\nexit 0\n' >"$HK2/cpu.sh"; chmod 755 "$HK2/cpu.sh"; chmod 777 "$HK2"
echo "CPU_SETUP_SCRIPT=\"$HK2/cpu.sh\"" >>"$D/conf/space-heater.conf"
UNIT_DIR="$TMP/units" fr "$D/install.sh" --no-systemctl;   expect "CPU hook in a world-writable dir refused" 1 "CPU_SETUP_SCRIPT runs as root"
sec_proj; printf '#!/bin/bash\nexit 0\n' >"$D/gpu.sh"; chmod 775 "$D/gpu.sh"
echo 'GPU_SETUP_SCRIPT="gpu.sh"' >>"$D/conf/space-heater.conf"
UNIT_DIR="$TMP/units" fr "$REAL_BASH" -c '"$1/install.sh" --no-systemctl && stat -c "%a %n" "$1/gpu.sh"' _ "$D"
expect "hook inside the dir is secured and kept executable" 0 "755 .*/gpu.sh"

echo
echo "passed: $pass  failed: $fail"
((fail == 0))
