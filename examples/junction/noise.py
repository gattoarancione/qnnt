"""Noise_XX_25519_ChaChaPoly_BLAKE2s, written apart from lib/proto/noise.zig from the spec
(noiseprotocol.org, revision 34), on the `cryptography` package. check.py's raw client
speaks to the junction with it, so the two implementations are checked against each other
as well as against the published vector below.

    python3 examples/junction/noise.py      # the vector
"""
import hashlib, hmac, struct

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.exceptions import InvalidTag

NAME = b"Noise_XX_25519_ChaChaPoly_BLAKE2s"
TAG = 16


def blake2s(data):
    return hashlib.blake2s(data).digest()


def hkdf(ck, ikm):
    temp = hmac.new(ck, ikm, hashlib.blake2s).digest()
    o1 = hmac.new(temp, b"\x01", hashlib.blake2s).digest()
    o2 = hmac.new(temp, o1 + b"\x02", hashlib.blake2s).digest()
    return o1, o2


def public_of(secret):
    return X25519PrivateKey.from_private_bytes(secret).public_key().public_bytes_raw()


def dh(secret, public):
    return X25519PrivateKey.from_private_bytes(secret).exchange(X25519PublicKey.from_public_bytes(public))


class Cipher:
    def __init__(self, key=None):
        self.k, self.n = key, 0

    def _nonce(self):
        return b"\x00" * 4 + struct.pack("<Q", self.n)

    def encrypt(self, ad, plain):
        if self.k is None:
            return plain
        c = ChaCha20Poly1305(self.k).encrypt(self._nonce(), plain, ad)
        self.n += 1
        return c

    def decrypt(self, ad, cipher):
        if self.k is None:
            return cipher
        try:
            p = ChaCha20Poly1305(self.k).decrypt(self._nonce(), cipher, ad)
        except InvalidTag:
            raise ValueError("a Noise message failed to authenticate")
        self.n += 1
        return p


class Initiator:
    """The XX initiator: write, read, write, then `send`/`recv` ciphers."""

    def __init__(self, prologue, static_secret, ephemeral_secret):
        self.h = NAME + b"\x00" * (32 - len(NAME)) if len(NAME) <= 32 else blake2s(NAME)
        self.ck = self.h
        self.cs = Cipher()
        self.mix_hash(prologue)
        self.s, self.e = static_secret, ephemeral_secret
        self.rs = self.re = None

    def mix_hash(self, data):
        self.h = blake2s(self.h + data)

    def mix_key(self, ikm):
        self.ck, k = hkdf(self.ck, ikm)
        self.cs = Cipher(k)

    def encrypt_and_hash(self, plain):
        c = self.cs.encrypt(self.h, plain)
        self.mix_hash(c)
        return c

    def decrypt_and_hash(self, cipher):
        p = self.cs.decrypt(self.h, cipher)
        self.mix_hash(cipher)
        return p

    def write1(self, payload=b""):           # -> e
        e_pub = public_of(self.e)
        self.mix_hash(e_pub)
        return e_pub + self.encrypt_and_hash(payload)

    def read2(self, msg):                    # <- e, ee, s, es
        self.re = msg[:32]
        self.mix_hash(self.re)
        self.mix_key(dh(self.e, self.re))
        self.rs = self.decrypt_and_hash(msg[32:80])
        self.mix_key(dh(self.e, self.rs))
        return self.decrypt_and_hash(msg[80:])

    def write3(self, payload):               # -> s, se
        out = self.encrypt_and_hash(public_of(self.s))
        self.mix_key(dh(self.s, self.re))
        out += self.encrypt_and_hash(payload)
        k1, k2 = hkdf(self.ck, b"")
        self.send, self.recv = Cipher(k1), Cipher(k2)
        return out


def _vector():
    # cacophony's published vector for this protocol, initiator side; the responder's
    # messages are checked by reading them.
    x = bytes.fromhex
    i = Initiator(x("4a6f686e2047616c74"),
                  x("e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1"),
                  x("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"))
    assert i.write1(x("4c756477696720766f6e204d69736573")) == x(
        "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79444c756477696720766f6e204d69736573")
    assert i.read2(x("95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f1448088437c365eb362a1c991b0557fe8a7fb187d99346765d93ec63db6c1b01504ebeec55a2298d2dbff80eff034d20595153f63a196a6cead1e11b2bb13e336fa13616dd3e8b0a070c882ed3f1a78c7c06c93")) == x("4d757272617920526f746862617264")
    assert i.rs == public_of(x("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893"))
    assert i.write3(x("462e20412e20486179656b")) == x(
        "46c3307de83b014258717d97781c1f50936d8b7d50c0722a1739654d10392d415b670c114f79b9a4f80541570f77ce88802efa4220cff733e7b5668ba38059ec904b4b8eef9448085faf51")
    assert i.h == x("6c4c56cf71612f72d05ceb96c0155e6f4ea54a26b504c93de632a2db4a49d200")
    assert i.recv.decrypt(b"", x("d5e83adfaac5dc324a68f1862df54549e56d209fba707205f328b2")) == x("4361726c204d656e676572")
    assert i.send.encrypt(b"", x("4a65616e2d426170746973746520536179")) == x(
        "d102c9029b1f55c788f561ba7737afbccef9c9f1bf2f238167fd40ba9c1c134867")
    assert i.recv.decrypt(b"", x("cb1ce80960382c6d5d5e740ffb724d1432f0310b200fb6f8424120f506092744baa415e155")) == x(
        "457567656e2042f6686d20766f6e2042617765726b")


check_vector = _vector

if __name__ == "__main__":
    _vector()
    print("Noise_XX_25519_ChaChaPoly_BLAKE2s: the published vector matches")
