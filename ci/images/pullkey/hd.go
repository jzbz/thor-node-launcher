package main

import (
	"crypto/hmac"
	"crypto/sha512"
	"encoding/binary"
	"errors"

	"github.com/decred/dcrd/dcrec/secp256k1/v4"
)

const hardened = 1 << 31

// thorPath is m/44'/931'/0'/0/0, the THORChain node key path (cosmos-sdk
// hd.CreateHDPath(931, 0, 0)). Its public key is the node's on-chain
// pub_key_set.secp256k1.
var thorPath = []uint32{44 | hardened, 931 | hardened, 0 | hardened, 0, 0}

var errMnemonic = errors.New("the mnemonic is not 12-24 lowercase ASCII words")

// normalizeMnemonic joins the words of m with single spaces. BIP-39 seeds use
// the NFKD form; for the English word list (ASCII) that is the text itself, so
// anything else is refused rather than normalized. The returned slice is new and
// owned by the caller, who should wipe it.
func normalizeMnemonic(m []byte) ([]byte, error) {
	out := make([]byte, 0, len(m))
	words, inWord := 0, false
	for _, c := range m {
		switch {
		case c >= 'a' && c <= 'z':
			if !inWord {
				if words > 0 {
					out = append(out, ' ')
				}
				words++
				inWord = true
			}
			out = append(out, c)
		case c == ' ' || c == '\t' || c == '\r' || c == '\n':
			inWord = false
		default:
			wipe(out)
			return nil, errMnemonic
		}
	}
	if words < 12 || words > 24 || words%3 != 0 {
		wipe(out)
		return nil, errMnemonic
	}
	return out, nil
}

// seedFromMnemonic is the BIP-39 seed with an empty passphrase, as cosmos-sdk
// and thornode derive it.
func seedFromMnemonic(mnemonic []byte) []byte {
	return pbkdf2SHA512(mnemonic, []byte("mnemonic"), 2048)
}

var errDerive = errors.New("key derivation failed")

// derivePrivateKey follows BIP-32 private-parent-to-private-child derivation
// along path. It fails, rather than skipping to the next index, on the
// negligible-probability invalid keys, as cosmos-sdk does.
func derivePrivateKey(seed []byte, path []uint32) (*secp256k1.PrivateKey, error) {
	mac := hmac.New(sha512.New, []byte("Bitcoin seed"))
	mac.Write(seed)
	i := mac.Sum(nil)
	defer wipe(i)

	var key secp256k1.ModNScalar
	defer key.Zero()
	if overflow := key.SetByteSlice(i[:32]); overflow || key.IsZero() {
		return nil, errDerive
	}
	chain := make([]byte, 32)
	defer wipe(chain)
	copy(chain, i[32:])

	data := make([]byte, 37)
	defer wipe(data)
	for _, index := range path {
		if index >= hardened {
			data[0] = 0
			var k [32]byte
			key.PutBytes(&k)
			copy(data[1:33], k[:])
			wipe(k[:])
		} else {
			priv := secp256k1.NewPrivateKey(&key)
			copy(data[0:33], priv.PubKey().SerializeCompressed())
		}
		binary.BigEndian.PutUint32(data[33:], index)

		mac = hmac.New(sha512.New, chain)
		mac.Write(data)
		wipe(i)
		i = mac.Sum(i[:0])

		var tweak secp256k1.ModNScalar
		overflow := tweak.SetByteSlice(i[:32])
		key.Add(&tweak)
		tweak.Zero()
		if overflow || key.IsZero() {
			return nil, errDerive
		}
		copy(chain, i[32:])
	}
	return secp256k1.NewPrivateKey(&key), nil
}

// nodeKey derives the node's secp256k1 key from its mnemonic.
func nodeKey(mnemonic []byte) (*secp256k1.PrivateKey, error) {
	norm, err := normalizeMnemonic(mnemonic)
	if err != nil {
		return nil, err
	}
	defer wipe(norm)
	seed := seedFromMnemonic(norm)
	defer wipe(seed)
	return derivePrivateKey(seed, thorPath)
}
