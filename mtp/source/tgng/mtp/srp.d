/// Telegram 2FA cloud password SRP (passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow).
///
/// Reference: core.telegram.org/api/srp and TDLib PasswordManager.cpp.
module tgng.mtp.srp;

import tgng.mtp.api: encodeAuthCheckPassword;
import tgng.mtp.crypto: CryptoException, modPow, randomBytes, sha256;
import tgng.mtp.schema: schemaFind;
import tgng.mtp.tlwalk: TlWalker;

import deimos.openssl.bn: BIGNUM, BN_CTX, BN_CTX_free, BN_CTX_new, BN_add, BN_bin2bn,
	BN_bn2bin, BN_free, BN_mul, BN_new, BN_num_bytes, BN_sub;
import deimos.openssl.evp: EVP_sha512, PKCS5_PBKDF2_HMAC;

import std.exception: enforce;

enum uint accountPasswordId = 0x957B50FB;
enum uint passwordKdfAlgoId = 0x3A912D4A;

/// Raised on invalid SRP parameters.
class SrpException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

/// Parameters from `passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow`.
struct PasswordKdfAlgo
{
	ubyte[] salt1;
	ubyte[] salt2;
	int g;
	ubyte[] p;
}

/// Server parameters from `account.password`.
struct PasswordInfo
{
	long srpId;
	ubyte[] srpB;
	PasswordKdfAlgo algo;
	ubyte[] secureRandom;
}

/// Parses `account.password#957b50fb` using the generated TL schema.
PasswordInfo parseAccountPassword(const(ubyte)[] body) @safe
{
	auto w = TlWalker(body);
	immutable id = w.readUint();
	auto c = schemaFind(id);
	enforce!SrpException(c !is null && id == accountPasswordId,
		"not an account.password");
	PasswordInfo info;
	int flags;
	foreach (f; c.fields)
	{
		if (f.name == "flags")
		{
			flags = w.readInt();
			continue;
		}
		if (f.flag >= 0 && (flags & (1 << f.flag)) == 0)
			continue;
		switch (f.name)
		{
		case "current_algo":
			info.algo = _readAlgo(w);
			break;
		case "srp_B":
			info.srpB = w.readBytes().dup;
			break;
		case "srp_id":
			info.srpId = w.readLong();
			break;
		case "secure_random":
			info.secureRandom = w.readBytes().dup;
			break;
		default:
			w.skipValue(f.type);
			break;
		}
	}
	return info;
}

/// Computes `inputCheckPasswordSRP` for the given cloud password.
ubyte[] computeCheckPassword(string password, const ref PasswordInfo info) @safe
{
	enforce!SrpException(info.algo.p.length == 256, "SRP prime must be 2048 bits");
	enforce!SrpException(info.algo.g >= 2 && info.algo.g <= 7, "SRP g out of range");
	enforce!SrpException(info.srpB.length >= 248 && info.srpB.length <= 256,
		"invalid srp_B size");

	const(ubyte)[] p = info.algo.p;
	auto gBe = _pad256([cast(ubyte) info.algo.g]);
	auto bPad = _pad256(info.srpB);
	auto x = _passwordHash(password, info.algo.salt1, info.algo.salt2);

	ubyte[256] a = void;
	randomBytes(a[]);
	a[0] |= 0x80;

	auto A = modPow(gBe[], a[], p);
	auto k = sha256(p ~ gBe[]);
	auto u = sha256(A ~ bPad[]);
	auto v = modPow(gBe[], x[], p);
	auto kv = _mulMod(k[], v, p);
	auto t = _modSub(bPad[], kv, p);
	auto exp = _mulAdd(u[], x[], a[]);
	auto S = modPow(t, exp, p);
	auto K = sha256(S);

	auto h1 = sha256(p);
	auto h2 = sha256(gBe[]);
	foreach (i; 0 .. 32)
		h1[i] ^= h2[i];
	auto M1 = sha256(h1[] ~ sha256(info.algo.salt1)[]
		~ sha256(info.algo.salt2)[] ~ A ~ bPad[] ~ K[]);
	return encodeAuthCheckPassword(cast(ulong) info.srpId, A, M1[]);
}

private PasswordKdfAlgo _readAlgo(ref TlWalker w) @safe
{
	enforce!SrpException(w.readUint() == passwordKdfAlgoId,
		"unsupported password KDF algorithm");
	PasswordKdfAlgo algo;
	algo.salt1 = w.readBytes().dup;
	algo.salt2 = w.readBytes().dup;
	algo.g = w.readInt();
	algo.p = w.readBytes().dup;
	return algo;
}

private ubyte[256] _pad256(const(ubyte)[] value) @safe pure
{
	enforce!SrpException(value.length <= 256, "value exceeds 2048 bits");
	ubyte[256] out_ = 0;
	out_[256 - value.length .. 256] = value[];
	return out_;
}

private ubyte[32] _sh(const(ubyte)[] data, const(ubyte)[] salt) @safe
{
	return sha256(salt ~ data ~ salt);
}

private ubyte[32] _passwordHash(string password, const(ubyte)[] salt1,
	const(ubyte)[] salt2) @trusted
{
	auto ph1 = _sh(_sh(cast(const(ubyte)[]) password, salt1)[], salt2);
	ubyte[64] derived = void;
	enforce!CryptoException(PKCS5_PBKDF2_HMAC(cast(const(char)*) ph1.ptr, 32,
		salt1.ptr, cast(int) salt1.length, 100000, EVP_sha512(), 64,
		derived.ptr) == 1, "PBKDF2-HMAC-SHA512 failed");
	return _sh(derived[], salt2);
}

private ubyte[] _mulMod(const(ubyte)[] a, const(ubyte)[] b, const(ubyte)[] mod) @trusted
{
	auto ctx = BN_CTX_new();
	enforce!CryptoException(ctx !is null, "BN_CTX_new failed");
	scope(exit) BN_CTX_free(ctx);
	auto x = _bn(a);
	auto y = _bn(b);
	auto m = _bn(mod);
	auto r = _bn(null);
	scope(exit) { BN_free(x); BN_free(y); BN_free(m); }
	import deimos.openssl.bn: BN_nnmod;
	enforce!CryptoException(BN_mul(r, x, y, ctx) == 1
		&& BN_nnmod(r, r, m, ctx) == 1, "BN_mul/BN_nnmod failed");
	return _bytes(r, mod.length);
}

private ubyte[] _modSub(const(ubyte)[] a, const(ubyte)[] b, const(ubyte)[] mod) @trusted
{
	import deimos.openssl.bn: BN_cmp, BN_mod_sub;
	auto ctx = BN_CTX_new();
	enforce!CryptoException(ctx !is null, "BN_CTX_new failed");
	scope(exit) BN_CTX_free(ctx);
	auto x = _bn(a);
	auto y = _bn(b);
	auto m = _bn(mod);
	auto r = _bn(null);
	scope(exit) { BN_free(x); BN_free(y); BN_free(m); }
	enforce!CryptoException(BN_mod_sub(r, x, y, m, ctx) == 1, "BN_mod_sub failed");
	return _bytes(r, mod.length);
}

private ubyte[] _mulAdd(const(ubyte)[] u, const(ubyte)[] x, const(ubyte)[] a) @trusted
{
	auto ctx = BN_CTX_new();
	enforce!CryptoException(ctx !is null, "BN_CTX_new failed");
	scope(exit) BN_CTX_free(ctx);
	auto ub = _bn(u);
	auto xb = _bn(x);
	auto ab = _bn(a);
	auto prod = _bn(null);
	auto r = _bn(null);
	scope(exit) { BN_free(ub); BN_free(xb); BN_free(ab); BN_free(prod); }
	enforce!CryptoException(BN_mul(prod, ub, xb, ctx) == 1
		&& BN_add(r, prod, ab) == 1, "BN_mul/BN_add failed");
	return _bytes(r, 0);
}

private BIGNUM* _bn(const(ubyte)[] be) @trusted
{
	if (be.length == 0)
		be = cast(const(ubyte)[]) "\0";
	auto v = BN_bin2bn(be.ptr, cast(int) be.length, null);
	enforce!CryptoException(v !is null, "BN_bin2bn failed");
	return v;
}

private ubyte[] _bytes(BIGNUM* v, size_t padTo) @trusted
{
	scope(exit) BN_free(v);
	immutable n = BN_num_bytes(v);
	immutable len = n > padTo ? cast(size_t) n : padTo;
	auto out_ = new ubyte[len];
	BN_bn2bin(v, out_.ptr + (len - n));
	return out_;
}

@safe unittest // parse account.password and compute inputCheckPasswordSRP
{
	import std.bitmanip: littleEndianToNative, nativeToLittleEndian;
	import tgng.mtp.api: inputCheckPasswordSrpId;
	import tgng.mtp.tl: TlWriter;

	auto pVal = new ubyte[256];
	foreach (i; 0 .. 256)
		pVal[i] = cast(ubyte) (i + 1);
	pVal[0] |= 0x80;
	pVal[255] |= 1; // odd modulus like a real safe prime
	auto aw = TlWriter();
	aw.putConstructor(passwordKdfAlgoId);
	aw.putBytes(cast(const(ubyte)[]) "s1");
	aw.putBytes(cast(const(ubyte)[]) "s2");
	aw.putInt(2);
	aw.putBytes(pVal);
	auto algo = aw.data;

	auto bVal = new ubyte[256];
	foreach (i; 0 .. 256)
		bVal[i] = cast(ubyte) (i + 3);
	bVal[0] |= 0x80;

	auto w = TlWriter();
	w.putConstructor(accountPasswordId);
	w.putInt(1 << 2); // has_password + current_algo/srp_B/srp_id
	w.buf.put(algo);
	w.putBytes(bVal);
	w.putLong(0x123456789abcdef0UL);
	w.buf.put(algo); // new_algo
	w.putConstructor(0x004a8537); // securePasswordKdfAlgoUnknown
	w.putBytes(new ubyte[32]); // secure_random

	auto info = parseAccountPassword(w.data);
	enforce(info.srpId == 0x123456789abcdef0L, "srp_id parsed");
	enforce(info.algo.g == 2 && info.algo.p.length == 256, "algo parsed");
	enforce(info.srpB.length == 256, "srp_B parsed");
	auto check = computeCheckPassword("secret", info);
	enforce(check.length == 4 + 8 + 4 + 4 + 256 + 4 + 32,
		"inputCheckPasswordSRP size");
	ubyte[4] outer = check[0 .. 4];
	ubyte[4] inner = check[4 .. 8];
	enforce(littleEndianToNative!uint(outer) == 0xd18b4d16U, "auth.checkPassword");
	enforce(littleEndianToNative!uint(inner) == inputCheckPasswordSrpId,
		"inputCheckPasswordSRP constructor");
}
