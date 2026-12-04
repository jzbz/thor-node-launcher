#!/usr/bin/env bash
# shellcheck disable=SC2310 # no set -e here: failures are checked explicitly
# Tests: ci/tests/export-keyshare.sh (run it after any change here, with bash32 too).

source ./scripts/core.sh

# VAULT=<pubkey>[,<pubkey>...] is required: only the vaults the team named for the recovery leave
# the node, each with its ECDSA and EdDSA keyshare. Never all of them, and only of a retiring or
# inactive vault (the helper checks the chain): enough exports of an active vault would let whoever
# collects them rebuild its private key. Checked before any prompt.
[[ -n ${VAULT-} ]] || die "Set VAULT to the vault pubkeys the THORChain team named for the recovery: VAULT=<pubkey>[,<pubkey>...]"
[[ $VAULT =~ ^[a-z0-9]+(,[a-z0-9]+)*$ ]] || die "VAULT must be lowercase pubkeys separated by commas, with no spaces, line breaks or empty entries"
IFS=, read -r -a VAULTS <<<"$VAULT"

# Without AGE_RECIPIENT, on Linux, the keyshares are written in plaintext, so only to a memory file
# system: KEYSHARE_OUT, by default the user's runtime directory or /dev/shm. The operator encrypts
# them with age and deletes them.
on_memory_fs() {
  local fstype
  fstype=$(stat -f -c %T -- "$1" 2>/dev/null)
  [[ $fstype == tmpfs || $fstype == ramfs ]]
}
# With AGE_RECIPIENT set, on any OS, the script streams each keyshare into age instead, encrypted
# to it as it arrives, so no plaintext is written anywhere (see stream_export). On macOS, which has
# no tmpfs, nor the GNU stat and realpath these checks use, that is the only way.
STREAM=
[[ -z ${AGE_RECIPIENT-} ]] || STREAM=1
OS=$(uname -s)
if [[ -z $STREAM && $OS == Darwin ]]; then
  [[ -z ${KEYSHARE_OUT-} ]] || warn "KEYSHARE_OUT is not used on macOS: the keyshares are encrypted as they arrive, into a new directory in HOME=$HOME"
  die "Set AGE_RECIPIENT to the age key in the THORChain team's announcement: on macOS, each keyshare is encrypted to it as it arrives"
fi
if [[ -n $STREAM ]]; then
  EXPORT=stream_export
  EXT=age
  if [[ -n ${KEYSHARE_OUT-} ]]; then
    warn "KEYSHARE_OUT is not used: with AGE_RECIPIENT, the keyshares are encrypted as they arrive, into a new directory in HOME=$HOME"
  fi
  command -v age >/dev/null 2>&1 || die "age is not installed (brew install age, or apt install age): it encrypts each keyshare as it arrives"
  # A key age refuses stops the run here. Its value is never printed, and age's error is not shown
  # either (it repeats the value), in case a secret key was pasted by mistake.
  KEY_UPPER=$(printf %s "$AGE_RECIPIENT" | tr '[:lower:]' '[:upper:]')
  if [[ $KEY_UPPER == *AGE-SECRET-KEY-* || $KEY_UPPER == *AGE-PLUGIN-* || $KEY_UPPER == *"PRIVATE KEY"* ]]; then
    die "AGE_RECIPIENT holds a secret key (not printed here): set it to the public age1... key in the team's announcement, and keep the secret key private"
  fi
  age -r "$AGE_RECIPIENT" </dev/null >/dev/null 2>&1 || die "AGE_RECIPIENT is not an age recipient (not printed here): set it to the public age1... key in the team's announcement"
  [[ -d $HOME && -w $HOME ]] || die "HOME=$HOME is not a writable directory: the encrypted keyshares are written to a new directory there"
else
  EXPORT=export_plain
  EXT=json
  KEYSHARE_OUT=${KEYSHARE_OUT:-${XDG_RUNTIME_DIR:-/dev/shm}}
  # shellcheck disable=SC2016 # the variable name, for the operator to read
  SET_OUT='set KEYSHARE_OUT (by default $XDG_RUNTIME_DIR, else /dev/shm) to a tmpfs directory, or AGE_RECIPIENT to encrypt each keyshare as it arrives'
  # resolved once, so no symlink in the path can point elsewhere after the checks
  OUT_REAL=$(realpath -e -- "$KEYSHARE_OUT" 2>/dev/null) || die "KEYSHARE_OUT=$KEYSHARE_OUT does not exist: $SET_OUT"
  [[ -d $OUT_REAL && -w $OUT_REAL ]] || die "KEYSHARE_OUT=$KEYSHARE_OUT is not a writable directory: $SET_OUT"
  KEYSHARE_OUT=$OUT_REAL
  on_memory_fs "$KEYSHARE_OUT" || die "KEYSHARE_OUT=$KEYSHARE_OUT is not on a memory file system: $SET_OUT, so no plaintext keyshare is written to disk"
fi
# sha256sum, or shasum on macOS: it checks that each keyshare arrived whole
if command -v sha256sum >/dev/null 2>&1; then
  SHA256=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  SHA256=(shasum -a 256)
else
  die "Neither sha256sum nor shasum is installed: one checks that each keyshare arrived whole"
fi

get_node_info_short

node_exists || die "No existing THORNode found, make sure this is the correct name"
PHASE=$(kubectl -n "$NAME" get pod bifrost-0 -o jsonpath='{.status.phase}' 2>/dev/null)
[[ $PHASE == "Running" ]] || die "Pod bifrost-0 is not running: keyshares can only be read from the running bifrost of a validator"

bifrost_run() {
  kubectl exec -n "$NAME" bifrost-0 -c bifrost -- "$@" </dev/null
}

# Keyshares are decrypted inside the bifrost container, with the seed phrase from the secret
# mounted there. The helper goes in on stdin, read by its size, so it needs no end of input (which
# some API proxies never pass on): nothing is copied into the pod, and the request stays small
# enough for an API proxy. Only the plaintext leaves it, on stdout: no tty.
# Read once, so every call runs the same program.
HELPER=$(<./scripts/export-keyshare.py) || die "Cannot read ./scripts/export-keyshare.py"
# (macOS wc pads the count with spaces)
HELPER_SIZE=$(printf %s "$HELPER" | wc -c | tr -d ' ')
BOOTSTRAP="import sys; p = sys.stdin.buffer.read($HELPER_SIZE); len(p) == $HELPER_SIZE or sys.exit('export-keyshare: incomplete helper program'); exec(compile(p, 'export-keyshare.py', 'exec'), {'__name__': '__main__'})"
# It replaces the shell it runs in, so call it only in a subshell: $(helper ...) or helper ... &.
# In the background, $! is then kubectl itself, and run from a function it keeps the script's
# SIGINT and SIGQUIT: bash ignores them only for a simple command run in the background.
helper() {
  exec kubectl exec -i -n "$NAME" bifrost-0 -c bifrost -- python3 -I -c "$BOOTSTRAP" "$@" <<<"$HELPER"
}
# The same for any command: spawn <command> ... &.
spawn() {
  exec "$@"
}

# Export one keyshare in plaintext into $2.tmp and set got to its SHA-256. On failure, set reason
# and return 1.
export_plain() {
  # In the background, so that a signal is handled at once, not when the export returns.
  helper export "$1" >"$2.tmp" &
  if ! wait "$!"; then
    reason="the export or writing $2.tmp failed, see the error above"
  elif ! got=$("${SHA256[@]}" <"$2.tmp"); then
    reason="cannot compute the SHA-256 of $2.tmp"
  else
    return 0
  fi
  return 1
}

# Export one keyshare encrypted with age into $2.tmp, and set got to the SHA-256 of its plaintext.
# On failure, set reason and return 1. kubectl exec -> tee -> age, with tee also feeding the
# SHA-256: each runs as a job of this script, joined by FIFOs, which pass the plaintext on without
# storing it. So the plaintext is never in a file, every exit status is checked, a signal is
# handled at once, and remove_unfinished stops every step.
stream_export() {
  local kube copy sum enc
  if ! mkfifo "$2.in" "$2.enc" "$2.sum"; then
    rm -f "$2.in" "$2.enc" "$2.sum"
    reason="cannot create its FIFOs in $DIR"
    return 1
  fi
  spawn age -r "$AGE_RECIPIENT" -o "$2.tmp" <"$2.enc" &
  enc=$!
  spawn "${SHA256[@]}" <"$2.sum" >"$2.sha256" &
  sum=$!
  spawn tee "$2.enc" <"$2.in" >"$2.sum" &
  copy=$!
  helper export "$1" >"$2.in" &
  kube=$!
  wait "$kube"
  kube=$?
  wait "$copy"
  copy=$?
  wait "$sum"
  sum=$?
  wait "$enc"
  enc=$?
  rm -f "$2.in" "$2.enc" "$2.sum"
  # age first: when it fails, tee and kubectl fail too, writing to it
  if [[ $enc -ne 0 ]]; then
    reason="age failed to encrypt it, see the error above"
  elif [[ $kube -ne 0 ]]; then
    reason="the export failed, see the error above"
  elif [[ $copy -ne 0 || $sum -ne 0 ]] || ! got=$(<"$2.sha256"); then
    reason="cannot compute its SHA-256"
  else
    rm -f "$2.sha256"
    return 0
  fi
  rm -f "$2.sha256"
  return 1
}

# shellcheck disable=SC2016 # expanded in the pod, so the password stays there
SHOW_ADDRESS='echo "$SIGNER_PASSWD" | thornode keys show "$SIGNER_NAME" -a --keyring-backend file'
# The prelude (core.sh) loads SIGNER_PASSWD from the chart's SIGNER_PASSWD_FILE mount, in the pod.
ADDRESS=$(bifrost_run sh -c "$SIGNER_PASSWD_PRELUDE" sh sh -c "$SHOW_ADDRESS" 2>/dev/null)
if [[ ! $ADDRESS =~ ^[a-z]+1[a-z0-9]{38,}$ ]]; then
  # again for the error alone: its last line that is not usage text or the kubectl exit status
  REASON=$(bifrost_run sh -c "$SIGNER_PASSWD_PRELUDE" sh sh -c "$SHOW_ADDRESS" 2>&1 >/dev/null | grep -v -E '^(Usage:|Flags:|Global Flags:| |$)|command terminated with exit code' | tail -n 1)
  die "Cannot read the node address from bifrost: ${REASON:-no error output}"
fi
NODE_SUFFIX=${ADDRESS: -6}

KEYSHARES=$(helper list "${VAULTS[@]}") || die "Cannot list the keyshares of VAULT in bifrost, see the error above"

echo "=> Decrypting the keyshares of the VAULT pubkeys from THORNode $boldgreen$NAME$reset ($ADDRESS)"
skipped=0
exportable=0
while read -r pubkey format suffix digest; do
  # names from the pod become local paths
  [[ $pubkey =~ ^[a-z0-9]+$ && $suffix =~ ^[a-z0-9]+$ ]] || die "Unexpected keyshare listing from bifrost"
  case $format in
    encrypted | plain)
      [[ $digest =~ ^[0-9a-f]{64}$ ]] || die "Unexpected keyshare listing from bifrost: no SHA-256 for $pubkey"
      echo "   $pubkey ($format) -> $suffix-$NODE_SUFFIX.$EXT"
      exportable=$((exportable + 1))
      ;;
    *)
      case $format in
        unreadable) reason="cannot be read" ;;
        missing) reason="not on this node" ;;
        *) reason="$format" ;;
      esac
      echo "   $pubkey ${red}NOT EXPORTED, $reason (see above)$reset"
      skipped=$((skipped + 1))
      ;;
  esac
done <<<"$KEYSHARES"
[[ $exportable -gt 0 ]] || die "No keyshare can be exported. Send the THORChain team this output."

# a new directory per run, so the files of an earlier or concurrent run cannot be sent by mistake
umask 077
STARTED=$(date -u +%Y%m%dT%H%M%SZ)
# A declined or interrupted run keeps nothing: no plaintext and no incomplete set. The traps are set
# before the directory exists, so that no signal can leave a keyshare behind.
DIR=
finished=
SIGNALS=(HUP INT QUIT PIPE TERM)
remove_unfinished() {
  trap '' "${SIGNALS[@]}"
  # an export still running is stopped and waited for first, so that it writes no more
  local running
  running=$(jobs -p)
  if [[ -n $running ]]; then
    kill $running 2>/dev/null
    wait $running 2>/dev/null
  fi
  [[ -z $finished && -n $DIR ]] || return 0
  rm -f "$DIR"/*
  rmdir "$DIR"
}
# The first signal ignores the others, so that a second one cannot cut the cleanup short (make
# forwards a SIGTERM sent to its process group to the recipe, which then gets it twice). After the
# cleanup the script dies of that signal, as a calling shell or loop expects.
on_signal() {
  trap '' "${SIGNALS[@]}"
  remove_unfinished
  if [[ -n $finished && -n $STREAM ]]; then
    echo "Interrupted: the encrypted keyshares in $DIR are kept. Send the THORChain team the .age files." >&2
  elif [[ -n $finished ]]; then
    echo "Interrupted: the keyshares in $DIR are kept in plaintext. Encrypt them with age, then delete the directory." >&2
  fi
  trap - EXIT "$1"
  kill -s "$1" "$$"
  exit 1
}
for sig in "${SIGNALS[@]}"; do
  # shellcheck disable=SC2064 # the signal name is fixed here
  trap "on_signal $sig" "$sig"
done
trap remove_unfinished EXIT
if [[ -n $STREAM ]]; then
  DIR=$(mktemp -d "$HOME/keyshares-age-$NAME-$STARTED-XXXX") || die "Cannot create a directory in HOME=$HOME"
  echo "   into $DIR/, each encrypted with age to $AGE_RECIPIENT as it arrives"
else
  DIR=$(mktemp -d "$KEYSHARE_OUT/keyshares-$NAME-$STARTED-XXXX") || die "Cannot create a directory in KEYSHARE_OUT=$KEYSHARE_OUT"
  echo "   into $DIR/"
  warn "The keyshares are written there in plaintext. Encrypt them with age, then delete the directory: see docs/Export-Keyshares.md."
fi

# Always ask, even with TC_NO_CONFIRM: keyshares are exported only on the operator's word.
echo -n "$boldyellow:: Are you sure? Confirm [y/n]: $reset"
read -r ans
[[ $ans == y ]] || {
  echo "Aborted, nothing exported."
  exit 0
}
echo
# again after the prompt, which can wait any length of time: the tmpfs may be gone by now
[[ -n $STREAM ]] || on_memory_fs "$DIR" || die "$DIR is no longer on a memory file system, it changed during the prompt: run again"

failed=0
while read -r pubkey format suffix digest; do
  [[ $format == "encrypted" || $format == "plain" ]] || continue
  file="$DIR/$suffix-$NODE_SUFFIX.$EXT"
  # Only a keyshare whose SHA-256 matches the listing gets its final name: kubectl exec can exit 0
  # after a failed local write, such as on a full tmpfs, and age encrypts a cut-off stream too.
  if ! "$EXPORT" "$pubkey" "$file"; then
    : # the export set the reason
  elif [[ ${got%% *} != "$digest" ]]; then
    reason="it arrived incomplete, or changed since the listing (SHA-256 mismatch)"
  elif ! mv -f "$file.tmp" "$file"; then
    reason="cannot rename $file.tmp"
  else
    echo "   $file"
    continue
  fi
  rm -f "$file.tmp"
  warn "Failed to export $pubkey: $reason"
  failed=$((failed + 1))
done <<<"$KEYSHARES"
# a run that wrote nothing keeps nothing either
[[ $failed -lt $exportable ]] || die "No keyshare was exported, see the reasons above. Send the THORChain team this output."
finished=1

echo
if [[ -n $STREAM ]]; then
  [[ $((skipped + failed)) -eq 0 ]] || die "$((skipped + failed)) keyshare(s) were not exported. Send the THORChain team the .age files in $DIR and this output."
  echo "=> Send the THORChain team the .age files in $DIR: see docs/Export-Keyshares.md."
  exit 0
fi
if [[ $((skipped + failed)) -gt 0 ]]; then
  die "$((skipped + failed)) keyshare(s) were not exported. Encrypt the files in $DIR with age, delete the directory, and send the THORChain team the .age files and this output."
fi
echo "=> Encrypt the keyshares in $DIR with age, delete the directory, and send the THORChain team the .age files: see docs/Export-Keyshares.md."
