#!/usr/bin/env bash
# Read-only audit of what an operator's setup trusts RSA for (docs/RSA-2048-Advisory.md):
# - the Kubernetes API server certificate chain of the current kubectl context,
# - the kubeconfig's client certificate, if it authenticates with one,
# - every kubernetes.io/tls Secret in the cluster (ingress certificates),
# - the SSH keys in ~/.ssh and the ssh-agent of this machine.
# It changes nothing; RSA findings below 3072 bits are flagged.
# Exit status: 0 clean, 1 RSA below 3072 bits flagged, 2 openssl is missing,
# 3 nothing flagged but some checks could not run (so the result is incomplete).
set -euo pipefail

command -v openssl >/dev/null || {
  echo "openssl is required"
  exit 2
}
have_kubectl=0
# Resolve once so timeout and local config reads always run the same binary.
kubectl_bin=$(type -P kubectl) && have_kubectl=1
# Bound the calls that go over the network, so an unreachable (blackholed) API server
# costs seconds rather than minutes. kubectl config view is local and needs no bound.
# timeout(1) is coreutils; without it (stock macOS) only kubectl's own bound applies.
openssl_net=(openssl)
kubectl_net=("$kubectl_bin" --request-timeout=15s)
if command -v timeout >/dev/null; then
  openssl_net=(timeout 20 openssl)
  kubectl_net=(timeout 30 "$kubectl_bin" --request-timeout=15s)
fi

min_bits=3072
flagged=0
incomplete=0
ok() { printf '  \e[32mok\e[0m    %s\n' "$*"; }
flag() {
  printf '  \e[1;31mRSA\e[0m   %s\n' "$*"
  flagged=1
}
note() { printf '  \e[33mnote\e[0m  %s\n' "$*"; }
# A check that could not run: the audit is incomplete.
skip() {
  printf '  \e[33mskip\e[0m  %s\n' "$*"
  incomplete=1
}

# Describe one PEM certificate on stdin as "<algorithm> <bits>" (e.g. "RSA 2048", "EC 256").
cert_key() {
  local text bits
  if ! text=$(openssl x509 -noout -text 2>/dev/null); then
    echo unreadable
    return
  fi
  bits=$(sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p' <<<"$text")
  bits=${bits%%$'\n'*}
  # rsassaPss is an RSA key restricted to PSS signatures: the same modulus, judged the same way.
  if grep -Eq 'Public Key Algorithm: (rsaEncryption|rsassaPss)' <<<"$text"; then
    echo "RSA $bits"
  elif grep -q 'Public Key Algorithm: id-ecPublicKey' <<<"$text"; then
    echo "EC $bits"
  else
    sed -n 's/.*Public Key Algorithm: \(.*\)/\1/p' <<<"$text" | head -1
  fi
}

# Print and judge each certificate of a PEM bundle on stdin; $1 labels them.
# Call it with a redirect or process substitution, never at the end of a pipe:
# a pipe runs it in a subshell, which loses the flagged/incomplete status.
judge_bundle() {
  local label=$1 pem="" line n=0 key subject
  # The last line may lack a newline (a YAML |- scalar), and CRLF line ends are accepted.
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    pem+="$line"$'\n'
    if [[ $line == "-----END CERTIFICATE-----" ]]; then
      key=$(cert_key <<<"$pem")
      subject=$(openssl x509 -noout -subject -nameopt oneline <<<"$pem" 2>/dev/null | sed 's/^subject= *//' || true)
      if [[ $key =~ ^RSA\ ([0-9]+)$ ]] && ((BASH_REMATCH[1] < min_bits)); then
        flag "$label #$n $key: $subject"
      elif [[ $key == unreadable ]]; then
        skip "$label #$n: certificate could not be parsed"
      else
        ok "$label #$n $key: $subject"
      fi
      pem=""
      n=$((n + 1))
    fi
  done
  ((n > 0)) || skip "$label: no certificate found"
}

# Judge one SSH key: $1 label, $2 key type as ssh-keygen -l prints it (RSA, ED25519...), $3 bits.
# An OpenSSH certificate prints as <type>-CERT (RSA-CERT): it is judged by the key it certifies.
judge_ssh() {
  local label=$1 type=$2 bits=$3
  if [[ ${type%-CERT} != RSA ]]; then
    ok "$label: $type"
  elif [[ ! $bits =~ ^[0-9]+$ ]]; then
    skip "$label: $type key of unknown size"
  elif ((bits < min_bits)); then
    if [[ $type == RSA-CERT ]]; then
      flag "$label: $type $bits (have your SSH CA sign a replacement Ed25519 key)"
    else
      flag "$label: $type $bits (replace with ssh-keygen -t ed25519)"
    fi
  else
    ok "$label: $type $bits"
  fi
}

# Print "<bits> <type>" for the key file $1 from ssh-keygen -l ("2048 SHA256:... comment (RSA)").
# It reads only public data: OpenSSH private keys carry their public key in clear, and a key
# it cannot read without a passphrase prints nothing.
ssh_key_info() {
  ssh-keygen -lf "$1" </dev/null 2>/dev/null | awk 'NR == 1 { t = $NF; gsub(/[()]/, "", t); print $1, t }' || true
}

# A merged kubeconfig takes each named cluster or user from the first file
# defining it. Compare quoted names so configuration text stays out of the
# template and a newline in a name cannot match a separate entry.
config_cert_dir() {
  local field=$1 kind=cluster config selected names
  local -a configs
  if [[ $field == .users* ]]; then
    kind=user
  fi
  IFS=: read -r -a configs <<<"${KUBECONFIG:-$HOME/.kube/config}"
  selected=$("$kubectl_bin" config view --minify \
    -o "go-template={{printf \"%q\" (index .contexts 0).context.$kind}}" 2>/dev/null) || return 0
  for config in "${configs[@]}"; do
    [[ -f $config ]] || continue
    names=$("$kubectl_bin" config view --kubeconfig="$config" \
      -o "go-template={{range .${kind}s}}{{printf \"%q\\n\" .name}}{{end}}" 2>/dev/null) || return 0
    if grep -Fxq -- "$selected" <<<"$names"; then
      dirname -- "$config" || return 0
      return 0
    fi
  done
  return 0
}

# Inspect one certificate independently of other files referenced by the
# context. Stream combined PEMs through sed before capturing any shell data.
# Check plugin authentication only when the client certificate is absent.
audit_config_cert() {
  local label=$1 field=$2 pem file exec_plugin directory
  local filter='/^-----BEGIN CERTIFICATE-----/,/^-----END CERTIFICATE-----/p'
  # Emit a marker even for non-PEM input, without capturing any key material.
  if ! pem=$("$kubectl_bin" config view --minify --raw -o "jsonpath={${field}-data}" 2>/dev/null |
    base64 -d 2>/dev/null | sed -n -e '1i\
present' -e "$filter"); then
    skip "$label: certificate data lookup or decoding failed"
  elif [[ -n $pem ]]; then
    judge_bundle "$label" <<<"${pem#present}"
  elif ! file=$("$kubectl_bin" config view --minify -o "jsonpath={${field}}" 2>/dev/null); then
    skip "$label: certificate path lookup failed"
  elif [[ -z $file ]]; then
    [[ $field == .users* ]] || return 0
    if ! exec_plugin=$("$kubectl_bin" config view --minify -o jsonpath='{.users[0].user.exec.command}' 2>/dev/null); then
      skip "credential plugin lookup failed"
    elif [[ -n $exec_plugin ]]; then
      skip "exec credential plugin $exec_plugin: not inspected; if it returns a client certificate, check that certificate's key"
    else
      note "no client certificate (token or other auth)"
    fi
  else
    if [[ $file != /* ]]; then
      directory=$(config_cert_dir "$field")
      if [[ -z $directory ]]; then
        skip "$label $file: could not resolve relative certificate path"
        return
      fi
      file=$directory/$file
    fi
    if [[ ! -f $file ]] || ! pem=$(sed -n "$filter" 2>/dev/null <"$file"); then
      skip "$label $file: could not be read"
    else
      judge_bundle "$label" <<<"$pem"
    fi
  fi
}

if ((have_kubectl)); then
  context=$("$kubectl_bin" config current-context 2>/dev/null || echo 'no context')
  echo "Kubernetes API server ($context)"
  server=$("$kubectl_bin" config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  if [[ -z $server ]]; then
    skip "no API server in the current kubeconfig context"
  else
    hostport=${server#https://}
    hostport=${hostport%%/*}
    [[ $hostport == *:* ]] || hostport="$hostport:443"
    chain=$("${openssl_net[@]}" s_client -connect "$hostport" -servername "${hostport%:*}" -showcerts </dev/null 2>/dev/null |
      sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' || true)
    if [[ -n $chain ]]; then
      judge_bundle "served cert" <<<"$chain"
    else
      skip "could not reach $hostport to read its certificate"
    fi
    audit_config_cert "cluster CA" '.clusters[0].cluster.certificate-authority'
    note "a provider-managed CA (EKS, GKE, AKS, DOKS...) usually cannot be changed: keep the API endpoint private or IP-allowlisted"
  fi

  echo
  echo "kubeconfig client credentials"
  audit_config_cert "client cert" '.users[0].user.client-certificate'

  echo
  echo "TLS Secrets (ingress certificates)"
  # Project namespace, name and tls.crt in kubectl itself: the tls.key private keys never reach a shell variable.
  if rows=$("${kubectl_net[@]}" get secrets -A --field-selector type=kubernetes.io/tls \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.data.tls\.crt}{"\n"}{end}' 2>/dev/null); then
    [[ -n $rows ]] || ok "no kubernetes.io/tls Secrets"
    while IFS=$'\t' read -r ns name crt; do
      [[ -n $ns ]] || continue
      judge_bundle "$ns/$name" < <(base64 -d <<<"$crt" 2>/dev/null || true)
    done <<<"$rows"
  else
    skip "cannot list Secrets in every namespace with this kubeconfig"
  fi
else
  echo "Kubernetes"
  skip "kubectl is not installed: skipped the API server, kubeconfig and TLS Secret checks"
fi

echo
echo "SSH keys on this machine"
if ! command -v ssh-keygen >/dev/null; then
  skip "ssh-keygen is not installed: skipped the SSH key checks"
else
  shopt -s nullglob
  keys=0
  for file in "$HOME"/.ssh/*; do
    [[ -f $file ]] || continue
    if [[ $file == *.pub ]]; then
      label=$file
    else
      # A private key with no .pub beside it is still a default ssh identity (id_rsa...).
      if [[ -e $file.pub ]] || ! grep -q -- '-----BEGIN .*PRIVATE KEY-----' "$file" 2>/dev/null; then
        continue
      fi
      label="$file (private key, no .pub)"
    fi
    keys=$((keys + 1))
    info=$(ssh_key_info "$file")
    read -r bits type <<<"$info"
    if [[ -z ${type-} ]]; then
      skip "$label: could not read the key type and size"
    else
      judge_ssh "$label" "$type" "$bits"
    fi
  done
  ((keys > 0)) || note "no keys in ~/.ssh"
  note "keys at custom IdentityFile paths outside ~/.ssh are not checked"
  if command -v ssh-add >/dev/null && agent=$(ssh-add -l 2>/dev/null); then
    while read -r bits _ rest; do
      [[ -n $bits ]] || continue
      type=${rest##*(}
      type=${type%)}
      judge_ssh "ssh-agent ${rest% (*}" "$type" "$bits"
    done <<<"$agent"
  fi
fi
note "on servers: add the new ed25519 key to authorized_keys and log in with it in a second session first; only then remove ssh-rsa lines from authorized_keys, drop HostKey .../ssh_host_rsa_key and keep ssh-ed25519-cert-v01@openssh.com in PubkeyAcceptedAlgorithms if using SSH certificates"

echo
if ((flagged)); then
  echo "RSA (< $min_bits bits) is trusted above. See docs/RSA-2048-Advisory.md."
  exit 1
fi
if ((incomplete)); then
  echo "Nothing flagged, but the checks marked skip did not run: the result is incomplete."
  exit 3
fi
echo "Nothing above relies on RSA below $min_bits bits."
