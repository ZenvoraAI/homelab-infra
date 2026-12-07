# shellcheck shell=bash
# Shared by the deploy-gate tests (S2-SV review M8): the rest of each test
# stubs flock to `exit 0`, which proves nothing about the lock. This runs the
# gate against a real flock(2) lock held by another process. Needs TMP, BIN,
# fail() and run_gate() from the caller; the gate's lock file is "$TMP/lock".
#
#   gate_lock_test <LOCK_WAIT variable> <ssh command> <expected hand-over>
#     1. while another process holds the lock, the gate (wait 1 s) refuses
#        with "held the lock" and nothing is deployed;
#     2. when the holder lets go after 2 s, the gate (wait 20 s) waits for it
#        and then deploys, so "$TMP/out" is <expected hand-over>;
#     3. the installed copy ignores <LOCK_WAIT variable>: a stand-in whose only
#        change is the installed path it compares itself with (the real one,
#        /usr/local/sbin, cannot be written here) waits out a 2 s hold even
#        when told to wait 1 s, and deploys.
#   Needs GATE (the gate script) from the caller as well. Afterwards
#   $BIN/flock stays the real one.

LOCK_HOLD_SECONDS=2

# $BIN/flock: util-linux flock where there is one (the host, CI, ubuntu);
# else (macOS) a perl flock(2) shim of the one form the gates use,
# `flock -w <seconds> <fd>`. perl's flock is flock(2) on both, so the shim
# and the holder below contend for the same kind of lock as on the host.
install_real_flock() {
  local real
  real="$(command -v flock || true)"
  rm -f "$BIN/flock"
  if [ -n "$real" ]; then
    ln -s "$real" "$BIN/flock"
    return
  fi
  cat >"$BIN/flock" <<'SHIM'
#!/usr/bin/env perl
use strict;
use Fcntl qw(:flock);
use Time::HiRes qw(sleep time);
die "flock shim: usage: flock -w <seconds> <fd>\n" unless @ARGV == 3 && $ARGV[0] eq '-w';
my ($wait, $fd) = @ARGV[1, 2];
die "flock shim: bad timeout '$wait'\n" unless $wait =~ /^[0-9]+$/;
open(my $fh, '>&=', $fd) or die "flock shim: fd $fd: $!\n";
my $deadline = time + $wait;
until (flock($fh, LOCK_EX | LOCK_NB)) {
  exit 1 if time >= $deadline;
  sleep 0.1;
}
exit 0;
SHIM
  chmod +x "$BIN/flock"
}

# hold_lock <seconds>: another process holds "$TMP/lock" for <seconds>;
# returns once the lock is held. HOLDER_PID is that process.
hold_lock() {
  rm -f "$TMP/lock-held"
  perl -MFcntl=:flock -e 'open(my $f, ">", $ARGV[0]) or die "$!"; flock($f, LOCK_EX) or die "$!";
    open(my $r, ">", $ARGV[1]) or die "$!"; close $r; sleep $ARGV[2];' "$TMP/lock" "$TMP/lock-held" "$1" &
  HOLDER_PID=$!
  local tries=0
  until [ -e "$TMP/lock-held" ]; do
    tries=$((tries + 1))
    [ "$tries" -le 100 ] || fail "the lock holder never took the lock"
    sleep 0.1
  done
}

release_lock() { kill "$HOLDER_PID" 2>/dev/null || true; wait "$HOLDER_PID" 2>/dev/null || true; }

gate_lock_test() {
  local wait_var="$1" cmd="$2" expected="$3" out start
  install_real_flock

  hold_lock 60
  rm -f "$TMP/out"
  if out="$(export "$wait_var=1"; run_gate "$cmd")"; then
    release_lock; fail "a held lock must refuse the deploy:\n$out"
  fi
  release_lock
  grep -q 'held the lock for 1s' <<<"$out" || fail "expected the held-lock refusal, got:\n$out"
  [ ! -e "$TMP/out" ] || fail "a deploy ran while another held the lock"

  hold_lock "$LOCK_HOLD_SECONDS"
  start="$SECONDS"
  out="$(export "$wait_var=20"; run_gate "$cmd")" || { release_lock; fail "the gate did not wait for the lock:\n$out"; }
  release_lock
  [ "$((SECONDS - start))" -ge 1 ] || fail "the gate deployed without waiting for the held lock"
  [ "$(cat "$TMP/out")" = "$expected" ] || fail "unexpected hand-over after the wait: $(cat "$TMP/out")"

  local name installed
  name="$(basename "$GATE" .sh)"
  installed="$TMP/sbin/$name"
  mkdir -p "$TMP/sbin"
  sed "s|-ef /usr/local/sbin/$name ]|-ef $installed ]|" "$GATE" >"$installed"
  [ "$(diff "$GATE" "$installed" | grep -c '^>')" = 1 ] || fail "the installed stand-in must differ from $GATE in exactly one line"
  hold_lock "$LOCK_HOLD_SECONDS"
  rm -f "$TMP/out"
  start="$SECONDS"
  out="$(export "$wait_var=1"; GATE="$installed" run_gate "$cmd")" \
    || { release_lock; fail "the installed copy honoured $wait_var (refused after 1 s):\n$out"; }
  release_lock
  [ "$((SECONDS - start))" -ge 1 ] || fail "the installed copy deployed without waiting for the held lock"
  [ "$(cat "$TMP/out")" = "$expected" ] || fail "unexpected hand-over from the installed copy: $(cat "$TMP/out")"
}
