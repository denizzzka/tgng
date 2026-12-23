/// Serializable MTProto session state (no file I/O in the library).
///
/// The client application is responsible for encrypting and persisting the
/// serialized bytes; see the root PLAN.md section 6.
module tgng.mtp.state;

import tgng.mtp.container: authKeyIdOf;
import tgng.mtp.crypto: sha256;

import std.bitmanip: littleEndianToNative, nativeToLittleEndian;
import std.exception: enforce;

/// Raised on malformed or incompatible serialized state.
class SessionStateException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

private enum uint stateMagic = 0x53534754; // "TGSS"
private enum uint stateVersion = 1;
/// Size of the serialized state (magic, version, fields, auth key, SHA-256 tag).
enum size_t serializedSessionStateSize = 4 + 4 + 4 + 8 + 8 + 4 + 8 + 256 + 32;
private enum size_t stateSize = serializedSessionStateSize;

/// Persistent state of one authorized DC session.
struct SessionState
{
	int dcId;
	ubyte[256] authKey;
	long authKeyId;
	long serverSalt;
	int timeOffset;
	long userId;

	/// Encodes the state with a version header and SHA-256 integrity tag.
	ubyte[] serialize() const @safe
	{
		auto buf = new ubyte[stateSize];
		buf[0 .. 4] = nativeToLittleEndian(stateMagic)[];
		buf[4 .. 8] = nativeToLittleEndian(stateVersion)[];
		buf[8 .. 12] = nativeToLittleEndian(dcId)[];
		buf[12 .. 20] = nativeToLittleEndian(authKeyId)[];
		buf[20 .. 28] = nativeToLittleEndian(serverSalt)[];
		buf[28 .. 32] = nativeToLittleEndian(timeOffset)[];
		buf[32 .. 40] = nativeToLittleEndian(userId)[];
		buf[40 .. 296] = authKey[];
		auto digest = sha256(buf[0 .. 296]);
		buf[296 .. 328] = digest[];
		return buf;
	}

	/// Decodes and verifies the state; throws on bad magic, version or digest.
	static SessionState deserialize(const(ubyte)[] data) @safe
	{
		enforce!SessionStateException(data.length == stateSize,
			"invalid serialized session state size");
		ubyte[4] magic = data[0 .. 4];
		enforce!SessionStateException(littleEndianToNative!uint(magic) == stateMagic,
			"invalid session state magic");
		ubyte[4] verBytes = data[4 .. 8];
		enforce!SessionStateException(littleEndianToNative!uint(verBytes) == stateVersion,
			"unsupported session state version");
		auto expected = sha256(data[0 .. 296]);
		enforce!SessionStateException(data[296 .. 328] == expected[],
			"session state integrity check failed");

		SessionState s;
		ubyte[4] dcBytes = data[8 .. 12];
		ubyte[8] keyIdBytes = data[12 .. 20];
		ubyte[8] saltBytes = data[20 .. 28];
		ubyte[4] offsetBytes = data[28 .. 32];
		ubyte[8] userBytes = data[32 .. 40];
		s.dcId = littleEndianToNative!int(dcBytes);
		s.authKeyId = littleEndianToNative!long(keyIdBytes);
		s.serverSalt = littleEndianToNative!long(saltBytes);
		s.timeOffset = littleEndianToNative!int(offsetBytes);
		s.userId = littleEndianToNative!long(userBytes);
		s.authKey[] = data[40 .. 296];
		enforce!SessionStateException(s.authKeyId == authKeyIdOf(s.authKey[]),
			"session state auth_key_id mismatch");
		return s;
	}
}

@safe unittest // round-trip preserves all fields
{
	SessionState s;
	s.dcId = 2;
	foreach (i; 0 .. 256)
		s.authKey[i] = cast(ubyte) (i + 1);
	s.authKeyId = authKeyIdOf(s.authKey[]);
	s.serverSalt = 0x1122334455667788L;
	s.timeOffset = -3;
	s.userId = 123456789;

	auto wire = s.serialize();
	enforce(wire.length == stateSize, "state size");
	auto restored = SessionState.deserialize(wire);
	enforce(restored == s, "state round-trip");
}

@safe unittest // corrupted bytes and wrong version are rejected
{
	SessionState s;
	foreach (i; 0 .. 256)
		s.authKey[i] = cast(ubyte) i;
	s.authKeyId = authKeyIdOf(s.authKey[]);
	auto wire = s.serialize();

	auto bad = wire.dup;
	bad[100] ^= 1;
	bool threw;
	try
		SessionState.deserialize(bad);
	catch (SessionStateException)
		threw = true;
	enforce(threw, "corrupted auth_key is rejected");

	threw = false;
	bad = wire.dup;
	bad[4] = 2;
	try
		SessionState.deserialize(bad);
	catch (SessionStateException)
		threw = true;
	enforce(threw, "unknown version is rejected");

	threw = false;
	try
		SessionState.deserialize(wire[0 .. $ - 1]);
	catch (SessionStateException)
		threw = true;
	enforce(threw, "truncated state is rejected");
}
