#!/usr/bin/env bash
# Read-only audit of what an operator's setup trusts RSA for (docs/RSA-2048-Advisory.md):
# - the Kubernetes API server certificate chain of the current kubectl context,
# - the kubeconfig's client certificate, if it authenticates with one,
# - every kubernetes.io/tls Secret in the cluster (ingress certificates),
# - the SSH keys in ~/.ssh and the ssh-agent of this machine.
# It changes nothing; RSA findings below 3072 bits are flagged.
# Exit status: 0 clean, 1 RSA below 3072 bits flagged, 2 a required tool is missing,
# 3 nothing flagged but some checks could not run (so the result is incomplete).
set -euo pipefail

for cmd in openssl jq; do
  command -v "$cmd" >/dev/null || {
    echo "$cmd is required"
    exit 2
  }
done
have_kubectl=0
command -v kubectl >/dev/null && have_kubectl=1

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
judge_ssh() {
  local label=$1 type=$2 bits=$3
  if [[ $type != RSA ]]; then
    ok "$label: $type"
  elif [[ ! $bits =~ ^[0-9]+$ ]]; then
    skip "$label: RSA key of unknown size"
  elif ((bits < min_bits)); then
    flag "$label: RSA $bits (replace with ssh-keygen -t ed25519)"
  else
    ok "$label: RSA $bits"
  fi
}

# Print "<bits> <type>" for the key file $1 from ssh-keygen -l ("2048 SHA256:... comment (RSA)").
# It reads only public data: OpenSSH private keys carry their public key in clear, and a key
# it cannot read without a passphrase prints nothing.
ssh_key_info() {
  ssh-keygen -lf "$1" </dev/null 2>/dev/null | awk 'NR == 1 { t = $NF; gsub(/[()]/, "", t); print $1, t }' || true
}

if ((have_kubectl)); then
  context=$(kubectl config current-context 2>/dev/null || echo 'no context')
  echo "Kubernetes API server ($context)"
  server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  if [[ -z $server ]]; then
    skip "no API server in the current kubeconfig context"
  else
    hostport=${server#https://}
    hostport=${hostport%%/*}
    [[ $hostport == *:* ]] || hostport="$hostport:443"
    chain=$(openssl s_client -connect "$hostport" -servername "${hostport%:*}" -showcerts </dev/null 2>/dev/null |
      sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' || true)
    if [[ -n $chain ]]; then
      judge_bundle "served cert" <<<"$chain"
    else
      skip "could not reach $hostport to read its certificate"
    fi
    ca=$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' 2>/dev/null || true)
    if [[ -n $ca ]]; then
      judge_bundle "cluster CA" < <(base64 -d <<<"$ca" 2>/dev/null || true)
    fi
    note "a provider-managed CA (EKS, GKE, AKS, DOKS...) usually cannot be changed: keep the API endpoint private or IP-allowlisted"
  fi

  echo
  echo "kubeconfig client credentials"
  client_cert=$(kubectl config view --minify --raw -o jsonpath='{.users[0].user.client-certificate-data}' 2>/dev/null || true)
  exec_plugin=$(kubectl config view --minify -o jsonpath='{.users[0].user.exec.command}' 2>/dev/null || true)
  if [[ -n $client_cert ]]; then
    judge_bundle "client cert" < <(base64 -d <<<"$client_cert" 2>/dev/null || true)
  elif [[ -n $exec_plugin ]]; then
    # The plugin may return a token or a client certificate (clientCertificateData); this audit does not run it.
    skip "exec credential plugin $exec_plugin: not inspected; if it returns a client certificate, check that certificate's key"
  else
    note "no client certificate (token or other auth)"
  fi

  echo
  echo "TLS Secrets (ingress certificates)"
  # Project namespace, name and tls.crt in kubectl itself: the tls.key private keys never reach a shell variable.
  if rows=$(kubectl get secrets -A --field-selector type=kubernetes.io/tls \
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
note "on servers: add the new ed25519 key to authorized_keys and log in with it in a second session first; only then remove ssh-rsa lines from authorized_keys, drop HostKey .../ssh_host_rsa_key and set PubkeyAcceptedAlgorithms/HostKeyAlgorithms to ssh-ed25519 in sshd_config"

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
