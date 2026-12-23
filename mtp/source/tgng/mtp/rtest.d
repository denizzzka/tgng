/// In-memory transports for session-level tests.
///
/// Both decrypt client messages with the shared auth key and need no sockets.
module tgng.mtp.rtest;

import tgng.mtp.api: authAuthorizationId, authImportBotAuthorizationId, encodeAuthImportBotAuthorization,
	isAuthAuthorization;
import tgng.mtp.container: PlainMessage, authKeyIdOf, decryptMessage, encryptMessage;
import tgng.mtp.connection: MtpConnection;
import tgng.mtp.dh: DhTransport;
import tgng.mtp.rpc: RpcError, encodeRpcError, encodeRpcResult, msgsAckId;
import tgng.mtp.service: isMsgContainer, parseMsgContainer, pongId, msgContainerId;
import tgng.mtp.session: unixNow;
import tgng.mtp.tl: TlReader, TlWriter;

import std.bitmanip: littleEndianToNative;
import std.exception: enforce;

/// Replaces a real DC for one request/response exchange at a time.
final class FakeRpcTransport: DhTransport
{
	private
	{
		ubyte[] _authKey;
		long _authKeyId;
		ubyte[] _reply;
		long _replyId;
		long _sessionId;
		int _replyCount;
	}

	this(const(ubyte)[] authKey) @safe
	{
		_authKey = authKey.dup;
		_authKeyId = authKeyIdOf(_authKey);
	}

	void send(const(ubyte)[] data) @safe
	{
		auto msg = decryptMessage(data, _authKey, true);
		_replyId = msg.messageId;
		_sessionId = msg.sessionId;
		_reply = _handle(msg.body);
	}

	ubyte[] receive() @safe
	{
		enforce(_reply.length > 0, "fake server: no reply prepared");
		PlainMessage reply;
		reply.sessionId = _sessionId;
		reply.messageId = (unixNow() << 32) | (1 + 2 * _replyCount++);
		reply.seqNo = 1;
		reply.body = _reply;
		_reply = null;
		return encryptMessage(reply, _authKey, _authKeyId, false);
	}

	private ubyte[] _handle(const(ubyte)[] body) @safe
	{
		auto r = TlReader(body);
		switch (r.readConstructor())
		{
		case authImportBotAuthorizationId:
			r.readInt(); // flags
			auto apiId = r.readInt();
			auto token = r.readBytes();
			r.readBytes(); // api_hash
			if (apiId != 1)
				return encodeRpcResult(_replyId, encodeRpcError(400, "API_ID_INVALID"));
			if (token != cast(const(ubyte)[]) "valid")
				return encodeRpcResult(_replyId, encodeRpcError(400, "ACCESS_TOKEN_INVALID"));
			// Minimal auth.authorization#2ea2c0d4 body; tests check the constructor.
			auto w = TlWriter();
			w.putConstructor(authAuthorizationId);
			w.putInt(0);
			return encodeRpcResult(_replyId, w.data());
		default:
			return encodeRpcResult(_replyId, encodeRpcError(400, "UNKNOWN_METHOD"));
		}
	}
}

/// Encrypts one server message for a given session, ready to feed to `push`.
ubyte[] serverMessage(const(ubyte)[] body, const(ubyte)[] authKey,
	long messageId, long sessionId) @safe
{
	PlainMessage msg;
	msg.sessionId = sessionId;
	msg.messageId = messageId;
	msg.seqNo = 1;
	msg.body = body.dup;
	return encryptMessage(msg, authKey, authKeyIdOf(authKey), false);
}

/// Scriptable server for multi-step session tests.
final class ScriptedTransport: DhTransport
{
	private
	{
		ubyte[] _authKey;
		long _authKeyId;
		ubyte[][] _inbox;
		PlainMessage[] _sent;
	}

	this(const(ubyte)[] authKey) @safe
	{
		_authKey = authKey.dup;
		_authKeyId = authKeyIdOf(_authKey);
	}

	@property long authKeyId() const @safe pure nothrow { return _authKeyId; }

	void push(const(ubyte)[] packet) @safe
	{
		_inbox ~= packet.dup;
	}

	void send(const(ubyte)[] data) @safe
	{
		_sent ~= decryptMessage(data, _authKey, true);
	}

	ubyte[] receive() @safe
	{
		enforce(_inbox.length > 0, "scripted transport: no server packet");
		auto packet = _inbox[0];
		_inbox = _inbox[1 .. $];
		return packet;
	}

	const(PlainMessage)[] sentMessages() const @safe pure nothrow
	{
		return _sent;
	}

	ubyte[][] ackBodies() const @safe
	{
		ubyte[][] result;
		foreach (ref body; _flatBodies())
			if (body.length >= 4
				&& littleEndianToNative!uint(body[0 .. 4]) == msgsAckId)
				result ~= body;
		return result;
	}

	ubyte[][] pongBodies() const @safe
	{
		ubyte[][] result;
		foreach (ref body; _flatBodies())
			if (body.length >= 4
				&& littleEndianToNative!uint(body[0 .. 4]) == pongId)
				result ~= body;
		return result;
	}

	private ubyte[][] _flatBodies() const @safe
	{
		ubyte[][] result;
		foreach (ref m; _sent)
		{
			if (m.body.length >= 4
				&& littleEndianToNative!uint(m.body[0 .. 4]) == msgContainerId)
			{
				foreach (ref inner; parseMsgContainer(m.body))
					result ~= inner.body;
			}
			else
				result ~= m.body.dup;
		}
		return result;
	}
}

@safe unittest // a bot token is accepted and yields auth.authorization
{
	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) i;
	ubyte[8] salt;
	auto conn = new MtpConnection(new FakeRpcTransport(key), key, authKeyIdOf(key), salt, 0);

	auto auth = conn.invoke(encodeAuthImportBotAuthorization(1, "valid", "hash"));
	enforce(isAuthAuthorization(auth), "auth.authorization is returned");
}

@safe unittest // a wrong token and a wrong api_id are reported as rpc errors
{
	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) (i + 1);
	ubyte[8] salt;
	auto conn = new MtpConnection(new FakeRpcTransport(key), key, authKeyIdOf(key), salt, 0);

	bool badToken;
	try
		conn.invoke(encodeAuthImportBotAuthorization(1, "bad", "hash"));
	catch (RpcError e)
		badToken = e.text == "ACCESS_TOKEN_INVALID";
	enforce(badToken, "wrong token is rejected");

	bool badApiId;
	try
		conn.invoke(encodeAuthImportBotAuthorization(2, "valid", "hash"));
	catch (RpcError e)
		badApiId = e.text == "API_ID_INVALID";
	enforce(badApiId, "wrong api_id is rejected");
}
