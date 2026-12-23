/// Classification and dispatch of incoming MTProto bodies.
///
/// Reference: `td/mtproto/SessionConnection.cpp` (`check_packet`, message switch).
module tgng.mtp.dispatch;

import tgng.mtp.rpc: RpcError, RpcException, RpcQueue, isRpcResult, isRpcError,
	parseRpcError, parseRpcResult;
import tgng.mtp.service: FutureSalts, destroyAuthKeyOkId, destroyAuthKeyNoneId,
	destroyAuthKeyFailId, futureSaltsId, gzipPackedId, gzipPayload, isBadMsg,
	isMsgContainer, isPong, parseBadMsg, parseFutureSalts, parseMsgContainer,
	parsePong, encodePong, pingDelayDisconnectId, pingId, pongId, msgsAckId;
import tgng.mtp.session: msgIdToUnixMs;

import std.bitmanip: littleEndianToNative;
import std.exception: enforce;

/// Raised on unclassifiable incoming messages.
class DispatchException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

/// What the router decided about one incoming plain message.
struct DispatchResult
{
	/// Request answered, if any.
	long answeredMsgId;
	/// Result body of `rpc_result`, before gzip unpacking.
	ubyte[] result;
	/// RPC error from `rpc_result` or bare `rpc_error`, when present.
	RpcError error;
	/// Incoming ids to be confirmed with `msgs_ack`.
	long[] acks;
	/// Service replies to send immediately (pong).
	ubyte[][] replies;
	/// Server time learned from a pong or future_salts, in Unix seconds; 0 when unknown.
	long serverTime;
	/// Future salts returned by the server, when received.
	FutureSalts futureSalts;
	/// Server confirmed destruction of the current auth key.
	bool keyDestroyed;
	/// Non-service bodies for the application (updates).
	ubyte[][] updates;
}

/// Routes one incoming message body through the live RPC queue.
DispatchResult dispatch(ref RpcQueue queue, long messageId, const(ubyte)[] body,
	long nowSeconds) @safe
{
	DispatchResult r;
	if (body.length < 4)
		return r;
	immutable id = littleEndianToNative!uint(body[0 .. 4]);

	if (isMsgContainer(body))
	{
		foreach (ref m; parseMsgContainer(body))
		{
			auto inner = dispatch(queue, m.messageId, m.body, nowSeconds);
			if (inner.answeredMsgId != 0)
				r.answeredMsgId = inner.answeredMsgId;
			if (inner.result.length != 0)
				r.result = inner.result;
			if (inner.error !is null)
				r.error = inner.error;
			r.acks ~= inner.acks;
			r.replies ~= inner.replies;
			r.updates ~= inner.updates;
			r.keyDestroyed = r.keyDestroyed || inner.keyDestroyed;
			if (inner.futureSalts.reqMsgId != 0)
				r.futureSalts = inner.futureSalts;
			if (inner.serverTime != 0)
				r.serverTime = inner.serverTime;
		}
		return r;
	}

	if (id == gzipPackedId)
	{
		auto inner = dispatch(queue, messageId, gzipPayload(body), nowSeconds);
		if (inner.acks.length == 0)
			inner.acks ~= messageId;
		return inner;
	}

	if (id == msgsAckId)
		return r;

	if (id == destroyAuthKeyOkId || id == destroyAuthKeyNoneId
		|| id == destroyAuthKeyFailId)
	{
		r.keyDestroyed = true;
		r.acks ~= messageId;
		return r;
	}

	if (id == futureSaltsId)
	{
		auto salts = parseFutureSalts(body);
		r.futureSalts = salts;
		if (salts.now > 0)
			r.serverTime = salts.now;
		r.acks ~= messageId;
		return r;
	}

	if (id == newSessionCreatedId)
	{
		enforce!DispatchException(body.length >= 28, "new_session_created is truncated");
		ubyte[8] saltBytes = body[20 .. 28];
		queue.session.salt = littleEndianToNative!long(saltBytes);
		r.acks ~= messageId;
		return r;
	}

	if (isRpcResult(body))
	{
		auto res = parseRpcResult(body);
		_dropRequest(queue, res.reqMsgId);
		r.answeredMsgId = res.reqMsgId;
		r.result = res.result;
		if (isRpcError(res.result))
			r.error = parseRpcError(res.result);
		r.acks ~= messageId;
		return r;
	}

	if (isRpcError(body))
	{
		// A bare rpc_error has no req_msg_id; only rpc_result can attribute it.
		r.error = parseRpcError(body);
		r.acks ~= messageId;
		return r;
	}

	if (isBadMsg(body))
	{
		immutable n = parseBadMsg(body);
		enforce!DispatchException(n.badMsgId != 0, "bad_msg without a message id");
		queue.applyBadMsg(n);
		r.acks ~= messageId;
		return r;
	}

	if (id == pingId || id == pingDelayDisconnectId)
	{
		enforce!DispatchException(body.length >= 12, "ping is truncated");
		immutable pingIdValue = littleEndianToNative!long(body[4 .. 12]);
		r.replies ~= encodePong(messageId, pingIdValue);
		r.acks ~= messageId;
		return r;
	}

	if (isPong(body))
	{
		r.acks ~= messageId;
		// ping_id is random; the pong's msg_id carries the server time in seconds.
		immutable serverTime = msgIdToUnixMs(messageId);
		if (serverTime > 0)
			r.serverTime = serverTime;
		else
			r.serverTime = nowSeconds;
		return r;
	}

	r.updates ~= body.dup;
	r.acks ~= messageId;
	return r;
}

private enum uint newSessionCreatedId = 0x9ec20908;

private void _dropRequest(ref RpcQueue queue, long reqMsgId) @safe
{
	try
		queue.take(reqMsgId);
	catch (RpcException)
	{}
}

@safe unittest // a container of one rpc_result is unwrapped and answered
{
	import tgng.mtp.rpc: encodeRpcResult;
	import tgng.mtp.service: encodeMsgContainer, ContainerMessage;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	auto req = q.push(cast(ubyte[]) "\x01".dup);
	auto inner = encodeRpcResult(req.messageId, cast(ubyte[]) "\x02".dup);
	ContainerMessage m = {messageId: 0x1000, seqNo: 1, body: inner};
	auto r = dispatch(q, 0x1000, encodeMsgContainer([m]), 1_700_000_000L);
	enforce(r.answeredMsgId == req.messageId, "inner request is answered");
	enforce(r.result == cast(ubyte[]) "\x02".dup, "result is returned");
	enforce(r.acks == [0x1000L], "inner message is acked");
	enforce(q.pending.length == 0, "request is dropped from the live queue");
}

@safe unittest // a server ping is answered with a pong and acked
{
	import tgng.mtp.service: encodePing, parsePong, encodeMsgContainer, ContainerMessage;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	auto r = dispatch(q, 0x2000, encodePing(0xdead_beefL), 1_700_000_000L);
	enforce(r.replies.length == 1, "pong is produced");
	auto p = parsePong(r.replies[0]);
	enforce(p.pingId == 0xdead_beefL, "pong echoes the ping id");
	enforce(r.acks == [0x2000L], "ping is acked");
}

@safe unittest // bad_server_salt is applied to the live queue and acked
{
	import tgng.mtp.service: encodeBadServerSalt;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	q.session.salt = 1;
	auto req = q.push(cast(ubyte[]) "\x03".dup);
	auto r = dispatch(q, 0x3000, encodeBadServerSalt(req.messageId, 1, 48, 0x777), 1_700_000_000L);
	enforce(r.acks == [0x3000L], "bad_msg is acked");
	enforce(q.session.salt == 0x777, "new salt is adopted in the live queue");
	enforce(q.pending.length == 1, "the request is not dropped for code 48");
}

@safe unittest // a pong's msg_id carries server time in seconds
{
	import tgng.mtp.service: encodePong;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	immutable serverMsgId = (1_700_000_123L << 32) | 1L;
	auto r = dispatch(q, serverMsgId, encodePong(1, 42), 1_700_000_120L);
	enforce(r.serverTime == 1_700_000_123L, "server time is taken from msg_id");
	enforce(r.acks == [serverMsgId], "pong is acked");
}

@safe unittest // destroy_auth_key_ok marks the key destroyed
{
	import std.bitmanip: nativeToLittleEndian;
	import tgng.mtp.service: destroyAuthKeyOkId;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	auto body = nativeToLittleEndian(destroyAuthKeyOkId)[0 .. 4].dup;
	auto r = dispatch(q, 0x6000, body, 1_700_000_000L);
	enforce(r.keyDestroyed, "key destruction is reported");
	enforce(r.acks == [0x6000L], "destroy response is acked");
}

@safe unittest // future_salts reports server time and salts
{
	import std.bitmanip: nativeToLittleEndian;
	import tgng.mtp.service: futureSaltsId, futureSaltId;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	auto body = new ubyte[40];
	body[0 .. 4] = nativeToLittleEndian(futureSaltsId)[];
	body[4 .. 12] = nativeToLittleEndian(0x1000L)[];
	body[12 .. 16] = nativeToLittleEndian(1_700_000_050)[];
	body[16 .. 20] = nativeToLittleEndian(1)[];
	body[20 .. 24] = nativeToLittleEndian(futureSaltId)[];
	body[32 .. 40] = nativeToLittleEndian(0x1234L)[];
	auto r = dispatch(q, 0x7000, body, 1_700_000_000L);
	enforce(r.serverTime == 1_700_000_050, "future_salts syncs time");
	enforce(r.futureSalts.salts.length == 1 && r.futureSalts.salts[0].salt == 0x1234,
		"future salts are parsed");
}

@safe unittest // new_session_created adopts the fresh server salt
{
	import std.bitmanip: nativeToLittleEndian;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	auto body = new ubyte[28];
	body[0 .. 4] = nativeToLittleEndian(newSessionCreatedId)[];
	body[20 .. 28] = nativeToLittleEndian(0x123456789abcdef0L)[];
	auto r = dispatch(q, 0x5000, body, 1_700_000_000L);
	enforce(q.session.salt == 0x123456789abcdef0L, "new salt is adopted");
	enforce(r.acks == [0x5000L], "new_session_created is acked");
}

@safe unittest // unknown bodies are delivered as updates and acked
{
	import std.conv: hexString;
	import tgng.mtp.session: Session;

	RpcQueue q;
	q.session = Session.random();
	auto body = cast(const(ubyte)[]) hexString!"74ae4240"; // updates#74ae4240
	auto r = dispatch(q, 0x4000, body, 1_700_000_000L);
	enforce(r.updates.length == 1 && r.updates[0] == body, "update is delivered");
	enforce(r.acks == [0x4000L], "update is acked");
}
