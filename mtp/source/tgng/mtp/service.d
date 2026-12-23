/// MTProto service messages: containers, acknowledgements, bad_msg and ping.
///
/// Reference: `td/mtproto/SessionConnection.cpp` and `mtproto_api.tl`.
module tgng.mtp.service;

import std.bitmanip: littleEndianToNative, nativeToLittleEndian;
import std.exception: enforce;
import std.zlib: uncompress;

/// Raised on malformed service messages.
class ServiceException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

enum uint msgContainerId = 0x73f1f8dc;
enum uint badMsgNotificationId = 0xa7eff811;
enum uint badServerSaltId = 0xedab447b;
enum uint pingId = 0x7abe77ec;
enum uint pingDelayDisconnectId = 0xf3427b8c;
enum uint pongId = 0x347773c5;
enum uint msgsAckId = 0x62d6b459;
enum uint gzipPackedId = 0x3072cfa1;
enum uint destroyAuthKeyId = 0xd1435160;
enum uint destroyAuthKeyOkId = 0xf660e1d4;
enum uint destroyAuthKeyNoneId = 0x0a9f2259;
enum uint destroyAuthKeyFailId = 0xea109b13;
enum uint getFutureSaltsId = 0xb921bd04;
enum uint futureSaltsId = 0xae500895;
enum uint futureSaltId = 0x0949d9dc;
enum uint bindAuthKeyInnerId = 0x75a3f765;

/// Inflates a gzip or zlib stream; `winbits` 47 auto-detects the header.
private ubyte[] _gunzip(const(ubyte)[] data) @trusted
{
	return cast(ubyte[]) uncompress(data, 0, 47);
}

/// Unpacks the TL string inside a `gzip_packed#3072cfa1` body.
ubyte[] gzipPayload(const(ubyte)[] body) @safe
{
	enforce!ServiceException(body.length >= 5, "truncated gzip_packed");
	size_t length;
	size_t offset;
	if (body[4] < 0xfe)
	{
		length = body[4];
		offset = 5;
	}
	else
	{
		enforce!ServiceException(body.length >= 8, "truncated gzip_packed length");
		length = body[5] | cast(size_t) body[6] << 8 | cast(size_t) body[7] << 16;
		offset = 8;
	}
	enforce!ServiceException(offset + length <= body.length, "truncated gzip_packed data");
	return _gunzip(body[offset .. offset + length]);
}

/// One message inside a container.
struct ContainerMessage
{
	long messageId;
	int seqNo;
	ubyte[] body;
}

/// Builds `msg_container#73f1f8dc messages:vector<%Message>` (bare vector: count first).
ubyte[] encodeMsgContainer(const(ContainerMessage)[] msgs) @safe
{
	size_t size = 8;
	foreach (ref m; msgs)
		size += 4 + 12 + m.body.length;
	auto buf = new ubyte[size];
	buf[0 .. 4] = nativeToLittleEndian(msgContainerId)[];
	buf[4 .. 8] = nativeToLittleEndian(cast(int) msgs.length)[];
	size_t off = 8;
	foreach (ref m; msgs)
	{
		buf[off .. off + 8] = nativeToLittleEndian(m.messageId)[];
		buf[off + 8 .. off + 12] = nativeToLittleEndian(m.seqNo)[];
		buf[off + 12 .. off + 16] = nativeToLittleEndian(cast(int) m.body.length)[];
		buf[off + 16 .. off + 16 + m.body.length] = m.body;
		off += 16 + m.body.length;
	}
	return buf;
}

/// Returns true when `body` starts with the msg_container constructor.
bool isMsgContainer(const(ubyte)[] body) @safe pure nothrow
{
	return body.length >= 4 && littleEndianToNative!uint(body[0 .. 4]) == msgContainerId;
}

/// Parses `msg_container`; each inner body is checked against its declared length.
ContainerMessage[] parseMsgContainer(const(ubyte)[] body) @safe
{
	enforce!ServiceException(body.length >= 8, "msg_container is truncated");
	enforce!ServiceException(isMsgContainer(body), "not a msg_container");
	immutable count = littleEndianToNative!int(body[4 .. 8]);
	enforce!ServiceException(count >= 0, "negative container size");

	ContainerMessage[] out_;
	size_t off = 8;
	foreach (_; 0 .. count)
	{
		enforce!ServiceException(off + 16 <= body.length, "container message header is truncated");
		ContainerMessage m;
		ubyte[8] idBytes = body[off .. off + 8];
		ubyte[4] seqBytes = body[off + 8 .. off + 12];
		ubyte[4] lenBytes = body[off + 12 .. off + 16];
		m.messageId = littleEndianToNative!long(idBytes);
		m.seqNo = littleEndianToNative!int(seqBytes);
		immutable length = littleEndianToNative!int(lenBytes);
		enforce!ServiceException(length >= 0, "negative container message size");
		enforce!ServiceException(off + 16 + cast(size_t) length <= body.length,
			"container message is truncated");
		m.body = body[off + 16 .. off + 16 + cast(size_t) length].dup;
		out_ ~= m;
		off += 16 + cast(size_t) length;
	}
	enforce!ServiceException(off == body.length, "trailing bytes after container");
	return out_;
}

/// A `bad_msg_notification` or `bad_server_salt`.
struct BadMsgNotification
{
	long badMsgId;
	int badSeqNo;
	int errorCode;
	/// Only for bad_server_salt.
	bool hasSalt;
	long newSalt;
}

/// Returns true when `body` starts with either bad message constructor.
bool isBadMsg(const(ubyte)[] body) @safe pure nothrow
{
	if (body.length < 4)
		return false;
	immutable id = littleEndianToNative!uint(body[0 .. 4]);
	return id == badMsgNotificationId || id == badServerSaltId;
}

/// Parses `bad_msg_notification` or `bad_server_salt`.
BadMsgNotification parseBadMsg(const(ubyte)[] body) @safe
{
	enforce!ServiceException(body.length >= 20, "bad_msg is truncated");
	immutable id = littleEndianToNative!uint(body[0 .. 4]);
	enforce!ServiceException(id == badMsgNotificationId || id == badServerSaltId, "not a bad_msg message");
	BadMsgNotification v;
	v.badMsgId = littleEndianToNative!long(body[4 .. 12]);
	v.badSeqNo = littleEndianToNative!int(body[12 .. 16]);
	v.errorCode = littleEndianToNative!int(body[16 .. 20]);
	v.hasSalt = id == badServerSaltId;
	if (v.hasSalt)
	{
		enforce!ServiceException(body.length >= 28, "bad_server_salt is truncated");
		ubyte[8] saltBytes = body[20 .. 28].dup;
		v.newSalt = littleEndianToNative!long(saltBytes);
	}
	return v;
}

/// Serialises `bad_msg_notification`.
ubyte[] encodeBadMsgNotification(long badMsgId, int badSeqNo, int errorCode) @safe
{
	auto buf = new ubyte[20];
	buf[0 .. 4] = nativeToLittleEndian(badMsgNotificationId)[];
	buf[4 .. 12] = nativeToLittleEndian(badMsgId)[];
	buf[12 .. 16] = nativeToLittleEndian(badSeqNo)[];
	buf[16 .. 20] = nativeToLittleEndian(errorCode)[];
	return buf;
}

/// Serialises `bad_server_salt`.
ubyte[] encodeBadServerSalt(long badMsgId, int badSeqNo, int errorCode, long newSalt) @safe
{
	auto buf = new ubyte[28];
	buf[0 .. 4] = nativeToLittleEndian(badServerSaltId)[];
	buf[4 .. 12] = nativeToLittleEndian(badMsgId)[];
	buf[12 .. 16] = nativeToLittleEndian(badSeqNo)[];
	buf[16 .. 20] = nativeToLittleEndian(errorCode)[];
	buf[20 .. 28] = nativeToLittleEndian(newSalt)[];
	return buf;
}

/// `ping#7abe77ec ping_id:long`; the server answers with `pong`.
ubyte[] encodePing(long pingId) @safe
{
	auto buf = new ubyte[12];
	buf[0 .. 4] = nativeToLittleEndian(cast(uint) 0x7abe77ec)[];
	buf[4 .. 12] = nativeToLittleEndian(pingId)[];
	return buf;
}

/// `ping_delay_disconnect#f3427b8c ping_id:long disconnect_delay:int`.
ubyte[] encodePingDelayDisconnect(long pingId, int disconnectDelay) @safe
{
	auto buf = new ubyte[16];
	buf[0 .. 4] = nativeToLittleEndian(0xf3427b8c)[];
	buf[4 .. 12] = nativeToLittleEndian(pingId)[];
	buf[12 .. 16] = nativeToLittleEndian(disconnectDelay)[];
	return buf;
}

/// A decoded `pong`.
struct Pong
{
	long messageId;
	long pingId;
}

/// Returns true when `body` starts with the pong constructor.
bool isPong(const(ubyte)[] body) @safe pure nothrow
{
	return body.length >= 4 && littleEndianToNative!uint(body[0 .. 4]) == pongId;
}

/// Parses `pong#347773c5 msg_id:long ping_id:long`.
Pong parsePong(const(ubyte)[] body) @safe
{
	enforce!ServiceException(body.length >= 20, "pong is truncated");
	enforce!ServiceException(isPong(body), "not a pong");
	Pong v;
	v.messageId = littleEndianToNative!long(body[4 .. 12]);
	v.pingId = littleEndianToNative!long(body[12 .. 20]);
	return v;
}

/// `bind_auth_key_inner#75a3f765 nonce:long temp_auth_key_id:long
/// perm_auth_key_id:long temp_session_id:long expires_at:int = BindAuthKeyInner`.
ubyte[] encodeBindAuthKeyInner(ulong nonce, long tempAuthKeyId,
	long permAuthKeyId, long tempSessionId, int expiresAt) @safe
{
	auto buf = new ubyte[4 + 8 + 8 + 8 + 8 + 4];
	buf[0 .. 4] = nativeToLittleEndian(bindAuthKeyInnerId)[];
	buf[4 .. 12] = nativeToLittleEndian(nonce)[];
	buf[12 .. 20] = nativeToLittleEndian(tempAuthKeyId)[];
	buf[20 .. 28] = nativeToLittleEndian(permAuthKeyId)[];
	buf[28 .. 36] = nativeToLittleEndian(tempSessionId)[];
	buf[36 .. 40] = nativeToLittleEndian(expiresAt)[];
	return buf;
}

/// `destroy_auth_key#d1435160 = DestroyAuthKeyRes`.
ubyte[] encodeDestroyAuthKey() @safe
{
	return nativeToLittleEndian(destroyAuthKeyId)[0 .. 4].dup;
}

/// `get_future_salts#b921bd04 num:int = FutureSalts`.
ubyte[] encodeGetFutureSalts(int num) @safe
{
	auto buf = new ubyte[8];
	buf[0 .. 4] = nativeToLittleEndian(getFutureSaltsId)[];
	buf[4 .. 8] = nativeToLittleEndian(num)[];
	return buf;
}

/// One `future_salt#0949d9dc`.
struct FutureSalt
{
	int validSince;
	int validUntil;
	long salt;
}

/// Decoded `future_salts#ae500895`.
struct FutureSalts
{
	long reqMsgId;
	int now;
	FutureSalt[] salts;
}

/// Parses `future_salts#ae500895 req_msg_id:long now:int salts:vector<future_salt>`.
FutureSalts parseFutureSalts(const(ubyte)[] body) @safe
{
	enforce!ServiceException(body.length >= 20, "future_salts is truncated");
	enforce!ServiceException(littleEndianToNative!uint(body[0 .. 4]) == futureSaltsId,
		"not a future_salts");
	FutureSalts r;
	ubyte[8] reqId = body[4 .. 12];
	ubyte[4] nowBytes = body[12 .. 16];
	r.reqMsgId = littleEndianToNative!long(reqId);
	r.now = littleEndianToNative!int(nowBytes);
	immutable count = littleEndianToNative!int(body[16 .. 20]);
	enforce!ServiceException(count >= 0 && body.length == 20 + 20 * cast(size_t) count,
		"future_salts vector is malformed");
	foreach (i; 0 .. count)
	{
		size_t off = 20 + 20 * cast(size_t) i;
		ubyte[4] saltCtor = body[off .. off + 4];
		enforce!ServiceException(littleEndianToNative!uint(saltCtor)
			== futureSaltId, "not a future_salt");
		ubyte[4] since = body[off + 4 .. off + 8];
		ubyte[4] until = body[off + 8 .. off + 12];
		ubyte[8] salt = body[off + 12 .. off + 20];
		r.salts ~= FutureSalt(littleEndianToNative!int(since),
			littleEndianToNative!int(until), littleEndianToNative!long(salt));
	}
	return r;
}

/// Serialises `pong`.
ubyte[] encodePong(long messageId, long pingId) @safe
{
	auto buf = new ubyte[20];
	buf[0 .. 4] = nativeToLittleEndian(pongId)[];
	buf[4 .. 12] = nativeToLittleEndian(messageId)[];
	buf[12 .. 20] = nativeToLittleEndian(pingId)[];
	return buf;
}

@safe unittest // destroy_auth_key and get_future_salts wire layout
{
	auto d = encodeDestroyAuthKey();
	enforce(d == cast(ubyte[]) [0x60, 0x51, 0x43, 0xd1], "destroy_auth_key constructor");
	auto g = encodeGetFutureSalts(4);
	enforce(g.length == 8 && littleEndianToNative!uint(g[0 .. 4]) == getFutureSaltsId,
		"get_future_salts id");
	enforce(g[4] == 4, "get_future_salts num");
}

@safe unittest // bind_auth_key_inner layout
{
	auto body = encodeBindAuthKeyInner(0x1122334455667788UL, 1, 2, 3, 3600);
	enforce(body.length == 40, "bind_auth_key_inner size");
	enforce(littleEndianToNative!uint(body[0 .. 4]) == bindAuthKeyInnerId, "constructor");
	enforce(littleEndianToNative!long(body[4 .. 12]) == 0x1122334455667788L, "nonce");
	enforce(littleEndianToNative!long(body[12 .. 20]) == 1, "temp_auth_key_id");
	enforce(littleEndianToNative!long(body[20 .. 28]) == 2, "perm_auth_key_id");
	enforce(littleEndianToNative!long(body[28 .. 36]) == 3, "temp_session_id");
	enforce(littleEndianToNative!int(body[36 .. 40]) == 3600, "expires_at");
}

@safe unittest // future_salts parsing with a bare vector of future_salt
{
	auto buf = new ubyte[20 + 20];
	buf[0 .. 4] = nativeToLittleEndian(futureSaltsId)[];
	buf[4 .. 12] = nativeToLittleEndian(0x1122334455667788L)[];
	buf[12 .. 16] = nativeToLittleEndian(1_700_000_000)[];
	buf[16 .. 20] = nativeToLittleEndian(1)[];
	buf[20 .. 24] = nativeToLittleEndian(futureSaltId)[];
	buf[24 .. 28] = nativeToLittleEndian(1_700_000_000)[];
	buf[28 .. 32] = nativeToLittleEndian(1_700_000_600)[];
	buf[32 .. 40] = nativeToLittleEndian(0xabcdef0123456789L)[];
	auto r = parseFutureSalts(buf);
	enforce(r.reqMsgId == 0x1122334455667788L && r.now == 1_700_000_000, "header");
	enforce(r.salts.length == 1 && r.salts[0].salt == 0xabcdef0123456789L, "salt");
}

@safe unittest // container round trip
{
	ContainerMessage a = {messageId: 11, seqNo: 1, body: cast(ubyte[]) "abc".dup};
	ContainerMessage b = {messageId: 22, seqNo: 2, body: new ubyte[5]};
	auto wire = encodeMsgContainer([a, b]);
	enforce(isMsgContainer(wire), "container constructor");
	auto parsed = parseMsgContainer(wire);
	enforce(parsed.length == 2, "container size");
	enforce(parsed[0].messageId == 11 && parsed[0].seqNo == 1, "first header");
	enforce(parsed[0].body == a.body, "first body");
	enforce(parsed[1].messageId == 22 && parsed[1].body.length == 5, "second message");
}

@safe unittest // msg_container uses a bare count, not a vector constructor
{
	ubyte[] wire = [0xdc, 0xf8, 0xf1, 0x73,
		1, 0, 0, 0,
		11, 0, 0, 0, 0, 0, 0, 0,
		1, 0, 0, 0,
		3, 0, 0, 0,
		'a', 'b', 'c'];
	auto parsed = parseMsgContainer(wire);
	enforce(parsed.length == 1 && parsed[0].messageId == 11, "bare count is parsed");
	enforce(parsed[0].body == cast(ubyte[]) "abc".dup, "inner body is parsed");
	enforce(encodeMsgContainer(parsed) == wire, "encoding matches the wire format");
}

@safe unittest // truncated container is rejected
{
	ContainerMessage a = {messageId: 11, seqNo: 1, body: cast(ubyte[]) "abc".dup};
	auto wire = encodeMsgContainer([a]);
	bool thrown = false;
	try
		parseMsgContainer(wire[0 .. $ - 1]);
	catch (ServiceException)
		thrown = true;
	enforce(thrown, "short container must fail");
}

@safe unittest // bad_msg variants round trip
{
	auto n = parseBadMsg(encodeBadMsgNotification(5, 3, 16));
	enforce(n.badMsgId == 5 && n.badSeqNo == 3 && n.errorCode == 16, "bad_msg_notification fields");
	enforce(!n.hasSalt, "notification has no salt");

	auto s = parseBadMsg(encodeBadServerSalt(7, 1, 48, 0x1122334455667788L));
	enforce(s.errorCode == 48 && s.hasSalt, "bad_server_salt fields");
	enforce(s.newSalt == 0x1122334455667788L, "new salt");
	enforce(isBadMsg(encodeBadServerSalt(7, 1, 48, 0)), "bad_server_salt is recognised");
}

@safe unittest // ping and pong round trip
{
	auto ping = encodePing(0x1234_5678L);
	enforce(littleEndianToNative!uint(ping[0 .. 4]) == pingId, "ping constructor");
	enforce(littleEndianToNative!long(ping[4 .. 12]) == 0x1234_5678L, "ping id");

	auto pong = parsePong(encodePong(99, 0x1234_5678L));
	enforce(pong.messageId == 99 && pong.pingId == 0x1234_5678L, "pong fields");
	enforce(isPong(encodePong(99, 1)), "pong is recognised");
}
