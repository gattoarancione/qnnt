//! Noise_XX_25519_ChaChaPoly_BLAKE2s (noiseprotocol.org, revision 34), for the junction's
//! uplinks (proposals/junction.md, phase 2). Pure: no allocator, no I/O, no randomness of
//! its own -- the caller supplies the ephemeral key -- so the junction, `qnnt-uplink`, the
//! tests and later the MCU core all run the same code, and the published test vectors can
//! drive it with their fixed ephemerals.
//!
//!     XX:
//!       -> e
//!       <- e, ee, s, es
//!       -> s, se
//!
//! Each side proves its static key, and each learns the other's: the initiator after the
//! second message, the responder after the third. Statics travel encrypted, so a passive
//! observer learns neither. After the third message, `split` gives one CipherState per
//! direction for the transport.
//!
//! A failed read or write leaves the handshake unusable: abandon the connection.

const std = @import("std");
const X25519 = std.crypto.dh.X25519;
const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const Hash = std.crypto.hash.blake2.Blake2s256;
const Hmac = std.crypto.auth.hmac.Hmac(Hash);

pub const protocol_name = "Noise_XX_25519_ChaChaPoly_BLAKE2s";
pub const key_len = 32;
pub const hash_len = Hash.digest_length;
pub const tag_len = Aead.tag_length;
/// Noise's own limit on one message, handshake or transport.
pub const max_message = 65535;

pub const Error = error{
    /// A message failed authentication: tampered, out of step, or not for this key.
    Decrypt,
    /// A public key that is a low-order point, which would make a DH result predictable.
    WeakKey,
    /// The message, or the buffer given for it, is the wrong size.
    BadLength,
    /// A message out of turn, or after the handshake ended.
    OutOfOrder,
    /// 2^64 - 1 messages under one key; the connection must end.
    Exhausted,
};

pub const KeyPair = struct {
    secret: [key_len]u8,
    public: [key_len]u8,

    /// The pair for a 32-byte secret, clamped as X25519 does.
    pub fn fromSecret(secret: [key_len]u8) Error!KeyPair {
        return .{ .secret = secret, .public = X25519.recoverPublicKey(secret) catch return error.WeakKey };
    }
};

fn dh(secret: [key_len]u8, public: [key_len]u8) Error![key_len]u8 {
    return X25519.scalarmult(secret, public) catch error.WeakKey;
}

pub const CipherState = struct {
    k: [key_len]u8 = @splat(0),
    n: u64 = 0,
    has_key: bool = false,

    fn nonce(n: u64) [Aead.nonce_length]u8 {
        var b: [Aead.nonce_length]u8 = @splat(0);
        std.mem.writeInt(u64, b[4..12], n, .little);
        return b;
    }

    /// `plain` sealed into `out`, which needs `plain.len + tag_len` bytes (just `plain.len`
    /// before there is a key). `out` may be `plain` itself.
    pub fn encrypt(cs: *CipherState, ad: []const u8, plain: []const u8, out: []u8) Error![]u8 {
        if (!cs.has_key) {
            if (out.len < plain.len) return error.BadLength;
            std.mem.copyForwards(u8, out[0..plain.len], plain);
            return out[0..plain.len];
        }
        if (out.len < plain.len + tag_len) return error.BadLength;
        if (cs.n == std.math.maxInt(u64)) return error.Exhausted;
        var tag: [tag_len]u8 = undefined;
        Aead.encrypt(out[0..plain.len], &tag, plain, ad, nonce(cs.n), cs.k);
        out[plain.len..][0..tag_len].* = tag;
        cs.n += 1;
        return out[0 .. plain.len + tag_len];
    }

    /// `cipher` opened into `out`, which needs `cipher.len - tag_len` bytes.
    pub fn decrypt(cs: *CipherState, ad: []const u8, cipher: []const u8, out: []u8) Error![]u8 {
        if (!cs.has_key) {
            if (out.len < cipher.len) return error.BadLength;
            std.mem.copyForwards(u8, out[0..cipher.len], cipher);
            return out[0..cipher.len];
        }
        if (cipher.len < tag_len) return error.Decrypt;
        const n = cipher.len - tag_len;
        if (out.len < n) return error.BadLength;
        if (cs.n == std.math.maxInt(u64)) return error.Exhausted;
        Aead.decrypt(out[0..n], cipher[0..n], cipher[n..][0..tag_len].*, ad, nonce(cs.n), cs.k) catch return error.Decrypt;
        cs.n += 1;
        return out[0..n];
    }
};

const Symmetric = struct {
    ck: [hash_len]u8,
    h: [hash_len]u8,
    cs: CipherState = .{},

    fn init(prologue: []const u8) Symmetric {
        var h: [hash_len]u8 = @splat(0);
        if (protocol_name.len <= hash_len) {
            @memcpy(h[0..protocol_name.len], protocol_name);
        } else Hash.hash(protocol_name, &h, .{});
        var s: Symmetric = .{ .ck = h, .h = h };
        s.mixHash(prologue);
        return s;
    }

    fn mixHash(s: *Symmetric, data: []const u8) void {
        var b = Hash.init(.{});
        b.update(&s.h);
        b.update(data);
        b.final(&s.h);
    }

    fn hkdf(ck: [hash_len]u8, ikm: []const u8) [2][hash_len]u8 {
        var temp: [hash_len]u8 = undefined;
        Hmac.create(&temp, ikm, &ck);
        var o1: [hash_len]u8 = undefined;
        Hmac.create(&o1, &.{1}, &temp);
        var o2: [hash_len]u8 = undefined;
        var m = Hmac.init(&temp);
        m.update(&o1);
        m.update(&.{2});
        m.final(&o2);
        return .{ o1, o2 };
    }

    fn mixKey(s: *Symmetric, ikm: []const u8) void {
        const o = hkdf(s.ck, ikm);
        s.ck = o[0];
        s.cs = .{ .k = o[1], .has_key = true };
    }

    fn encryptAndHash(s: *Symmetric, plain: []const u8, out: []u8) Error![]u8 {
        const c = try s.cs.encrypt(&s.h, plain, out);
        s.mixHash(c);
        return c;
    }

    fn decryptAndHash(s: *Symmetric, cipher: []const u8, out: []u8) Error![]u8 {
        const p = try s.cs.decrypt(&s.h, cipher, out);
        s.mixHash(cipher);
        return p;
    }

    fn split(s: *const Symmetric) [2]CipherState {
        const o = hkdf(s.ck, "");
        return .{ .{ .k = o[0], .has_key = true }, .{ .k = o[1], .has_key = true } };
    }
};

pub const Role = enum { initiator, responder };

pub const Transport = struct { send: CipherState, recv: CipherState };

pub const Handshake = struct {
    role: Role,
    sym: Symmetric,
    s: KeyPair,
    e: KeyPair,
    rs: ?[key_len]u8 = null,
    re: ?[key_len]u8 = null,
    /// Messages done: 0 to 3.
    step: u8 = 0,

    /// `e` is this side's ephemeral pair: fresh randomness for every handshake.
    pub fn init(role: Role, prologue: []const u8, s: KeyPair, e: KeyPair) Handshake {
        return .{ .role = role, .sym = .init(prologue), .s = s, .e = e };
    }

    pub fn finished(hs: *const Handshake) bool {
        return hs.step == 3;
    }

    /// Whether the next message is this side's to write.
    pub fn myTurn(hs: *const Handshake) bool {
        return hs.step < 3 and (hs.step % 2 == 0) == (hs.role == .initiator);
    }

    /// The other side's static key, once its message carrying it has been read.
    pub fn remoteStatic(hs: *const Handshake) ?[key_len]u8 {
        return hs.rs;
    }

    /// The transcript hash: equal on both sides once finished.
    pub fn handshakeHash(hs: *const Handshake) [hash_len]u8 {
        return hs.sym.h;
    }

    /// Bytes the next message takes, carrying `payload_len` bytes of payload.
    pub fn messageLen(hs: *const Handshake, payload_len: usize) usize {
        return switch (hs.step) {
            0 => key_len + payload_len,
            1 => key_len + key_len + tag_len + payload_len + tag_len,
            else => key_len + tag_len + payload_len + tag_len,
        };
    }

    pub fn writeMessage(hs: *Handshake, payload: []const u8, out: []u8) Error![]u8 {
        if (!hs.myTurn()) return error.OutOfOrder;
        const len = hs.messageLen(payload.len);
        if (len > max_message or out.len < len) return error.BadLength;
        var n: usize = 0;
        switch (hs.step) {
            0 => { // -> e
                out[0..key_len].* = hs.e.public;
                hs.sym.mixHash(&hs.e.public);
                n = key_len;
            },
            1 => { // <- e, ee, s, es
                out[0..key_len].* = hs.e.public;
                hs.sym.mixHash(&hs.e.public);
                n = key_len;
                hs.sym.mixKey(&try dh(hs.e.secret, hs.re.?));
                n += (try hs.sym.encryptAndHash(&hs.s.public, out[n..])).len;
                hs.sym.mixKey(&try dh(hs.s.secret, hs.re.?));
            },
            else => { // -> s, se
                n = (try hs.sym.encryptAndHash(&hs.s.public, out)).len;
                hs.sym.mixKey(&try dh(hs.s.secret, hs.re.?));
            },
        }
        n += (try hs.sym.encryptAndHash(payload, out[n..])).len;
        hs.step += 1;
        return out[0..n];
    }

    /// The payload of the other side's next message, decrypted into `out`.
    pub fn readMessage(hs: *Handshake, msg: []const u8, out: []u8) Error![]u8 {
        if (hs.step >= 3 or hs.myTurn()) return error.OutOfOrder;
        if (msg.len > max_message or msg.len < hs.messageLen(0)) return error.BadLength;
        var off: usize = 0;
        switch (hs.step) {
            0 => { // -> e
                hs.re = msg[0..key_len].*;
                hs.sym.mixHash(msg[0..key_len]);
                off = key_len;
            },
            1 => { // <- e, ee, s, es
                hs.re = msg[0..key_len].*;
                hs.sym.mixHash(msg[0..key_len]);
                hs.sym.mixKey(&try dh(hs.e.secret, hs.re.?));
                var rs: [key_len]u8 = undefined;
                _ = try hs.sym.decryptAndHash(msg[key_len..][0 .. key_len + tag_len], &rs);
                hs.rs = rs;
                hs.sym.mixKey(&try dh(hs.e.secret, rs));
                off = key_len + key_len + tag_len;
            },
            else => { // -> s, se
                var rs: [key_len]u8 = undefined;
                _ = try hs.sym.decryptAndHash(msg[0 .. key_len + tag_len], &rs);
                hs.rs = rs;
                hs.sym.mixKey(&try dh(hs.e.secret, rs));
                off = key_len + tag_len;
            },
        }
        const p = try hs.sym.decryptAndHash(msg[off..], out);
        hs.step += 1;
        return p;
    }

    /// The transport keys, once finished.
    pub fn split(hs: *const Handshake) Transport {
        std.debug.assert(hs.finished());
        const c = hs.sym.split();
        return switch (hs.role) {
            .initiator => .{ .send = c[0], .recv = c[1] },
            .responder => .{ .send = c[1], .recv = c[0] },
        };
    }
};

/// A 32-byte key written as 64 hex digits.
pub fn parseKey(text: []const u8) ?[key_len]u8 {
    var out: [key_len]u8 = undefined;
    if (text.len != key_len * 2) return null;
    _ = std.fmt.hexToBytes(&out, text) catch return null;
    return out;
}

const testing = std.testing;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// The vector for this protocol from cacophony's published set (vectors/cacophony.txt in
// github.com/haskell-cryptography/cacophony), which snow and noise-c are checked against too.
test "the published Noise_XX_25519_ChaChaPoly_BLAKE2s vector, byte for byte, both sides" {
    const prologue = hex("4a6f686e2047616c74");
    const is = try KeyPair.fromSecret(hex("e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1"));
    const ie = try KeyPair.fromSecret(hex("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"));
    const rs = try KeyPair.fromSecret(hex("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893"));
    const re = try KeyPair.fromSecret(hex("bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b"));
    const messages = [_]struct { []const u8, []const u8 }{
        .{ &hex("4c756477696720766f6e204d69736573"), &hex("ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79444c756477696720766f6e204d69736573") },
        .{ &hex("4d757272617920526f746862617264"), &hex("95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f1448088437c365eb362a1c991b0557fe8a7fb187d99346765d93ec63db6c1b01504ebeec55a2298d2dbff80eff034d20595153f63a196a6cead1e11b2bb13e336fa13616dd3e8b0a070c882ed3f1a78c7c06c93") },
        .{ &hex("462e20412e20486179656b"), &hex("46c3307de83b014258717d97781c1f50936d8b7d50c0722a1739654d10392d415b670c114f79b9a4f80541570f77ce88802efa4220cff733e7b5668ba38059ec904b4b8eef9448085faf51") },
        .{ &hex("4361726c204d656e676572"), &hex("d5e83adfaac5dc324a68f1862df54549e56d209fba707205f328b2") },
        .{ &hex("4a65616e2d426170746973746520536179"), &hex("d102c9029b1f55c788f561ba7737afbccef9c9f1bf2f238167fd40ba9c1c134867") },
        .{ &hex("457567656e2042f6686d20766f6e2042617765726b"), &hex("cb1ce80960382c6d5d5e740ffb724d1432f0310b200fb6f8424120f506092744baa415e155") },
    };

    var init = Handshake.init(.initiator, &prologue, is, ie);
    var resp = Handshake.init(.responder, &prologue, rs, re);
    var buf: [512]u8 = undefined;
    var got: [512]u8 = undefined;
    for (messages[0..3], 0..) |m, i| {
        const writer = if (i % 2 == 0) &init else &resp;
        const reader = if (i % 2 == 0) &resp else &init;
        const wire = try writer.writeMessage(m[0], &buf);
        try testing.expectEqualSlices(u8, m[1], wire);
        try testing.expectEqualSlices(u8, m[0], try reader.readMessage(wire, &got));
    }
    try testing.expect(init.finished() and resp.finished());
    const hh = hex("6c4c56cf71612f72d05ceb96c0155e6f4ea54a26b504c93de632a2db4a49d200");
    try testing.expectEqualSlices(u8, &hh, &init.handshakeHash());
    try testing.expectEqualSlices(u8, &hh, &resp.handshakeHash());
    try testing.expectEqualSlices(u8, &rs.public, &init.remoteStatic().?);
    try testing.expectEqualSlices(u8, &is.public, &resp.remoteStatic().?);

    // Transport: the messages keep alternating, responder first.
    var ti = init.split();
    var tr = resp.split();
    for (messages[3..], 3..) |m, i| {
        const sender = if (i % 2 == 0) &ti.send else &tr.send;
        const receiver = if (i % 2 == 0) &tr.recv else &ti.recv;
        const wire = try sender.encrypt("", m[0], &buf);
        try testing.expectEqualSlices(u8, m[1], wire);
        try testing.expectEqualSlices(u8, m[0], try receiver.decrypt("", wire, &got));
    }
}

test "a flipped bit, a wrong prologue or a replayed record is refused" {
    const a = try KeyPair.fromSecret(@splat(1));
    const b = try KeyPair.fromSecret(@splat(2));
    const ea = try KeyPair.fromSecret(@splat(3));
    const eb = try KeyPair.fromSecret(@splat(4));
    var buf: [256]u8 = undefined;
    var out: [256]u8 = undefined;

    // A tampered second message.
    {
        var i = Handshake.init(.initiator, "p", a, ea);
        var r = Handshake.init(.responder, "p", b, eb);
        _ = try r.readMessage(try i.writeMessage("", &buf), &out);
        const m2 = try r.writeMessage("", &buf);
        m2[40] ^= 1;
        try testing.expectError(error.Decrypt, i.readMessage(m2, &out));
    }
    // Different prologues: the first encrypted field fails.
    {
        var i = Handshake.init(.initiator, "qnnt-jct-2", a, ea);
        var r = Handshake.init(.responder, "qnnt-jct-1", b, eb);
        _ = try r.readMessage(try i.writeMessage("", &buf), &out);
        try testing.expectError(error.Decrypt, i.readMessage(try r.writeMessage("", &buf), &out));
    }
    // Transport: a record replayed, or delivered out of order, fails.
    {
        var i = Handshake.init(.initiator, "p", a, ea);
        var r = Handshake.init(.responder, "p", b, eb);
        _ = try r.readMessage(try i.writeMessage("", &buf), &out);
        _ = try i.readMessage(try r.writeMessage("", &buf), &out);
        _ = try r.readMessage(try i.writeMessage("", &buf), &out);
        var ti = i.split();
        var tr = r.split();
        var first: [64]u8 = undefined;
        const one = try ti.send.encrypt("", "one", &first);
        _ = try tr.recv.decrypt("", one, &out);
        try testing.expectError(error.Decrypt, tr.recv.decrypt("", one, &out));
    }
    // Out of turn.
    {
        var i = Handshake.init(.initiator, "p", a, ea);
        try testing.expectError(error.OutOfOrder, i.readMessage(&buf, &out));
    }
    // A low-order point as the peer's ephemeral.
    {
        var r = Handshake.init(.responder, "p", b, eb);
        var zero: [32]u8 = @splat(0);
        _ = try r.readMessage(&zero, &out);
        try testing.expectError(error.WeakKey, r.writeMessage("", &buf));
    }
}
