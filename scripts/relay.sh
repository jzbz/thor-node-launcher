#!/usr/bin/env bash

source ./scripts/core.sh

# A message can carry file attachments for the devs. They are posted to the
# same public channel, so each file is age-encrypted on this machine to the
# dev recipients pinned in RELAY_RECIPIENTS: the relay host, Discord and other
# readers only ever see ciphertext. The signed message carries each file's
# sha256 and size; the relay accepts only uploads that match.
RELAY_RECIPIENTS=./scripts/relay-recipients.txt
# Both the signed message (sent by the thornode CLI in the pod) and the uploads
# (sent from here) must reach the same relay. resolve_relay_url picks one URL
# and the CLI gets it too: NODE_RELAY_URL if set here, else the pod's own
# THOR_NODE_RELAY_URL (thornode `env:` in the chart values), else the default.
DEFAULT_NODE_RELAY_URL=https://node-relay-bot.herokuapp.com
MAX_ATTACHMENT_BYTES=$((8 * 1024 * 1024))
MAX_ATTACHMENTS=5
MANIFEST_HEADER="[relay-attachments v1]"

get_node_info_short
get_discord_channel
get_discord_message

# Function to ask for confirmation
ask_confirmation() {
  while true; do
    # Prompt the user
    read -rp "Is this message correct? \"${DISCORD_MESSAGE}\" (Y/N): " yn || [[ -n $yn ]] || die "no answer, exiting"

    case ${yn} in
      [Yy]*) break ;; # If yes, exit the loop
      [Nn]*)
        echo "exiting..."
        exit
        ;;                                  # If no, exit the script or modify the behavior as needed
      *) echo "Please answer yes or no." ;; # If the input is invalid, ask again
    esac
  done
}

sha256_of() {
  if command -v sha256sum >/dev/null; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Check age and curl are installed and every pinned recipient is a valid age
# public key. Encryption uses exactly the keys checked here (AGE_ARGS), not a
# second parse of the file by age.
verify_age_recipients() {
  command -v age >/dev/null || die "age is required for attachments: https://github.com/FiloSottile/age#installation"
  command -v curl >/dev/null || die "curl is required for attachments"
  [[ -f $RELAY_RECIPIENTS ]] || die "missing $RELAY_RECIPIENTS"

  local recipients
  recipients=$(grep -v '^[[:space:]]*\(#\|$\)' "$RELAY_RECIPIENTS" | tr -d '\r' || true)
  [[ -n $recipients ]] || die "no recipients in $RELAY_RECIPIENTS: the devs have not published an age key yet"

  local r
  AGE_ARGS=()
  echo "=> Attachments will be encrypted to:"
  while read -r r; do
    [[ $r =~ ^age1[02-9ac-hj-np-z]{58}$ ]] || die "invalid age recipient in $RELAY_RECIPIENTS: $r"
    # age checks the bech32 checksum and key encoding
    age -r "$r" </dev/null >/dev/null 2>&1 || die "age rejected recipient in $RELAY_RECIPIENTS: $r"
    AGE_ARGS+=(-r "$r")
    echo "     $r"
  done <<<"$recipients"
}

# Encrypt each file into $ATTACH_DIR and build the signed manifest.
prepare_attachments() {
  [[ ${#FILES[@]} -le $MAX_ATTACHMENTS ]] || die "at most $MAX_ATTACHMENTS attachments"
  verify_age_recipients

  ATTACH_DIR=$(mktemp -d)
  trap 'rm -rf "$ATTACH_DIR"' EXIT
  MANIFEST=""
  ATTACH_SHAS=()
  ATTACH_PATHS=()

  local f name out sha size
  for f in "${FILES[@]}"; do
    f=${f/#\~/${HOME}}
    [[ -f $f && -r $f ]] || die "not a readable file: $f"
    name=$(basename "$f" | tr -c 'A-Za-z0-9._\n-' '_' | sed 's/^[^A-Za-z0-9]*//' | cut -c1-90)
    [[ -n $name ]] || name=attachment
    name="$name.age"
    out="$ATTACH_DIR/$name"
    [[ ! -e $out ]] || die "two attachments share the name $name"

    age "${AGE_ARGS[@]}" -o "$out" "$f" || die "age failed to encrypt $f"
    size=$(wc -c <"$out" | tr -d ' ')
    [[ $size -le $MAX_ATTACHMENT_BYTES ]] || die "$f is $size bytes encrypted; the limit is $MAX_ATTACHMENT_BYTES (compress it first)"
    sha=$(sha256_of "$out")

    MANIFEST+="$sha $size $name"$'\n'
    ATTACH_SHAS+=("$sha")
    ATTACH_PATHS+=("$out")
    echo "     $f -> $name ($size bytes, sha256 $sha)"
  done
}

# The relay keeps each file pending for 15 minutes and lets a failed post be
# retried, so retry on no response or a 5xx. -w reports the HTTP status
# (--fail-with-body needs curl 7.76+, newer than some operator hosts have).
upload_attachments() {
  local upload_id=$1 i name attempt out code
  for i in "${!ATTACH_PATHS[@]}"; do
    name=$(basename "${ATTACH_PATHS[$i]}")
    for attempt in 1 2 3; do
      echo "=> Uploading $name (attempt $attempt)"
      out=$(curl -sS --max-time 300 -w '\n%{http_code}' \
        -H 'Content-Type: application/octet-stream' \
        --data-binary @"${ATTACH_PATHS[$i]}" \
        "$NODE_RELAY_URL/upload/$upload_id/${ATTACH_SHAS[$i]}") || out=$'\n000'
      code=${out##*$'\n'}
      [[ -z ${out%$'\n'*} ]] || echo "${out%$'\n'*}"
      [[ $code != 200 ]] || continue 2
      [[ $code == 000 || $code == 5* ]] || break
      sleep $((attempt * 5))
    done
    die "upload of $name failed (HTTP $code); the message was posted without it"
  done
}

resolve_relay_url() {
  [[ -z ${NODE_RELAY_URL-} ]] || return 0
  local pod_url status
  # printf (not printenv) exits 0 when the variable is unset; the single
  # quotes are deliberate, so it expands in the pod, not here
  # shellcheck disable=SC2016
  pod_url=$(thornode_exec sh -c 'printf %s "${THOR_NODE_RELAY_URL-}"')
  status=$?
  # a failed lookup must not fall back to the default: that would override a
  # relay the pod is configured with
  [[ ${status} -eq 0 ]] || die "could not read the relay URL from thornode-0 (kubectl exec failed); nothing was sent"
  pod_url=${pod_url//$'\r'/}
  NODE_RELAY_URL=${pod_url:-$DEFAULT_NODE_RELAY_URL}
}
resolve_relay_url
NODE_RELAY_URL=${NODE_RELAY_URL%/}

# trim leanding and trailing whitesapce
DISCORD_MESSAGE=$(echo "${DISCORD_MESSAGE}" | sed 's/^[[:blank:]]*//;s/[[:blank:]]*$//')
[[ ${#DISCORD_MESSAGE} -le 1024 ]] || die "message is ${#DISCORD_MESSAGE} characters; the limit is 1024"

FILES=()
RECIPIENT_COUNT=$(grep -c -v '^[[:space:]]*\(#\|$\)' "$RELAY_RECIPIENTS" 2>/dev/null || true)
if [[ ${RECIPIENT_COUNT:-0} -eq 0 ]]; then
  # attachments stay off until the devs publish their age keys
  [[ -z ${RELAY_FILES-} ]] || die "attachments are disabled: no dev age keys in $RELAY_RECIPIENTS yet"
  echo "=> Attachments are disabled until the devs publish their age keys in $RELAY_RECIPIENTS; sending text only."
elif [[ -n ${RELAY_FILES+set} ]]; then
  # RELAY_FILES set (even empty) skips the prompt
  read -r -a FILES <<<"$RELAY_FILES"
else
  read -e -r -a FILES -p "=> Attach files for the devs, encrypted (space-separated paths, empty for none): "
fi
if [[ ${#FILES[@]} -gt 0 ]]; then
  warn "Attachments are posted publicly in #$DISCORD_CHANNEL. Only the devs can decrypt them, but everyone sees your node, the message text, and each file's name and size. Rename files whose names say too much."
  warn "The devs will read everything in the files: check logs for secrets (e.g. RPC URLs with API tokens) first."
  prepare_attachments
fi

echo "=> Relay: ${NODE_RELAY_URL}"
echo "Confirm Message: '${DISCORD_MESSAGE}'"
ask_confirmation

if [[ -z ${DISCORD_MESSAGE} ]]; then
  echo "no message, exiting"
  exit 1
fi

TEXT=$DISCORD_MESSAGE
if [[ ${#FILES[@]} -gt 0 ]]; then
  TEXT+=$'\n\n'"$MANIFEST_HEADER"$'\n'"$MANIFEST"
fi
[[ ${#TEXT} -le 2000 ]] || die "message plus attachment list is ${#TEXT} characters; the limit is 2000"

if [[ ${#FILES[@]} -eq 0 ]]; then
  thornode_exec env THOR_NODE_RELAY_URL="$NODE_RELAY_URL" /kube-scripts/retry.sh /kube-scripts/relay.sh "$DISCORD_CHANNEL" "$TEXT"
  exit
fi

# the CLI prints the relay's JSON reply as a quoted string; strip CRs and
# backslashes (octal 134) so the reply parses as plain JSON
RELAY_REPLY=$(thornode_exec env THOR_NODE_RELAY_URL="$NODE_RELAY_URL" /kube-scripts/retry.sh /kube-scripts/relay.sh "$DISCORD_CHANNEL" "$TEXT" | tr -d '\r\134')
echo "$RELAY_REPLY"
UPLOAD_ID=$(echo "$RELAY_REPLY" | grep -o '"upload_id": *"[0-9a-f-]*"' | sed 's/.*"\([0-9a-f-]*\)"$/\1/')
[[ -n $UPLOAD_ID ]] || die "the relay did not accept the message; no files were sent"
upload_attachments "$UPLOAD_ID"
echo "=> Message and ${#FILES[@]} attachment(s) relayed"
