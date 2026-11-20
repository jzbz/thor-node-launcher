package main

import (
	"bytes"
	"errors"
	"strings"

	"github.com/decred/dcrd/dcrec/secp256k1/v4"
)

// BIP-173 bech32, enough to read and print a node's pub_key_set.secp256k1
// (thorpub1addwnpep...): the amino prefix eb5ae987 21 followed by the 33-byte
// compressed key.
const bech32Charset = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"

var aminoSecp256k1Prefix = []byte{0xeb, 0x5a, 0xe9, 0x87, 0x21}

var errBech32 = errors.New("invalid bech32 public key")

func bech32Polymod(values []byte) uint32 {
	gen := [5]uint32{0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3}
	chk := uint32(1)
	for _, v := range values {
		top := chk >> 25
		chk = (chk&0x1ffffff)<<5 ^ uint32(v)
		for i := 0; i < 5; i++ {
			if (top>>uint(i))&1 == 1 {
				chk ^= gen[i]
			}
		}
	}
	return chk
}

func bech32HRPExpand(hrp string) []byte {
	out := make([]byte, 0, 2*len(hrp)+1)
	for i := 0; i < len(hrp); i++ {
		out = append(out, hrp[i]>>5)
	}
	out = append(out, 0)
	for i := 0; i < len(hrp); i++ {
		out = append(out, hrp[i]&31)
	}
	return out
}

// convertBits regroups bits; with pad false it rejects non-zero padding.
func convertBits(data []byte, from, to uint, pad bool) ([]byte, error) {
	acc, bits := uint32(0), uint(0)
	maxv := uint32(1)<<to - 1
	out := make([]byte, 0, len(data)*int(from)/int(to)+1)
	for _, v := range data {
		if uint32(v)>>from != 0 {
			return nil, errBech32
		}
		acc = acc<<from | uint32(v)
		bits += from
		for bits >= to {
			bits -= to
			out = append(out, byte(acc>>bits&maxv))
		}
	}
	if pad {
		if bits > 0 {
			out = append(out, byte(acc<<(to-bits)&maxv))
		}
	} else if bits >= from || acc<<(to-bits)&maxv != 0 {
		return nil, errBech32
	}
	return out, nil
}

func bech32Decode(s string) (string, []byte, error) {
	if len(s) > 1023 || strings.ToLower(s) != s {
		return "", nil, errBech32
	}
	pos := strings.LastIndexByte(s, '1')
	if pos < 1 || pos+7 > len(s) {
		return "", nil, errBech32
	}
	hrp := s[:pos]
	for i := 0; i < len(hrp); i++ {
		if hrp[i] < 33 || hrp[i] > 126 {
			return "", nil, errBech32
		}
	}
	data := make([]byte, 0, len(s)-pos-1)
	for i := pos + 1; i < len(s); i++ {
		d := strings.IndexByte(bech32Charset, s[i])
		if d < 0 {
			return "", nil, errBech32
		}
		data = append(data, byte(d))
	}
	if bech32Polymod(append(bech32HRPExpand(hrp), data...)) != 1 {
		return "", nil, errBech32
	}
	payload, err := convertBits(data[:len(data)-6], 5, 8, false)
	if err != nil {
		return "", nil, err
	}
	return hrp, payload, nil
}

func bech32Encode(hrp string, payload []byte) string {
	data, _ := convertBits(payload, 8, 5, true)
	values := append(bech32HRPExpand(hrp), data...)
	mod := bech32Polymod(append(values, 0, 0, 0, 0, 0, 0)) ^ 1
	var b strings.Builder
	b.WriteString(hrp)
	b.WriteByte('1')
	for _, d := range data {
		b.WriteByte(bech32Charset[d])
	}
	for i := 0; i < 6; i++ {
		b.WriteByte(bech32Charset[(mod>>uint(5*(5-i)))&31])
	}
	return b.String()
}

// parseNodePubKey reads a bech32 node public key such as thorpub1addwnpep....
func parseNodePubKey(s string) (string, *secp256k1.PublicKey, error) {
	hrp, payload, err := bech32Decode(s)
	if err != nil {
		return "", nil, err
	}
	if !strings.HasSuffix(hrp, "pub") || len(payload) != len(aminoSecp256k1Prefix)+33 ||
		!bytes.HasPrefix(payload, aminoSecp256k1Prefix) {
		return "", nil, errBech32
	}
	pub, err := secp256k1.ParsePubKey(payload[len(aminoSecp256k1Prefix):])
	if err != nil {
		return "", nil, errBech32
	}
	return hrp, pub, nil
}

func formatNodePubKey(hrp string, pub *secp256k1.PublicKey) string {
	return bech32Encode(hrp, append(append([]byte{}, aminoSecp256k1Prefix...), pub.SerializeCompressed()...))
}
