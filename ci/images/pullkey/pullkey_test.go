package main

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/decred/dcrd/dcrec/secp256k1/v4"
)

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// RFC 5869 test case 3: empty salt and info, as ECIES uses it.
func TestHKDFRFC5869Case3(t *testing.T) {
	ikm := bytes.Repeat([]byte{0x0b}, 22)
	want := "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8"
	if got := hex.EncodeToString(hkdfSHA256(ikm, 42)); got != want {
		t.Fatalf("got %s", got)
	}
}

// BIP-39 reference vector (Trezor), whose passphrase is "TREZOR".
func TestBIP39SeedVector(t *testing.T) {
	m := []byte("abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
	want := "c55257c360c07c72029aebc1b53c05ed0362ada38ead3e3e9efa3708e53495531f09a6987599d18264c1e1c92f2cf141630c7a3c4ab7c81b2f001698e7463b04"
	if got := hex.EncodeToString(pbkdf2SHA512(m, []byte("mnemonicTREZOR"), 2048)); got != want {
		t.Fatalf("got %s", got)
	}
}

// BIP-32 test vector 1, chain m/0'/1/2'/2/1000000000 (checked against cosmos-sdk).
func TestBIP32Vector1(t *testing.T) {
	seed := mustHex(t, "000102030405060708090a0b0c0d0e0f")
	path := []uint32{0 | hardened, 1, 2 | hardened, 2, 1000000000}
	key, err := derivePrivateKey(seed, path)
	if err != nil {
		t.Fatal(err)
	}
	if got := hex.EncodeToString(key.Serialize()); got != "471b76e389e528d6de6d816857e012c5455051cad6660850e58372a6c3e6e7c8" {
		t.Fatalf("got %s", got)
	}
}

// Generated with cosmos-sdk hd.Secp256k1 on m/44'/931'/0'/0/0 and legacybech32
// (thornode's own derivation and pub_key_set encoding).
var nodeKATs = []struct{ mnemonic, priv, pub, bech string }{
	{
		"dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog dog fossil",
		"b7e03eae2d19ae7250958295e69b11c5e56c5864ea9a1581a50683664ca6dde3",
		"0261780144d664451206d82a891e67d8b82273f62baf5996ba9328e5302e6cd44e",
		"thorpub1addwnpepqfshsq2y6ejy2ysxmq4gj8n8mzuzyulk9wh4n946jv5w2vpwdn2yuk3j50n",
	},
	{
		"tornado blouse clever shuffle settle acoustic sugar debris wrist float beach three",
		"b4a38c28af38ded43027524d92d73849b92c8ac99595253dbae3797533dd128c",
		"0347b8ebb3edfb59aa41c30da10567ebbcf80efe788d1a80171b238dff98491ab2",
		"thorpub1addwnpepqdrm36anaha4n2jpcvx6zpt8aw70srh70zx34qqhrv3cmlucfydty5vmthn",
	},
	{
		"banana nurse cannon flock unfair unlock bacon leaf claim theory history lunar oval kiss blast disease balance tonight phrase flock stove submit return address",
		"da019cf183ba3079fbc2b91bd1bb4784a728f268520ce9ef241f60257c409a63",
		"026ace53f33663fe87b9f3e3b9fc11453511fc71d2d2241500e3139b9edc08d810",
		"thorpub1addwnpepqf4vu5lnxe3lapae703mnlq3g563rlr36tfzg9gquvfeh8kuprvpqkuusxn",
	},
	{
		"badge return cute fever special local auction slam modify shock finger spell estate version relief",
		"b22c9c59bee058c0f04060e03d900df67597a437a8f9ef8c04e361c63f05317a",
		"03d0dd192c31b1aa87dbcd52563dbf36c26ccb8592be339c5e1665dce42880d15d",
		"thorpub1addwnpepq0gd6xfvxxc64p7me4f9v0dlxmpxeju9j2lr88z7zejaeepgsrg468rtpvn",
	},
}

func TestNodeKeyMatchesCosmosSDK(t *testing.T) {
	for _, kat := range nodeKATs {
		// Extra whitespace and a trailing newline must not change the key.
		key, err := nodeKey([]byte("  " + strings.ReplaceAll(kat.mnemonic, " ", " \t ") + "\r\n"))
		if err != nil {
			t.Fatal(err)
		}
		if got := hex.EncodeToString(key.Serialize()); got != kat.priv {
			t.Errorf("private key: got %s, want %s", got, kat.priv)
		}
		if got := hex.EncodeToString(key.PubKey().SerializeCompressed()); got != kat.pub {
			t.Errorf("public key: got %s, want %s", got, kat.pub)
		}
		if got := formatNodePubKey("thorpub", key.PubKey()); got != kat.bech {
			t.Errorf("bech32: got %s, want %s", got, kat.bech)
		}
		hrp, pub, err := parseNodePubKey(kat.bech)
		if err != nil || hrp != "thorpub" || !pub.IsEqual(key.PubKey()) {
			t.Errorf("parse %s: %v", kat.bech, err)
		}
	}
}

func TestMnemonicRejected(t *testing.T) {
	for _, m := range []string{
		"",
		"dog dog dog",
		"Dog dog dog dog dog dog dog dog dog dog dog dog",
		"dog dog dog dog dog dog dog dog dog dog dog dog dog",
		"dog dog dog dog dog dog dog dog dog dog dog d0g",
		"dog dog dog dog dog dog dog dog dog dog dog dög",
		strings.Repeat("dog ", 27),
	} {
		if _, err := nodeKey([]byte(m)); err == nil {
			t.Errorf("accepted %q", m)
		}
	}
}

// A ciphertext made by github.com/ecies/go/v2 v2.0.11 for the first KAT key.
const eciesgoVector = "04487970950d8599c8de9a44db0dad0474d76a76b7c6b4c5995678c876b4317cd4fb211317db3632c541c4e4c7f7af1620e843b46aa8de9d7c353cfa84f55b38bc68692c96a73f9aefef5077044b11056bf0f69b462949e7f301f345dd8e10f85cb90915b17f7217647c8b9717250617578646c5246b3698c1f5a7aa60fa0c4427d9afe125e43d8428b9d04edb5cfb957be3a646949e96e6fcb97f6e87482c16d9a1a1104591792efa110a89124015826421656adc4172945a2b33b243bd4a3294f11bac"

func TestDecryptsEciesgo(t *testing.T) {
	key := secp256k1.PrivKeyFromBytes(mustHex(t, nodeKATs[0].priv))
	msg, err := eciesDecrypt(key, mustHex(t, eciesgoVector))
	if err != nil {
		t.Fatal(err)
	}
	want := `{"v":1,"registry":"registry.gitlab.com","username":"pull-test","token":"gldt-AAAAAAAAAAAAAAAAAAAA"}`
	if string(msg) != want {
		t.Fatalf("got %s", msg)
	}
}

func TestECIESRoundTripAndTamper(t *testing.T) {
	key := secp256k1.PrivKeyFromBytes(mustHex(t, nodeKATs[1].priv))
	other := secp256k1.PrivKeyFromBytes(mustHex(t, nodeKATs[2].priv))
	msg := []byte("a registry token")
	ct, err := eciesEncrypt(key.PubKey(), msg, rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	if len(ct) != eciesOverhead+len(msg) || ct[0] != 0x04 {
		t.Fatalf("unexpected layout, %d bytes", len(ct))
	}
	got, err := eciesDecrypt(key, ct)
	if err != nil || !bytes.Equal(got, msg) {
		t.Fatalf("round trip: %v", err)
	}
	if _, err := eciesDecrypt(other, ct); err == nil {
		t.Fatal("another key opened it")
	}
	for i := range ct {
		bad := append([]byte{}, ct...)
		bad[i] ^= 0x01
		if _, err := eciesDecrypt(key, bad); err == nil {
			t.Fatalf("accepted a flip at byte %d", i)
		}
	}
	for _, n := range []int{0, 1, eciesOverhead - 1} {
		if _, err := eciesDecrypt(key, ct[:n]); err == nil {
			t.Fatalf("accepted %d bytes", n)
		}
	}
}

func TestBech32(t *testing.T) {
	for _, s := range []string{"a12uel5l", "abcdef1qpzry9x8gf2tvdw0s3jn54khce6mua7lmqqqxw",
		"split1checkupstagehandshakeupstreamerranterredcaperred2y9e3w", "?1ezyfcl"} {
		hrp, data, err := bech32Decode(s)
		if err != nil {
			t.Errorf("%s: %v", s, err)
			continue
		}
		if got := bech32Encode(hrp, data); got != s {
			t.Errorf("re-encode %s: got %s", s, got)
		}
	}
	for _, s := range []string{"A12UEL5L", "pzry9x0s0muk", "1pzry9x0s0muk", "x1b4n0q5v", "li1dgmt3", "a12uel5m", "abc1rzg"} {
		if _, _, err := bech32Decode(s); err == nil {
			t.Errorf("accepted %s", s)
		}
	}
	bad := []string{
		"thorpub1addwnpepqfshsq2y6ejy2ysxmq4gj8n8mzuzyulk9wh4n946jv5w2vpwdn2yuk3j50x", // checksum
		"thor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7",                                 // an address
	}
	for _, s := range bad {
		if _, _, err := parseNodePubKey(s); err == nil {
			t.Errorf("parsed %s", s)
		}
	}
}

func sealFor(t *testing.T, bech, payload string) string {
	t.Helper()
	var out, errOut bytes.Buffer
	if code := run([]string{"seal", "--pubkey", bech}, strings.NewReader(payload), &out, &errOut); code != exitOK {
		t.Fatalf("seal exit %d: %s", code, errOut.String())
	}
	return out.String()
}

const testPayload = `{"v":1,"registry":"registry.gitlab.com/thorchain/thornode-release-pull","username":"pull-thor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7","token":"gldt-Z9yQx_rT3-abcdefABCDEF","node":"thor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7","release":"3.22.0","expires":"2036-12-24"}` // gitleaks:allow (test fixture)

func TestOpenPicksOwnTokenAmongOthers(t *testing.T) {
	stdin := nodeKATs[0].mnemonic + "\n" +
		sealFor(t, nodeKATs[1].bech, strings.Replace(testPayload, "Z9yQx", "other", 1)) +
		"\n# a comment\nnot base64 !!\n" +
		sealFor(t, nodeKATs[0].bech, testPayload) +
		sealFor(t, nodeKATs[2].bech, strings.Replace(testPayload, "Z9yQx", "third", 1))
	var out, errOut bytes.Buffer
	if code := run([]string{"open"}, strings.NewReader(stdin), &out, &errOut); code != exitOK {
		t.Fatalf("open exit %d: %s", code, errOut.String())
	}
	var secret struct {
		Kind, Type string
		Metadata   struct {
			Name        string
			Annotations map[string]string
		}
		Data map[string][]byte
	}
	if err := json.Unmarshal(out.Bytes(), &secret); err != nil {
		t.Fatal(err)
	}
	if secret.Kind != "Secret" || secret.Type != "kubernetes.io/dockerconfigjson" || secret.Metadata.Name != "thornode-private-pull" ||
		secret.Metadata.Annotations["node-launcher.thorchain.org/pull-token-release"] != "3.22.0" {
		t.Fatalf("unexpected Secret: %s", out.String())
	}
	var config struct {
		Auths map[string]struct{ Username, Password, Auth string }
	}
	if err := json.Unmarshal(secret.Data[".dockerconfigjson"], &config); err != nil {
		t.Fatal(err)
	}
	auth := config.Auths["registry.gitlab.com/thorchain/thornode-release-pull"]
	wantAuth := base64.StdEncoding.EncodeToString([]byte(auth.Username + ":gldt-Z9yQx_rT3-abcdefABCDEF"))  // gitleaks:allow (test fixture)
	if len(config.Auths) != 1 || auth.Password != "gldt-Z9yQx_rT3-abcdefABCDEF" || auth.Auth != wantAuth { // gitleaks:allow (test fixture)
		t.Fatalf("unexpected docker config: %+v", config)
	}
	assertNoMnemonic(t, nodeKATs[0].mnemonic, out.String(), errOut.String())
	// The lines it skipped are reported only when it finds no token.
	if errOut.Len() != 0 {
		t.Fatalf("stderr: %s", errOut.String())
	}
}

// The largest token seal takes seals to a line of exactly maxSealedLine characters, and open
// still reaches it. scripts/check-pullkey-image.sh holds the same bounds as literals: they must
// be the ones derived here.
func TestSealedLineBounds(t *testing.T) {
	minLine := base64.StdEncoding.EncodedLen(eciesOverhead + 1)
	if base64.StdEncoding.EncodedLen(maxSealInput+eciesOverhead) != maxSealedLine {
		t.Fatalf("maxSealedLine %d is not the base64 length of the largest sealed token", maxSealedLine)
	}
	// In the repository (not in the image build, which only has this directory).
	script, err := os.ReadFile("../../../scripts/check-pullkey-image.sh")
	switch {
	case err == nil:
		bounds := fmt.Sprintf("${#LINE} < %d || ${#LINE} > %d", minLine, maxSealedLine)
		if !strings.Contains(string(script), bounds) {
			t.Fatalf("check-pullkey-image.sh does not check the .enc length as %q", bounds)
		}
	case !errors.Is(err, fs.ErrNotExist):
		t.Fatal(err)
	}
	now = func() time.Time { return time.Date(2026, 11, 20, 0, 0, 0, 0, time.UTC) }
	t.Cleanup(func() { now = time.Now })
	// The registry's suffix is the one field without a length cap: pad it until the canonical
	// token seal encrypts is maxSealInput bytes.
	tok := token{V: 1, Registry: "registry.gitlab.com/thorchain/thornode-release-pull-", Username: "pull-node",
		Token: "not-a-real-token", Release: "3.22.0", Expires: "2036-12-24"}
	base, err := json.Marshal(tok)
	if err != nil {
		t.Fatal(err)
	}
	tok.Registry += strings.Repeat("a", maxSealInput-len(base))
	payload, err := json.Marshal(tok)
	if err != nil || len(payload) != maxSealInput {
		t.Fatalf("payload of %d bytes, want %d (%v)", len(payload), maxSealInput, err)
	}
	line := sealFor(t, nodeKATs[0].bech, string(payload))
	if n := len(strings.TrimSuffix(line, "\n")); n != maxSealedLine {
		t.Fatalf("the largest token seals to %d characters, want %d", n, maxSealedLine)
	}
	var out, errOut bytes.Buffer
	if code := run([]string{"open"}, strings.NewReader(nodeKATs[0].mnemonic+"\n"+line), &out, &errOut); code != exitOK ||
		!strings.Contains(out.String(), "dockerconfigjson") || bytes.Count(out.Bytes(), []byte("\n")) != 1 {
		t.Fatalf("open of the largest token: exit %d, stdout of %d bytes, stderr %q", code, out.Len(), errOut.String())
	}
}

// A line longer than any sealed token (a mistake in the repository) is skipped, and hides no
// token around it.
func TestOpenLongLineHidesNoToken(t *testing.T) {
	long := strings.Repeat("A", maxSealedLine+4) + "\n"
	var out, errOut bytes.Buffer
	if code := run([]string{"open"}, strings.NewReader(nodeKATs[0].mnemonic+"\n"+long), &out, &errOut); code != exitNoToken ||
		!strings.Contains(errOut.String(), "skipped 1 lines that are not base64 sealed tokens") {
		t.Fatalf("a long line alone: exit %d, stderr %q", code, errOut.String())
	}
	out.Reset()
	stdin := nodeKATs[0].mnemonic + "\n" + sealFor(t, nodeKATs[0].bech, testPayload) + long +
		sealFor(t, nodeKATs[0].bech, strings.Replace(testPayload, "Z9yQx", "later", 1))
	if code := run([]string{"open", "--all"}, strings.NewReader(stdin), &out, &errOut); code != exitOK || bytes.Count(out.Bytes(), []byte("\n")) != 2 {
		t.Fatalf("--all: exit %d, %d Secrets, stderr %q", code, bytes.Count(out.Bytes(), []byte("\n")), errOut.String())
	}
	out.Reset()
	stdin = nodeKATs[0].mnemonic + "\n" + long + sealFor(t, nodeKATs[0].bech, testPayload)
	if code := run([]string{"open"}, strings.NewReader(stdin), &out, &errOut); code != exitOK || out.Len() == 0 {
		t.Fatalf("a token after a long line: exit %d", code)
	}
}

func TestOpenNoTokenForThisNode(t *testing.T) {
	stdin := nodeKATs[3].mnemonic + "\n" + sealFor(t, nodeKATs[0].bech, testPayload) + "not base64 !!\n"
	var out, errOut bytes.Buffer
	if code := run([]string{"open"}, strings.NewReader(stdin), &out, &errOut); code != exitNoToken {
		t.Fatalf("exit %d", code)
	}
	if out.Len() != 0 || !strings.Contains(errOut.String(), nodeKATs[3].bech) ||
		!strings.Contains(errOut.String(), "skipped 1 lines that are not base64 sealed tokens") {
		t.Fatalf("stdout %q stderr %q", out.String(), errOut.String())
	}
	assertNoMnemonic(t, nodeKATs[3].mnemonic, out.String(), errOut.String())

	// Only the mnemonic, no tokens at all.
	out.Reset()
	errOut.Reset()
	if code := run([]string{"open"}, strings.NewReader(nodeKATs[3].mnemonic+"\n"), &out, &errOut); code != exitNoToken {
		t.Fatalf("exit %d", code)
	}
}

func TestOpenRefusesBadTokens(t *testing.T) {
	for name, payload := range map[string]string{
		"other registry": strings.Replace(testPayload, "registry.gitlab.com/thorchain/thornode-release-pull", "registry.gitlab.com", 1),
		"other project":  strings.Replace(testPayload, "thornode-release-pull", "thornode", 1),
		"bad expiry":     strings.Replace(testPayload, "2036-12-24", "2036-13-24", 1),
		"unknown field":  strings.Replace(testPayload, `"v":1`, `"v":1,"x":"y"`, 1),
		"bad token":      strings.Replace(testPayload, "gldt-Z9yQx", `gldt-"},{"`, 1), // gitleaks:allow (test fixture)
		"version":        strings.Replace(testPayload, `"v":1`, `"v":2`, 1),
	} {
		// seal refuses these too, so seal them by hand.
		ct, err := eciesEncrypt(secp256k1.PrivKeyFromBytes(mustHex(t, nodeKATs[0].priv)).PubKey(), []byte(payload), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		stdin := nodeKATs[0].mnemonic + "\n" + base64.StdEncoding.EncodeToString(ct) + "\n"
		var out, errOut bytes.Buffer
		if code := run([]string{"open"}, strings.NewReader(stdin), &out, &errOut); code != exitNoToken || out.Len() != 0 ||
			!strings.Contains(errOut.String(), "skipped 1 malformed tokens sealed to this node") {
			t.Errorf("%s: exit %d, stdout %q, stderr %q", name, code, out.String(), errOut.String())
		}
		// A bad line sealed to this node does not hide a good one after it.
		stdin += sealFor(t, nodeKATs[0].bech, testPayload)
		out.Reset()
		if code := run([]string{"open"}, strings.NewReader(stdin), &out, &errOut); code != exitOK || out.Len() == 0 {
			t.Errorf("%s, then a good token: exit %d", name, code)
		}
		var sealOut, sealErr bytes.Buffer
		if code := run([]string{"seal", "--pubkey", nodeKATs[0].bech}, strings.NewReader(payload), &sealOut, &sealErr); code != exitUsage {
			t.Errorf("%s: seal exit %d", name, code)
		}
	}
}

func TestOpenInputErrors(t *testing.T) {
	for name, c := range map[string]struct {
		args  []string
		stdin string
	}{
		"no newline":      {nil, nodeKATs[0].mnemonic},
		"bad mnemonic":    {nil, "not a mnemonic\n"},
		"bad name":        {[]string{"--name", "Bad_Name"}, nodeKATs[0].mnemonic + "\n"},
		"positional arg":  {[]string{nodeKATs[0].mnemonic}, ""},
		"too much input":  {nil, nodeKATs[0].mnemonic + "\n" + strings.Repeat("A", maxOpenInput)},
		"unknown command": {nil, ""},
	} {
		args := append([]string{"open"}, c.args...)
		if name == "unknown command" {
			args = []string{"show"}
		}
		var out, errOut bytes.Buffer
		if code := run(args, strings.NewReader(c.stdin), &out, &errOut); code != exitUsage || out.Len() != 0 {
			t.Errorf("%s: exit %d, stdout %q", name, code, out.String())
		}
		assertNoMnemonic(t, nodeKATs[0].mnemonic, out.String(), errOut.String())
	}
}

// assertNoMnemonic checks that no word sequence of the mnemonic leaks.
func assertNoMnemonic(t *testing.T, mnemonic string, outputs ...string) {
	t.Helper()
	words := strings.Fields(mnemonic)
	probe := strings.Join(words[len(words)-3:], " ")
	for _, o := range outputs {
		if strings.Contains(o, probe) || strings.Contains(o, words[len(words)-1]+" ") {
			t.Fatalf("output contains the mnemonic: %q", o)
		}
	}
}

func TestSealRejectsBadPubkey(t *testing.T) {
	for _, pk := range []string{"", "thor1zf3gsk7edzwl9syyefvfhle37cjtql35nd8hd7", nodeKATs[0].pub} {
		var out, errOut bytes.Buffer
		if code := run([]string{"seal", "--pubkey", pk}, strings.NewReader(testPayload), &out, &errOut); code != exitUsage || out.Len() != 0 {
			t.Errorf("%q: exit %d", pk, code)
		}
	}
}

func withNow(t *testing.T, day string) {
	t.Helper()
	at, err := time.Parse(time.DateOnly, day)
	if err != nil {
		t.Fatal(err)
	}
	now = func() time.Time { return at.Add(12 * time.Hour) }
	t.Cleanup(func() { now = time.Now })
}

func TestOpenSkipsExpiredAndOtherReleases(t *testing.T) {
	sealed := sealFor(t, nodeKATs[0].bech, testPayload) // release 3.22.0, expires 2036-12-24
	for name, c := range map[string]struct {
		day, release string
		want         int
	}{
		"live":            {"2036-12-23", "3.22.0", exitOK},
		"live, any":       {"2036-12-23", "", exitOK},
		"expiry day":      {"2036-12-24", "3.22.0", exitNoToken},
		"after expiry":    {"2037-01-02", "", exitNoToken},
		"another release": {"2036-12-01", "3.22.0-rc1", exitNoToken},
	} {
		withNow(t, c.day)
		args := []string{"open"}
		if c.release != "" {
			args = append(args, "--release", c.release)
		}
		var out, errOut bytes.Buffer
		code := run(args, strings.NewReader(nodeKATs[0].mnemonic+"\n"+sealed), &out, &errOut)
		if code != c.want || (code != exitOK && out.Len() != 0) {
			t.Errorf("%s: exit %d, stdout %d bytes, stderr %q", name, code, out.Len(), errOut.String())
		}
		if code == exitNoToken && !strings.Contains(errOut.String(), "expired or for another release") {
			t.Errorf("%s: stderr %q", name, errOut.String())
		}
	}
}

func TestWait(t *testing.T) {
	var errOut bytes.Buffer
	start := time.Now()
	if code := run([]string{"wait", "--seconds", "0"}, nil, nil, &errOut); code != exitOK || time.Since(start) > 5*time.Second {
		t.Fatalf("exit %d", code)
	}
	for _, args := range [][]string{{"wait", "--seconds", "-1"}, {"wait", "--seconds", "99999"}, {"wait", "x"}} {
		if code := run(args, nil, nil, &errOut); code != exitUsage {
			t.Errorf("%v: exit %d", args, code)
		}
	}
}

func TestSealRefusesAnotherNetsKey(t *testing.T) {
	var out, errOut bytes.Buffer
	stagenet := formatNodePubKey("sthorpub", secp256k1.PrivKeyFromBytes(mustHex(t, nodeKATs[0].priv)).PubKey())
	if code := run([]string{"seal", "--pubkey", stagenet}, strings.NewReader(testPayload), &out, &errOut); code != exitUsage || out.Len() != 0 {
		t.Fatalf("mainnet seal of a stagenet key: exit %d", code)
	}
	out.Reset()
	if code := run([]string{"seal", "--hrp", "sthorpub", "--pubkey", stagenet}, strings.NewReader(testPayload), &out, &errOut); code != exitOK {
		t.Fatalf("stagenet seal: exit %d: %s", code, errOut.String())
	}
}

func TestReadAllLimit(t *testing.T) {
	for _, c := range []struct {
		n  int
		ok bool
	}{{0, true}, {10, true}, {16, true}, {17, false}} {
		b, err := readAll(strings.NewReader(strings.Repeat("x", c.n)), 16)
		if (err == nil) != c.ok || (c.ok && len(b) != c.n) {
			t.Errorf("%d bytes: len %d, err %v", c.n, len(b), err)
		}
	}
}

func TestTokenRefusesTrailingData(t *testing.T) {
	for _, tail := range []string{"]garbage", "}", "{}", "x"} {
		if _, err := decodeToken([]byte(testPayload + tail)); err == nil {
			t.Errorf("accepted a token followed by %q", tail)
		}
	}
	if _, err := decodeToken([]byte(testPayload + " \n")); err != nil {
		t.Errorf("refused a token followed by whitespace: %v", err)
	}
}

func TestOpenAllPrintsEveryCandidate(t *testing.T) {
	stdin := nodeKATs[0].mnemonic + "\n" +
		sealFor(t, nodeKATs[0].bech, strings.Replace(testPayload, "Z9yQx", "first", 1)) + // gitleaks:allow (test fixture)
		sealFor(t, nodeKATs[1].bech, testPayload) +
		sealFor(t, nodeKATs[0].bech, strings.Replace(testPayload, "Z9yQx", "secnd", 1)) // gitleaks:allow (test fixture)
	var out, errOut bytes.Buffer
	if code := run([]string{"open", "--all"}, strings.NewReader(stdin), &out, &errOut); code != exitOK {
		t.Fatalf("exit %d: %s", code, errOut.String())
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("%d Secrets, want 2", len(lines))
	}
	for i, want := range []string{"gldt-first_rT3", "gldt-secnd_rT3"} { // gitleaks:allow (test fixture)
		var secret struct{ Data map[string][]byte }
		if err := json.Unmarshal([]byte(lines[i]), &secret); err != nil || !strings.Contains(string(secret.Data[".dockerconfigjson"]), want) {
			t.Errorf("Secret %d does not hold %s", i, want)
		}
	}
}
