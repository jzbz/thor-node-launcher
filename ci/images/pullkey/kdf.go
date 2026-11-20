package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/binary"
	"hash"
)

// hkdfSHA256 is HKDF (RFC 5869) with SHA-256, an empty salt and empty info, as
// used by eciesgo/eciespy. length must be at most 255*32.
func hkdfSHA256(secret []byte, length int) []byte {
	// Extract: an empty salt is HashLen zero bytes.
	extract := hmac.New(sha256.New, make([]byte, sha256.Size))
	extract.Write(secret)
	prk := extract.Sum(nil)
	defer wipe(prk)

	out := make([]byte, 0, length+sha256.Size)
	expand := hmac.New(sha256.New, prk)
	var block []byte
	for counter := byte(1); len(out) < length; counter++ {
		expand.Reset()
		expand.Write(block)
		expand.Write([]byte{counter})
		block = expand.Sum(block[:0])
		out = append(out, block...)
	}
	wipe(block)
	wipe(out[length:cap(out)])
	return out[:length]
}

// pbkdf2SHA512 is PBKDF2 (RFC 8018) with HMAC-SHA512, for one 64-byte block:
// enough for the BIP-39 seed.
func pbkdf2SHA512(password, salt []byte, iterations int) []byte {
	prf := hmac.New(sha512.New, password)
	return pbkdf2Block(prf, salt, iterations, 1)
}

func pbkdf2Block(prf hash.Hash, salt []byte, iterations int, index uint32) []byte {
	var be [4]byte
	binary.BigEndian.PutUint32(be[:], index)
	prf.Reset()
	prf.Write(salt)
	prf.Write(be[:])
	u := prf.Sum(nil)
	t := make([]byte, len(u))
	copy(t, u)
	for i := 1; i < iterations; i++ {
		prf.Reset()
		prf.Write(u)
		u = prf.Sum(u[:0])
		for j := range t {
			t[j] ^= u[j]
		}
	}
	wipe(u)
	return t
}

// wipe zeroes b. Go can copy secrets during garbage collection, so this only
// shortens how long they stay in memory; the pod is short-lived anyway.
func wipe(b []byte) {
	for i := range b {
		b[i] = 0
	}
}
