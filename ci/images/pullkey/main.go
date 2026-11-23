// pullkey opens a node's sealed registry pull token with the node's mnemonic and
// prints it as a Kubernetes docker-registry Secret; it also seals tokens.
//
//	pullkey open [--release 3.22.0] [--name thornode-private-pull] [--hrp thorpub] [--all]
//	    stdin: the mnemonic on the first line, then one base64 sealed token per line
//	    stdout: the Secret as JSON, for kubectl apply -f -; with --all, one Secret per line
//	    for every usable token sealed to this node (node-launcher then keeps a live one)
//	    exit 0: printed; 3: no live token for this node (and release); 2: bad input; 1: error
//
//	pullkey seal --pubkey thorpub1addwnpep... [--hrp thorpub]
//	    stdin: the token as JSON {"v":1,"registry","username","token",...}
//	    stdout: the sealed token, base64, one line
//
//	pullkey wait [--seconds 300]
//	    sleeps until SIGTERM or the deadline: node-launcher starts the pod with it and
//	    runs open with kubectl exec, whose output, unlike the container's, is not logged.
//
// The mnemonic is only ever read from stdin: never from arguments, the
// environment or a file, and it is never written anywhere. Error messages are
// fixed strings and never include input. Tokens are only accepted for the
// release-pull registry projects (registryPattern).
package main

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"regexp"
	"syscall"
	"time"
)

const (
	exitOK      = 0
	exitError   = 1
	exitUsage   = 2
	exitNoToken = 3

	maxOpenInput = 4 << 20  // the mnemonic and every node's sealed token
	maxSealInput = 64 << 10 // one token
	// The base64 of the largest token seal writes: open skips longer lines.
	maxSealedLine = (maxSealInput + eciesOverhead + 2) / 3 * 4
	openDeadline  = 2 * time.Minute
)

// now is replaced in tests.
var now = time.Now

func main() {
	os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "usage: pullkey open|seal|wait [flags] (see the source header)")
		return exitUsage
	}
	switch args[0] {
	case "open":
		// stdin may never reach EOF (a half-closed exec stream): never hang make update.
		timer := time.AfterFunc(openDeadline, func() {
			fmt.Fprintln(stderr, "pullkey open: timed out")
			os.Exit(exitError)
		})
		defer timer.Stop()
		return cmdOpen(args[1:], stdin, stdout, stderr)
	case "seal":
		return cmdSeal(args[1:], stdin, stdout, stderr)
	case "wait":
		return cmdWait(args[1:], stderr)
	default:
		fmt.Fprintln(stderr, "pullkey: unknown command; use open, seal or wait")
		return exitUsage
	}
}

// token is the sealed plaintext.
type token struct {
	V        int    `json:"v"`
	Registry string `json:"registry"`
	Username string `json:"username"`
	Token    string `json:"token"`
	Node     string `json:"node,omitempty"`
	Release  string `json:"release,omitempty"`
	Expires  string `json:"expires,omitempty"`
}

var (
	// The Secret's auth entry is keyed by this registry path, so the token is only
	// sent for that project's images (the kubelet matches the longest path prefix);
	// every other image keeps pulling anonymously.
	registryPattern = regexp.MustCompile(`^registry\.gitlab\.com/thorchain/thornode-release-pull(-[a-z]+)?$`)
	reUsername      = regexp.MustCompile(`^[A-Za-z0-9+._-]{1,255}$`)
	reToken         = regexp.MustCompile(`^[A-Za-z0-9_.-]{8,255}$`)
	reNode          = regexp.MustCompile(`^[a-z]{1,16}1[02-9ac-hj-np-z]{38,90}$`)
	reRelease       = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`)
	reSecretName    = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)
	reHRP           = regexp.MustCompile(`^[a-z]{1,16}$`)
)

var errToken = errors.New("the token is malformed")

func (t *token) validate() error {
	if t.V != 1 || !registryPattern.MatchString(t.Registry) || !reUsername.MatchString(t.Username) ||
		!reToken.MatchString(t.Token) ||
		(t.Node != "" && !reNode.MatchString(t.Node)) ||
		(t.Release != "" && !reRelease.MatchString(t.Release)) {
		return errToken
	}
	if t.Expires != "" {
		if _, err := time.Parse(time.DateOnly, t.Expires); err != nil {
			return errToken
		}
	}
	return nil
}

// expired reports whether the token is past its expiry, which GitLab applies at
// 00:00 UTC on that date.
func (t *token) expired() bool {
	return t.Expires != "" && now().UTC().Format(time.DateOnly) >= t.Expires
}

func decodeToken(b []byte) (*token, error) {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	var t token
	if err := dec.Decode(&t); err != nil {
		return nil, errToken
	}
	// Nothing may follow the object (dec.More misses a trailing "]" or "}").
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return nil, errToken
	}
	if err := t.validate(); err != nil {
		return nil, err
	}
	return &t, nil
}

// readAll reads at most limit bytes, failing on more. It reads into one buffer
// allocated up front, so no copy of the input (the mnemonic) is left behind in
// memory released while growing.
func readAll(r io.Reader, limit int) ([]byte, error) {
	b := make([]byte, limit+1)
	n, err := io.ReadFull(r, b)
	switch {
	case errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF):
		return b[:n], nil
	case err != nil:
		wipe(b)
		return nil, err
	default:
		wipe(b)
		return nil, errors.New("input too large")
	}
}

func cmdOpen(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("open", flag.ContinueOnError)
	fs.SetOutput(stderr)
	name := fs.String("name", "thornode-private-pull", "Secret name")
	release := fs.String("release", "", "only accept a token for this release")
	hrp := fs.String("hrp", "thorpub", "bech32 prefix to show this node's public key with")
	all := fs.Bool("all", false, "print every usable token sealed to this node, one Secret per line")
	if fs.Parse(args) != nil || fs.NArg() != 0 || !reSecretName.MatchString(*name) || !reHRP.MatchString(*hrp) ||
		(*release != "" && !reRelease.MatchString(*release)) {
		fmt.Fprintln(stderr, "pullkey open: bad arguments")
		return exitUsage
	}

	input, err := readAll(stdin, maxOpenInput)
	if err != nil {
		fmt.Fprintln(stderr, "pullkey open: cannot read stdin")
		return exitUsage
	}
	defer wipe(input)
	nl := bytes.IndexByte(input, '\n')
	if nl < 0 {
		fmt.Fprintln(stderr, "pullkey open: expected the mnemonic, then sealed tokens, on stdin")
		return exitUsage
	}
	priv, err := nodeKey(input[:nl])
	wipe(input[:nl])
	if err != nil {
		fmt.Fprintln(stderr, "pullkey open:", err)
		return exitUsage
	}
	defer priv.Zero()
	self := formatNodePubKey(*hrp, priv.PubKey())

	malformed, stale, invalid, found := 0, 0, 0, 0
	// Line by line over the input already in memory (bounded by maxOpenInput): no line, however
	// long, stops the search, so a bad line never hides a good one.
	for rest := input[nl+1:]; len(rest) > 0; {
		line := rest
		if i := bytes.IndexByte(rest, '\n'); i >= 0 {
			line, rest = rest[:i], rest[i+1:]
		} else {
			rest = nil
		}
		line = bytes.TrimSpace(line)
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		if len(line) > maxSealedLine {
			malformed++
			continue
		}
		sealed, err := base64.StdEncoding.Strict().DecodeString(string(line))
		if err != nil {
			malformed++
			continue
		}
		plain, err := eciesDecrypt(priv, sealed)
		if err != nil {
			continue // sealed to another node
		}
		t, err := decodeToken(plain)
		wipe(plain)
		if err != nil {
			// Anyone can seal to a node's public key: a bad line must not hide a good one.
			invalid++
			continue
		}
		if (*release != "" && t.Release != *release) || t.expired() {
			t.Token = ""
			stale++
			continue
		}
		out, err := dockerConfigSecret(*name, t)
		t.Token = ""
		if err != nil {
			fmt.Fprintln(stderr, "pullkey open: cannot build the Secret")
			return exitError
		}
		_, err = stdout.Write(out)
		wipe(out)
		if err != nil {
			return exitError
		}
		if !*all {
			return exitOK
		}
		found++
	}
	if found > 0 {
		return exitOK
	}
	if malformed > 0 {
		fmt.Fprintf(stderr, "pullkey open: skipped %d lines that are not base64 sealed tokens\n", malformed)
	}
	if invalid > 0 {
		fmt.Fprintf(stderr, "pullkey open: skipped %d malformed tokens sealed to this node\n", invalid)
	}
	if stale > 0 {
		fmt.Fprintf(stderr, "pullkey open: the token sealed to this node (%s) is expired or for another release\n", self)
		return exitNoToken
	}
	fmt.Fprintf(stderr, "pullkey open: no pull token is sealed to this node (%s)\n", self)
	return exitNoToken
}

// dockerConfigSecret renders a kubernetes.io/dockerconfigjson Secret as JSON.
func dockerConfigSecret(name string, t *token) ([]byte, error) {
	auth := base64.StdEncoding.EncodeToString([]byte(t.Username + ":" + t.Token))
	config, err := json.Marshal(map[string]any{
		"auths": map[string]any{
			t.Registry: map[string]string{"username": t.Username, "password": t.Token, "auth": auth},
		},
	})
	if err != nil {
		return nil, err
	}
	defer wipe(config)
	annotations := map[string]string{}
	if t.Node != "" {
		annotations["node-launcher.thorchain.org/pull-token-node"] = t.Node
	}
	if t.Release != "" {
		annotations["node-launcher.thorchain.org/pull-token-release"] = t.Release
	}
	if t.Expires != "" {
		annotations["node-launcher.thorchain.org/pull-token-expires"] = t.Expires
	}
	secret := map[string]any{
		"apiVersion": "v1",
		"kind":       "Secret",
		"type":       "kubernetes.io/dockerconfigjson",
		"metadata": map[string]any{
			"name":        name,
			"labels":      map[string]string{"app.kubernetes.io/managed-by": "node-launcher"},
			"annotations": annotations,
		},
		"data": map[string][]byte{".dockerconfigjson": config},
	}
	out, err := json.Marshal(secret)
	if err != nil {
		return nil, err
	}
	return append(out, '\n'), nil
}

func cmdSeal(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("seal", flag.ContinueOnError)
	fs.SetOutput(stderr)
	pubkey := fs.String("pubkey", "", "the node's pub_key_set.secp256k1 (bech32)")
	wantHRP := fs.String("hrp", "thorpub", "the net's public key prefix: thorpub, sthorpub or cthorpub")
	if fs.Parse(args) != nil || fs.NArg() != 0 || !reHRP.MatchString(*wantHRP) {
		fmt.Fprintln(stderr, "pullkey seal: bad arguments")
		return exitUsage
	}
	hrp, pub, err := parseNodePubKey(*pubkey)
	if err != nil {
		fmt.Fprintln(stderr, "pullkey seal: --pubkey is not a bech32 secp256k1 node public key")
		return exitUsage
	}
	if hrp != *wantHRP {
		fmt.Fprintln(stderr, "pullkey seal: --pubkey is not a key of this net (--hrp)")
		return exitUsage
	}
	input, err := readAll(stdin, maxSealInput)
	if err != nil {
		fmt.Fprintln(stderr, "pullkey seal: cannot read stdin")
		return exitUsage
	}
	defer wipe(input)
	t, err := decodeToken(input)
	if err != nil {
		fmt.Fprintln(stderr, "pullkey seal:", err)
		return exitUsage
	}
	plain, err := json.Marshal(t) // canonical, and what open will parse
	t.Token = ""
	if err != nil {
		return exitError
	}
	defer wipe(plain)
	sealed, err := eciesEncrypt(pub, plain, rand.Reader)
	if err != nil {
		fmt.Fprintln(stderr, "pullkey seal: encryption failed")
		return exitError
	}
	if _, err := fmt.Fprintln(stdout, base64.StdEncoding.EncodeToString(sealed)); err != nil {
		return exitError
	}
	return exitOK
}

// cmdWait keeps the pod alive for kubectl exec. As PID 1 it must handle SIGTERM
// itself, or pod deletion would wait out the grace period.
func cmdWait(args []string, stderr io.Writer) int {
	fs := flag.NewFlagSet("wait", flag.ContinueOnError)
	fs.SetOutput(stderr)
	seconds := fs.Int("seconds", 300, "exit after this many seconds")
	if fs.Parse(args) != nil || fs.NArg() != 0 || *seconds < 0 || *seconds > 3600 {
		fmt.Fprintln(stderr, "pullkey wait: bad arguments")
		return exitUsage
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(stop)
	select {
	case <-stop:
	case <-time.After(time.Duration(*seconds) * time.Second):
	}
	return exitOK
}
