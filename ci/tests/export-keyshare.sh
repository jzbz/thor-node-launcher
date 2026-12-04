#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # each check is a string that ok evaluates, so it reads them
# shellcheck disable=SC2312 # a failing command fails the check that runs it
#
# Tests for scripts/export-keyshare.sh against a mock kubectl: "kubectl exec" runs the command
# here, as if in the bifrost container, and a fake scripts/export-keyshare.py serves fixture
# keyshares with the real helper's list/export interface. No cluster, no real keyshare.
#
#   ci/tests/export-keyshare.sh [all|linux|macos|stress|bash32]
#
#   linux   both paths on this Linux machine: plaintext into a tmpfs, and streaming into age with
#           AGE_RECIPIENT set. Needs a tmpfs at /dev/shm.
#   macos   the streaming path as on macOS, signals sent mid-export included. On Linux it is
#           emulated: uname says Darwin, and PATH has no stat, realpath or sha256sum, only shasum,
#           but the other tools are still the GNU ones. On a Mac it runs with the real tools.
#   stress  the streaming happy path 40 times in a row.
#   all     linux and macos (the default; macos only, on a Mac).
#   bash32  macos and stress under bash 3.2, the macOS /bin/bash, in a bash:3.2.57 container
#           (pinned by digest; the alpine packages it adds are not pinned).
#
# Needs bash, python3, age, age-keygen, pgrep, and sha256sum or shasum (docker for bash32).
# Bash 3.2 compatible itself. Exits non-zero if a check fails. Not run by CI: run it by hand after
# a change to scripts/export-keyshare.sh.

MODE=${1:-all}
REPO=$(cd "$(dirname "$0")/../.." && pwd) || exit 1

if [[ $MODE == bash32 ]]; then
  # the files go in through tar, so no bind mount is needed
  tar -C "$REPO" -cf - scripts/core.sh scripts/menu.sh scripts/export-keyshare.sh ci/tests/export-keyshare.sh |
    docker run -i --rm bash:3.2.57@sha256:2556c2da19c32c1614d318645c73a7bf64d38be21cf69e98e3ca51f053983719 sh -c 'set -e
      apk add -q --no-cache python3 procps coreutils age >/dev/null
      mkdir /repo && cd /repo && tar -xf -
      bash ci/tests/export-keyshare.sh macos && bash ci/tests/export-keyshare.sh stress'
  exit
fi
HOST=$(uname -s)
if [[ $MODE == all && $HOST == Darwin ]]; then
  exec bash "$0" macos
fi
if [[ $MODE == all ]]; then
  bash "$0" linux
  linux=$?
  bash "$0" macos || exit 1
  exit "$linux"
fi
case $MODE in
  linux | macos | stress) ;;
  *)
    echo "usage: $0 [all|linux|macos|stress|bash32]" >&2
    exit 2
    ;;
esac
NEED=(python3 age age-keygen pgrep mkfifo)
if [[ $MODE == linux ]]; then
  NEED+=(stat realpath sha256sum)
elif [[ $HOST == Darwin ]] || ! command -v sha256sum >/dev/null 2>&1; then
  NEED+=(shasum)
fi
for t in "${NEED[@]}"; do
  command -v "$t" >/dev/null 2>&1 || {
    echo "$t is not installed" >&2
    exit 2
  }
done

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/export-keyshare-test.XXXXXX") || exit 1
trap 'rm -rf "$ROOT"' EXIT
SHM=''
pass=0
fail=0
ok() {
  if eval "$2"; then
    pass=$((pass + 1))
    echo "  PASS $1"
  else
    fail=$((fail + 1))
    echo "  FAIL $1   [$2]"
  fi
}

# A copy of the scripts, with the fake helper in place of the real one.
mkdir -p "$ROOT/repo/scripts" "$ROOT/fix" "$ROOT/tmp" "$ROOT/tools"
cp "$REPO/scripts/core.sh" "$REPO/scripts/menu.sh" "$REPO/scripts/export-keyshare.sh" "$ROOT/repo/scripts/"
cat >"$ROOT/repo/scripts/export-keyshare.py" <<'EOF'
# Fake export-keyshare.py: serves the keyshares in KS_FIX. KS_TRUNC, KS_FAIL and KS_STALL list the
# pubkeys whose export sends half the bytes and then exits 0, exits 1, or stalls.
import hashlib, os, sys, time
FIX = os.environ["KS_FIX"]
def path(pk): return os.path.join(FIX, pk + ".json")
def data(pk):
    with open(path(pk), "rb") as f:
        return f.read()
def fail(m):
    sys.stderr.write("export-keyshare: %s\n" % m)
    sys.exit(1)
def flag(var, pk): return pk in os.environ.get(var, "").split(",")
a = sys.argv[1:]
if a[:1] == ["list"]:
    for pk in a[1:]:
        if os.path.exists(path(pk)):
            print("%s plain %s %s" % (pk, pk[-6:], hashlib.sha256(data(pk)).hexdigest()))
        else:
            print("%s missing none none" % pk)
elif len(a) == 2 and a[0] == "export":
    pk = a[1]
    if not os.path.exists(path(pk)): fail("no keyshare file for %s" % pk)
    if sys.stdout.isatty(): fail("refusing to write a plaintext keyshare to a terminal")
    d = data(pk)
    out = sys.stdout.buffer
    if flag("KS_TRUNC", pk) or flag("KS_FAIL", pk) or flag("KS_STALL", pk):
        out.write(d[: len(d) // 2]); out.flush()
        if flag("KS_STALL", pk):
            open(os.environ["KS_STALLED"], "w").close()
            time.sleep(60)
        if flag("KS_FAIL", pk): fail("simulated export failure")
        sys.exit(0)
    out.write(d); out.flush()
else:
    fail("usage: list <pubkey>... | export <pubkey>")
EOF
cat >"$ROOT/tools/kubectl" <<'EOF'
#!/bin/sh
# Mock kubectl: "exec ... -- cmd" runs cmd here. Logs its argv to KS_LOG.
printf '%s\n' "$*" >>"$KS_LOG"
for a in "$@"; do
  case $a in
    exec)
      while [ "$1" != "--" ]; do shift; done
      shift
      exec "$@"
      ;;
    cosmosfullnode/*) exit 0 ;;
    jsonpath=*)
      printf Running
      exit 0
      ;;
    *) ;;
  esac
done
exit 1
EOF
# Mock thornode: "keys show" with the file keyring, which reads the password from stdin.
cat >"$ROOT/tools/thornode" <<'EOF'
#!/bin/sh
read -r pw || pw=
cat >/dev/null
if [ "$pw" != pw ]; then
  echo "Error: aes decrypt: incorrect passphrase" >&2
  exit 1
fi
echo thor1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq7nd4xy
EOF
# The chart's tmpfs password mount, as SIGNER_PASSWD_FILE points at it (no trailing newline).
printf pw >"$ROOT/signer-password"
printf '#!/bin/sh\necho Darwin\n' >"$ROOT/tools/uname"
printf '#!/bin/sh\nexit 0\n' >"$ROOT/tools/tput"
# an age that fails mid-stream: the trial encryption (no -o) works, an export (-o) reads part of
# the keyshare and exits 1
cat >"$ROOT/tools/age-fails" <<EOF
#!/bin/sh
for a in "\$@"; do
  if [ "\$a" = -o ]; then
    "$(command -v head)" -c 1000 >/dev/null
    echo "age: simulated failure" >&2
    exit 1
  fi
done
exec "$(command -v age)" "\$@"
EOF
printf '#!/bin/sh\necho "mkfifo: simulated failure" >&2\nexit 1\n' >"$ROOT/tools/mkfifo-fails"
chmod +x "$ROOT/tools/"*
NODE6=7nd4xy

PK1=thorpub1addwnpepqaaaaaaaaaaaaaaaa111aa1
PK2=thorpub1addwnpepqbbbbbbbbbbbbbbbb222bb2
PK3=thorpub1addwnpepqcccccccccccccccc333cc3
# one large keyshare (200 KB, more than a pipe buffer) and one small, with a marker to find leaks
python3 - "$ROOT/fix" "$PK1" "$PK2" <<'EOF'
import json, sys
d, a, b = sys.argv[1:]
for pk, n in ((a, 4000), (b, 40)):
    doc = {"pub_key": pk, "marker": "SECRETMARK", "pad": ["%048d" % i for i in range(n)]}
    with open("%s/%s.json" % (d, pk), "w") as f:
        f.write(json.dumps(doc))
EOF
age-keygen -o "$ROOT/id.txt" 2>/dev/null
REC=$(age-keygen -y "$ROOT/id.txt")
SECRET=$(grep AGE-SECRET "$ROOT/id.txt")

# The PATH of the script under test. On macOS: no stat, realpath or sha256sum, and uname says Darwin.
BIN=$ROOT/bin
mkdir "$BIN"
for t in bash env sh cat wc tr grep tail sleep date mktemp mkfifo tee rm rmdir mv stty python3 age; do
  ln -s "$(command -v "$t")" "$BIN/$t"
done
ln -s "$ROOT/tools/kubectl" "$BIN/kubectl"
ln -s "$ROOT/tools/thornode" "$BIN/thornode"
if command -v tput >/dev/null 2>&1; then
  ln -s "$(command -v tput)" "$BIN/tput"
else
  ln -s "$ROOT/tools/tput" "$BIN/tput"
fi
if [[ $MODE == linux ]]; then
  for t in uname stat realpath sha256sum; do ln -s "$(command -v "$t")" "$BIN/$t"; done
elif [[ $HOST == Darwin ]]; then
  for t in uname shasum; do ln -s "$(command -v "$t")" "$BIN/$t"; done
else
  ln -s "$ROOT/tools/uname" "$BIN/uname"
  # shasum as on macOS: the host's own, or one that runs sha256sum
  if SUM=$(command -v sha256sum); then
    printf "#!/bin/sh\n[ \"\$1 \$2\" = \"-a 256\" ] || exit 2\nshift 2\nexec '%s' \"\$@\"\n" "$SUM" >"$ROOT/tools/shasum"
    chmod +x "$ROOT/tools/shasum"
    ln -s "$ROOT/tools/shasum" "$BIN/shasum"
  else
    ln -s "$(command -v shasum)" "$BIN/shasum"
  fi
fi
# the same PATH with no age, with an age that fails mid-stream, and with a mkfifo that fails
NOAGE=$ROOT/bin-noage
AGEFAILS=$ROOT/bin-agefails
NOFIFO=$ROOT/bin-nofifo
for b in "$NOAGE" "$AGEFAILS" "$NOFIFO"; do cp -R "$BIN" "$b"; done
rm -f "$NOAGE/age" "$AGEFAILS/age" "$NOFIFO/mkfifo"
ln -s "$ROOT/tools/age-fails" "$AGEFAILS/age"
ln -s "$ROOT/tools/mkfifo-fails" "$NOFIFO/mkfifo"

# The settings of the next run.
reset_env() {
  ANSWER=y VAULT=$PK1,$PK2 AREC=$REC XDG='' KOUT='' TRUNC='' FAILS='' STALL='' PATHBIN=$BIN BG='' GROUP=''
  # how bifrost holds the keyring password: SIGNER_PASSWD=pw (env), or only SIGNER_PASSWD_FILE
  # pointing at the mounted file (file) or at no file (nofile)
  PWMODE='env'
}
# Run the script as case $1, with only the environment above. Sets RC (or PID, in the
# background), OUT, LOG (the kubectl argv) and H (its HOME).
run() {
  CASE=$1
  H=$ROOT/home-$CASE
  LOG=$ROOT/kubectl-$CASE.log
  OUT=$ROOT/out-$CASE.txt
  STALLED=$ROOT/stalled-$CASE
  mkdir -p "$H"
  : >"$LOG"
  printf '%s\n' "$ANSWER" >"$ROOT/answer-$CASE"
  case $PWMODE in
    file) PWVAR=SIGNER_PASSWD_FILE=$ROOT/signer-password ;;
    nofile) PWVAR=SIGNER_PASSWD_FILE=$ROOT/no-such-password ;;
    *) PWVAR=SIGNER_PASSWD=pw ;;
  esac
  set -- env -i PATH="$PATHBIN" HOME="$H" TMPDIR="$ROOT/tmp" KS_FIX="$ROOT/fix" KS_LOG="$LOG" \
    KS_TRUNC="$TRUNC" KS_FAIL="$FAILS" KS_STALL="$STALL" KS_STALLED="$STALLED" \
    "$PWVAR" SIGNER_NAME=thorchain NAME=thornode NET=mainnet VAULT="$VAULT" AGE_RECIPIENT="$AREC"
  [[ -z $XDG ]] || set -- "$@" XDG_RUNTIME_DIR="$XDG"
  [[ -z $KOUT ]] || set -- "$@" KEYSHARE_OUT="$KOUT"
  set -- "$@" ./scripts/export-keyshare.sh
  # In a process group of its own, with every signal at its default, as a terminal starts it: a
  # background job of a script has SIGINT and SIGQUIT ignored, python ignores SIGPIPE and
  # SIGXFSZ, and bash cannot trap a signal ignored at its start.
  [[ -z $GROUP ]] || set -- python3 -c 'import os, signal, sys
for s in ("SIGINT", "SIGQUIT", "SIGPIPE", "SIGXFSZ"):
    if hasattr(signal, s):
        signal.signal(getattr(signal, s), signal.SIG_DFL)
os.setsid()
os.execvp(sys.argv[1], sys.argv[1:])' "$@"
  cd "$ROOT/repo" || exit 1
  if [[ -n $BG ]]; then
    "$@" <"$ROOT/answer-$CASE" >"$OUT" 2>&1 &
    PID=$!
  else
    "$@" <"$ROOT/answer-$CASE" >"$OUT" 2>&1
    RC=$?
  fi
  cd - >/dev/null || exit 1
}
dirs_in() { find "$1" -maxdepth 1 -name 'keyshares-*' -type d | wc -l | tr -d ' '; }
dirs() { dirs_in "$H"; }
thedir() { find "${1:-$H}" -maxdepth 1 -name 'keyshares-*' -type d | head -n 1; }
nfiles() { find "$1" -mindepth 1 | wc -l | tr -d ' '; }
# (the tmpfs too, on Linux: the plaintext cases clear it before the next check)
leaks() {
  find "$ROOT" ${SHM:+"$SHM"} -type f ! -path "$ROOT/fix/*" ! -path "$ROOT/repo/*" ! -name 'out-*' -exec grep -l SECRETMARK {} + 2>/dev/null
}
# Every process the script starts runs in $ROOT/repo. Without /proc (macOS), the ones with $ROOT
# in their arguments: age and tee.
leftover_procs() {
  local p
  if [[ -d /proc/self ]]; then
    for p in /proc/[0-9]*; do
      [[ $(readlink "$p/cwd" 2>/dev/null) != "$ROOT/repo" ]] || return 0
    done
    return 1
  fi
  pgrep -f "$ROOT/" >/dev/null
}
decrypts_to() { age -d -i "$ROOT/id.txt" "$1" | cmp -s - "$ROOT/fix/$2.json"; }
# Wait up to $2 tenths of a second for process $1 to end. Fails if it is still running.
wait_exit() {
  local i=0
  while kill -0 "$1" 2>/dev/null; do
    [[ $i -lt $2 ]] || return 1
    sleep 0.1
    i=$((i + 1))
  done
}
wait_stalled() {
  local i=0
  while [[ ! -e $STALLED && $i -lt 100 ]]; do
    sleep 0.1
    i=$((i + 1))
  done
  [[ -e $STALLED ]]
}
# what every run must leave behind: no plaintext, no FIFO or temporary file, no process
# (the terminal output is checked per case, so that one leak is reported once; with $2, the
# processes were checked before the process group was killed)
clean_after() {
  ok "$1: no plaintext outside the fixtures" '[[ -z $(leaks) ]]'
  ok "$1: no FIFO, .tmp or .sha256 left" '[[ -z $(find "$H" \( -type p -o -name "*.tmp" -o -name "*.sha256" \) 2>/dev/null) ]]'
  [[ -n ${2-} ]] || ok "$1: no process left" '! leftover_procs'
  ok "$1: no keyshare or age secret in the kubectl argv" '! grep -q -i -e SECRETMARK -e AGE-SECRET "$LOG"'
  ok "$1: no keyshare or age secret in the terminal output" '! grep -q -i -e SECRETMARK -e AGE-SECRET "$OUT"'
}
# Whether process group $1, or anything in $ROOT/repo, still runs after a grace of 2 s for
# the processes that are still exiting.
group_left() {
  local i=0
  while pgrep -g "$1" >/dev/null || leftover_procs; do
    [[ $i -lt 20 ]] || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}
# a streaming run that exported both keyshares
streamed_both() {
  D=$(thedir)
  ok "$1: exit 0, the two .age files in a new directory in HOME" '[[ $RC -eq 0 && $(dirs) -eq 1 && $(nfiles "$D") -eq 2 ]]'
  ok "$1: both decrypt byte for byte (200 KB and small)" 'decrypts_to "$D/${PK1: -6}-$NODE6.age" "$PK1" && decrypts_to "$D/${PK2: -6}-$NODE6.age" "$PK2"'
  clean_after "$1"
}
# signals sent while an export is stalled mid-stream
# AGE_RECIPIENT values the script must refuse before any kubectl call, without printing them:
# an age secret key as is, in lower case, padded, quoted, or as a whole identity file, and a
# malformed key.
recipient_cases() {
  local c secret_body
  secret_body=${SECRET#AGE-SECRET-KEY-}
  for c in secret secret-lower secret-padded secret-quoted identity-file malformed; do
    reset_env
    case $c in
      secret) AREC=$SECRET ;;
      secret-lower) AREC=$(printf %s "$SECRET" | tr '[:upper:]' '[:lower:]') ;;
      secret-padded) AREC=" $SECRET" ;;
      secret-quoted) AREC="\"$SECRET\"" ;;
      identity-file) AREC=$(cat "$ROOT/id.txt") ;;
      *) AREC=age1notakey ;;
    esac
    run "$1-rec-$c"
    if [[ $c == malformed ]]; then
      ok "$1 malformed AGE_RECIPIENT: refused before any kubectl call, not printed" '[[ $RC -eq 1 && ! -s $LOG ]] && grep -q "is not an age recipient (not printed here)" "$OUT" && ! grep -q age1notakey "$OUT"'
    else
      ok "$1 AGE_RECIPIENT $c: refused before any kubectl call, the key not printed" '[[ $RC -eq 1 && ! -s $LOG ]] && grep -q "holds a secret key" "$OUT" && ! grep -q -i -F "$secret_body" "$OUT"'
    fi
  done
}
signal_cases() {
  reset_env
  KOUT=$1 AREC=$2 STALL=$PK1 BG=1
  run "$3-sigterm"
  wait_stalled
  ok "$3 SIGTERM: export stalled mid-stream" '[[ -e $STALLED ]]'
  ok "$3 SIGTERM: the running export's processes are seen (control for clean_after)" 'leftover_procs'
  T0=$(date +%s)
  kill -s TERM "$PID"
  wait "$PID"
  RC=$?
  T1=$(date +%s)
  ok "$3 SIGTERM to the script alone: handled at once, dies of TERM" '[[ $RC -eq 143 && $((T1 - T0)) -le 3 ]]'
  ok "$3 SIGTERM: no directory left" '[[ $(dirs) -eq 0 && ( -z $KOUT || $(dirs_in "$KOUT") -eq 0 ) ]]'
  clean_after "$3-sigterm"
}

echo "== $MODE, bash $(bash -c 'echo $BASH_VERSION')"
if [[ $MODE == stress ]]; then
  # every job's exit status must be kept for its wait, however the four jobs end
  n=0
  while [[ $n -lt 40 ]]; do
    reset_env
    run "s$n"
    D=$(thedir)
    ok "stress $n: exit 0, two good .age files" '[[ $RC -eq 0 && $(nfiles "$D") -eq 2 ]] && decrypts_to "$D/${PK1: -6}-$NODE6.age" "$PK1" && decrypts_to "$D/${PK2: -6}-$NODE6.age" "$PK2"'
    n=$((n + 1))
  done
elif [[ $MODE == macos ]]; then
  reset_env
  run happy
  streamed_both happy
  D=$(thedir)
  ok "happy: named keyshares-age-thornode-*" '[[ $(basename "$D") == keyshares-age-thornode-* ]]'
  ok "happy: directory 0700, files 0600" '[[ $(ls -ld "$D" | cut -c1-10) == drwx------ && -z $(find "$D" -type f ! -perm 600) ]]'
  ok "happy: the listing shows the .age names" 'grep -q "${PK1: -6}-$NODE6.age" "$OUT"'
  ok "happy: says to send the .age files" 'grep -q "Send the THORChain team the .age files" "$OUT"'
  ok "happy: no tmpfs or missing-tool error" '! grep -q -i -e "not found" -e "tmpfs" -e "illegal option" "$OUT"'

  # bifrost with only the chart's password file, no SIGNER_PASSWD in its environment
  reset_env
  PWMODE='file'
  run pwfile
  streamed_both pwfile

  reset_env
  PWMODE='nofile'
  run nopwfile
  ok "unreadable SIGNER_PASSWD_FILE: run fails before any export, and says why" '[[ $RC -eq 1 && $(dirs) -eq 0 ]] && grep -q "unreadable or empty" "$OUT"'
  clean_after nopwfile

  reset_env
  TRUNC=$PK1
  run trunc
  D=$(thedir)
  ok "truncated stream that exits 0: run fails, SHA-256 mismatch" '[[ $RC -eq 1 ]] && grep -q "SHA-256 mismatch" "$OUT"'
  ok "truncated stream: only the good keyshare kept" '[[ $(nfiles "$D") -eq 1 && -f $D/${PK2: -6}-$NODE6.age ]]'
  clean_after trunc

  reset_env
  FAILS=$PK1
  run fail
  D=$(thedir)
  ok "kubectl exits 1 mid-stream: run fails, reason given" '[[ $RC -eq 1 ]] && grep -q "the export failed" "$OUT"'
  ok "kubectl exits 1: only the good keyshare kept" '[[ $(nfiles "$D") -eq 1 && -f $D/${PK2: -6}-$NODE6.age ]]'
  clean_after fail

  reset_env
  FAILS=$PK1,$PK2
  run allfail
  ok "every export fails: nothing exported, no directory" '[[ $RC -eq 1 && $(dirs) -eq 0 ]] && grep -q "No keyshare was exported" "$OUT"'
  clean_after allfail

  reset_env
  VAULT=$PK1,$PK3
  run missing
  D=$(thedir)
  ok "vault not on the node: NOT EXPORTED, run fails, the other kept" '[[ $RC -eq 1 && $(nfiles "$D") -eq 1 ]] && grep -q "NOT EXPORTED, not on this node" "$OUT"'

  reset_env
  mkdir -p "$ROOT/kout"
  KOUT=$ROOT/kout
  run kout
  ok "KEYSHARE_OUT set: warned as not used, .age files in HOME, nothing in KEYSHARE_OUT" '[[ $RC -eq 0 && $(dirs) -eq 1 && $(nfiles "$ROOT/kout") -eq 0 ]] && grep -q "KEYSHARE_OUT is not used" "$OUT"'

  reset_env
  ANSWER=n
  run decline
  ok "declined: aborted, no directory" '[[ $RC -eq 0 && $(dirs) -eq 0 ]] && grep -q "Aborted, nothing exported" "$OUT"'

  reset_env
  AREC=
  run norec
  ok "no AGE_RECIPIENT: refused before any kubectl call" '[[ $RC -eq 1 && ! -s $LOG ]] && grep -q "Set AGE_RECIPIENT" "$OUT"'

  reset_env
  AREC='' KOUT=$ROOT/kout
  run koutnorec
  ok "KEYSHARE_OUT and no AGE_RECIPIENT: both said before the refusal" '[[ $RC -eq 1 && ! -s $LOG ]] && grep -q "KEYSHARE_OUT is not used" "$OUT" && grep -q "Set AGE_RECIPIENT" "$OUT"'

  recipient_cases macos

  reset_env
  PATHBIN=$NOAGE
  run noage
  ok "age not installed: refused before any kubectl call" '[[ $RC -eq 1 && ! -s $LOG ]] && grep -q "age is not installed" "$OUT"'

  # In a process group of their own, in the background, so that a hang fails a check instead of
  # the run, and leaves no process behind.
  for c in agefails nofifo; do
    reset_env
    BG=1 GROUP=1
    if [[ $c == agefails ]]; then PATHBIN=$AGEFAILS; else PATHBIN=$NOFIFO; fi
    run "$c"
    ended=yes
    wait_exit "$PID" 200 || ended=no
    # what it left running is checked before the group is killed, which would hide it
    left=no
    if group_left "$PID"; then
      left=yes
      pgrep -l -g "$PID"
    fi
    kill -9 -- "-$PID" 2>/dev/null
    wait "$PID"
    RC=$?
    ok "$c: the run ends within 20 s" '[[ $ended == yes ]]'
    ok "$c: no process left when it ends" '[[ $ended == no || $left == no ]]'
    if [[ $c == agefails ]]; then
      # the 200 KB keyshare: age stops reading it, so tee and kubectl fail too, and age is named
      ok "age fails mid-stream: age named as the reason, nothing exported, no directory" '[[ $RC -eq 1 && $(dirs) -eq 0 ]] && grep -q "Failed to export $PK1: age failed to encrypt it" "$OUT" && grep -q "No keyshare was exported" "$OUT"'
    else
      ok "mkfifo fails: reason given, nothing exported, no directory" '[[ $RC -eq 1 && $(dirs) -eq 0 ]] && grep -q "Failed to export $PK1: cannot create its FIFOs" "$OUT" && grep -q "No keyshare was exported" "$OUT"'
    fi
    clean_after "$c" group-killed
  done

  signal_cases "" "$REC" stream

  for sig in INT HUP QUIT; do
    reset_env
    STALL=$PK1 BG=1 GROUP=1
    run "group$sig"
    wait_stalled
    T0=$(date +%s)
    kill -s "$sig" -- "-$PID"
    wait "$PID"
    RC=$?
    T1=$(date +%s)
    # bash always ignores SIGQUIT for itself, so after the cleanup it exits 1
    ok "SIG$sig to the process group (Ctrl-C etc.): handled at once" '[[ ($RC -gt 128 || $sig == QUIT && $RC -eq 1) && $((T1 - T0)) -le 3 ]]'
    ok "SIG$sig to the process group: no directory left" '[[ $(dirs) -eq 0 ]]'
    clean_after "group$sig"
  done

  reset_env
  STALL=$PK1 BG=1 GROUP=1
  run twice
  wait_stalled
  ok "the stalled run's process group is seen (control for group_left)" 'pgrep -g "$PID" >/dev/null'
  kill -s TERM -- "-$PID"
  sleep 0.002
  kill -s TERM -- "-$PID" 2>/dev/null
  wait "$PID"
  RC=$?
  ok "SIGTERM twice to the process group, 2 ms apart: no directory left" '[[ $RC -eq 143 && $(dirs) -eq 0 ]]'
  clean_after twice
else
  [[ $(stat -f -c %T /dev/shm 2>/dev/null) == tmpfs ]] || {
    echo "/dev/shm is not a tmpfs" >&2
    exit 2
  }
  SHM=$(mktemp -d /dev/shm/export-keyshare-test.XXXXXX) || exit 1
  trap 'rm -rf "$ROOT" "$SHM"' EXIT

  # without AGE_RECIPIENT: plaintext into the tmpfs, as before
  reset_env
  AREC='' KOUT=$SHM
  run tmpfs
  D=$(thedir "$SHM")
  ok "tmpfs: exit 0, the plaintext .json files in KEYSHARE_OUT" '[[ $RC -eq 0 && $(nfiles "$D") -eq 2 ]] && cmp -s "$D/${PK1: -6}-$NODE6.json" "$ROOT/fix/$PK1.json" && cmp -s "$D/${PK2: -6}-$NODE6.json" "$ROOT/fix/$PK2.json"'
  ok "tmpfs: says to encrypt them" 'grep -q "written there in plaintext" "$OUT" && grep -q "Encrypt the keyshares in" "$OUT"'
  ok "tmpfs: nothing in HOME" '[[ $(dirs) -eq 0 ]]'
  rm -rf "$D"

  reset_env
  AREC='' KOUT=$SHM TRUNC=$PK1
  run tmpfs-trunc
  D=$(thedir "$SHM")
  ok "tmpfs, truncated stream: SHA-256 mismatch, the good one kept" '[[ $RC -eq 1 && $(nfiles "$D") -eq 1 ]] && grep -q "SHA-256 mismatch" "$OUT"'
  rm -rf "$D"

  reset_env
  AREC='' XDG=$SHM ANSWER=n
  run tmpfs-xdg
  ok "no KEYSHARE_OUT: the tmpfs XDG_RUNTIME_DIR" '[[ $RC -eq 0 ]] && grep -q "into $SHM/keyshares-thornode-" "$OUT"'

  signal_cases "$SHM" "" tmpfs

  reset_env
  AREC='' XDG=$ROOT/no-such-dir
  run notmpfs
  ok "no tmpfs, no AGE_RECIPIENT: refused, both ways out named" '[[ $RC -eq 1 && ! -s $LOG ]] && grep -q "KEYSHARE_OUT=$ROOT/no-such-dir does not exist: set KEYSHARE_OUT" "$OUT" && grep -q "or AGE_RECIPIENT to encrypt" "$OUT"'

  if [[ $(stat -f -c %T "$ROOT") != tmpfs ]]; then
    mkdir -p "$ROOT/disk"
    reset_env
    AREC='' KOUT=$ROOT/disk
    run kout-disk
    ok "KEYSHARE_OUT on disk, no AGE_RECIPIENT: refused, AGE_RECIPIENT named" '[[ $RC -eq 1 && ! -s $LOG ]] && grep -q "is not on a memory file system" "$OUT" && grep -q "or AGE_RECIPIENT" "$OUT"'
  else
    echo "  SKIP KEYSHARE_OUT on disk: $ROOT is a tmpfs"
  fi

  # with AGE_RECIPIENT: streaming, even with a tmpfs
  reset_env
  XDG=$SHM
  run stream
  streamed_both "AGE_RECIPIENT with a tmpfs"
  ok "AGE_RECIPIENT with a tmpfs: nothing in the tmpfs" '[[ $(dirs_in "$SHM") -eq 0 ]]'

  reset_env
  KOUT=$SHM
  run stream-kout
  ok "AGE_RECIPIENT and KEYSHARE_OUT: warned as not used, streamed, nothing in KEYSHARE_OUT" '[[ $RC -eq 0 && $(dirs) -eq 1 && $(dirs_in "$SHM") -eq 0 ]] && grep -q "KEYSHARE_OUT is not used" "$OUT"'

  reset_env
  XDG=$SHM TRUNC=$PK1
  run stream-trunc
  D=$(thedir)
  ok "streaming, truncated stream: SHA-256 mismatch, the good one kept" '[[ $RC -eq 1 && $(nfiles "$D") -eq 1 ]] && grep -q "SHA-256 mismatch" "$OUT"'
  clean_after stream-trunc

  signal_cases "" "$REC" stream
  recipient_cases linux
fi
echo "== $MODE: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
