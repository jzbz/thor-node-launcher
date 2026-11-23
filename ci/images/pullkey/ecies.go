package main

import (
	"crypto/aes"
	"crypto/cipher"
	"errors"
	"io"

	"github.com/decred/dcrd/dcrec/secp256k1/v4"
)

// ECIES as implemented by eciesgo (github.com/ecies/go/v2) and eciespy, with
// their defaults: secp256k1 ECDH, HKDF-SHA256 over the uncompressed ephemeral
// public key followed by the uncompressed shared point, AES-256-GCM with a
// 16-byte nonce and no associated data. Wire format:
//
//	ephemeral public key (65, uncompressed) || nonce (16) || tag (16) || ciphertext
const (
	eciesPubLen   = 65
	eciesNonceLen = 16
	eciesTagLen   = 16
	eciesOverhead = eciesPubLen + eciesNonceLen + eciesTagLen
)

var errDecrypt = errors.New("decryption failed")

// eciesKey derives the AES key from the ephemeral public key and the shared point
// scalar*point.
func eciesKey(ephemeral *secp256k1.PublicKey, scalar *secp256k1.ModNScalar, point *secp256k1.PublicKey) ([]byte, error) {
	var p, shared secp256k1.JacobianPoint
	point.AsJacobian(&p)
	// Not constant time, and on open the scalar is the node's key. Nothing can time it: the
	// pullkey pod lives for one open, has no network (pullkey-deny-all), and only the operator
	// can exec into it.
	secp256k1.ScalarMultNonConst(scalar, &p, &shared)
	// The point at infinity (Z = 0) becomes (0, 0) here. It needs a zero scalar,
	// as secp256k1 has prime order and ParsePubKey only accepts curve points.
	shared.ToAffine()
	if shared.X.IsZero() && shared.Y.IsZero() {
		return nil, errDecrypt
	}
	sharedPub := secp256k1.NewPublicKey(&shared.X, &shared.Y).SerializeUncompressed()
	defer wipe(sharedPub)
	shared.X.Zero()
	shared.Y.Zero()

	secret := make([]byte, 0, 2*eciesPubLen)
	secret = append(secret, ephemeral.SerializeUncompressed()...)
	secret = append(secret, sharedPub...)
	defer wipe(secret)
	return hkdfSHA256(secret, 32), nil
}

func eciesGCM(key []byte) (cipher.AEAD, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCMWithNonceSize(block, eciesNonceLen)
}

// eciesEncrypt seals msg to pub with a fresh ephemeral key read from rand.
func eciesEncrypt(pub *secp256k1.PublicKey, msg []byte, rand io.Reader) ([]byte, error) {
	ephemeral, err := secp256k1.GeneratePrivateKeyFromRand(rand)
	if err != nil {
		return nil, err
	}
	defer ephemeral.Zero()
	key, err := eciesKey(ephemeral.PubKey(), &ephemeral.Key, pub)
	if err != nil {
		return nil, err
	}
	defer wipe(key)
	gcm, err := eciesGCM(key)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, eciesNonceLen)
	if _, err := io.ReadFull(rand, nonce); err != nil {
		return nil, err
	}
	sealed := gcm.Seal(nil, nonce, msg, nil) // ciphertext || tag
	body, tag := sealed[:len(msg)], sealed[len(msg):]

	out := make([]byte, 0, eciesOverhead+len(msg))
	out = append(out, ephemeral.PubKey().SerializeUncompressed()...)
	out = append(out, nonce...)
	out = append(out, tag...)
	out = append(out, body...)
	return out, nil
}

// eciesDecrypt opens data sealed to priv. A ciphertext sealed to another key
// fails the GCM tag check and returns errDecrypt.
func eciesDecrypt(priv *secp256k1.PrivateKey, data []byte) ([]byte, error) {
	if len(data) < eciesOverhead || data[0] != 0x04 {
		return nil, errDecrypt
	}
	ephemeral, err := secp256k1.ParsePubKey(data[:eciesPubLen])
	if err != nil {
		return nil, errDecrypt
	}
	key, err := eciesKey(ephemeral, &priv.Key, ephemeral)
	if err != nil {
		return nil, err
	}
	defer wipe(key)
	gcm, err := eciesGCM(key)
	if err != nil {
		return nil, errDecrypt
	}
	nonce := data[eciesPubLen : eciesPubLen+eciesNonceLen]
	tag := data[eciesPubLen+eciesNonceLen : eciesOverhead]
	body := data[eciesOverhead:]
	sealed := make([]byte, 0, len(body)+eciesTagLen)
	sealed = append(sealed, body...)
	sealed = append(sealed, tag...)
	msg, err := gcm.Open(nil, nonce, sealed, nil)
	if err != nil {
		return nil, errDecrypt
	}
	return msg, nil
}
