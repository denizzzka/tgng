/// Long-lived encrypted MTProto session on top of an authenticated connection.
///
/// Handles outgoing queues, acknowledgements, resends, keepalive, service
/// messages and update delivery. `invoke` remains a convenience wrapper.
module tgng.mtp.connection;

import tgng.mtp.api: decodeExportedAuthorization, encodeAuthBindTempAuthKey,
	encodeAuthExportAuthorization, encodeAuthImportAuthorization;
import tgng.mtp.container: PlainMessage, authKeyIdOf, decryptMessage, encryptMessage,
	encryptMessageV1;
import tgng.mtp.dh: DhTransport;
import tgng.mtp.dispatch: dispatch;
import tgng.mtp.rpc: IncomingFilter, RpcError, RpcQueue, encodeMsgsAck,
	floodWaitSeconds, migrationDc, parseRpcResult, isRpcResult;
import tgng.mtp.service: ContainerMessage, encodeBindAuthKeyInner, encodeMsgContainer,
	encodePingDelayDisconnect, gzipPackedId, gzipPayload, msgsAckId;
import tgng.mtp.session: Session, unixNow;
import tgng.mtp.state: SessionState;
import tgng.mtp.transport: TimedTransport;

import core.time: Duration, MonoTime, msecs, seconds;
import std.algorithm: min;
import std.bitmanip: littleEndianToNative, nativeToLittleEndian;
import std.exception: enforce;
import vibe.core.core: sleep;

/// Raised when the session cannot get an answer.
class ConnectionException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

/// Raised when the server requests migration to another DC.
class DcMigrationException: RpcError
{
	int targetDc;

	this(int targetDc, string text, string file = __FILE__, size_t line = __LINE__)
		@safe pure nothrow
	{
		this.targetDc = targetDc;
		super(400, text, file, line);
	}
}

/// One completed RPC answer.
struct Response
{
	long messageId;
	ubyte[] result;
	RpcError error;
}

private ubyte[] _hex(string s) @trusted
{
	return cast(ubyte[]) s.dup;
}

/// Encrypted session that can stay open across many requests.
final class MtpConnection
{
	private
	{
		DhTransport _transport;
		ubyte[] _authKey;
		long _authKeyId;
		RpcQueue _queue;
		IncomingFilter _filter;
		Response[long] _responses;
		ubyte[][] _updates;
		MonoTime _lastActivity;
		MonoTime _lastPingAt;
		long _lastPingId;
		Duration _readTimeout = Duration.max;
		Duration _operationTimeout = 60.seconds;
		Duration _pingInterval = 30.seconds;
		Duration _pingDelay = 60.seconds;
		bool _closed;
	}

	this(DhTransport transport, const(ubyte)[] authKey, long authKeyId,
		const(ubyte)[8] serverSalt, int timeOffset) @safe
	{
		_transport = transport;
		_authKey = authKey.dup;
		_authKeyId = authKeyId;
		_queue.session = Session.random();
		_queue.session.salt = littleEndianToNative!long(serverSalt[]);
		_queue.session.counter.timeOffset = timeOffset;
		_filter.sessionId = _queue.session.sessionId;
		_filter.timeOffset = timeOffset;
		_lastActivity = MonoTime.currTime;
		_lastPingAt = _lastActivity;
	}

	/// Resumes a session from persisted state without running a new DH handshake.
	this(DhTransport transport, const ref SessionState state) @safe
	{
		this(transport, state.authKey[], state.authKeyId, _saltBytes(state.serverSalt),
			state.timeOffset);
	}

	private static const(ubyte)[8] _saltBytes(long salt) @safe pure nothrow
	{
		ubyte[8] b = nativeToLittleEndian(salt);
		return b;
	}

	/// Exports state for the application to encrypt and persist.
	SessionState exportState(int dcId, long userId = 0) const @safe
	{
		SessionState s;
		s.dcId = dcId;
		s.authKey[] = _authKey[];
		s.authKeyId = _authKeyId;
		ubyte[8] salt = nativeToLittleEndian(_queue.session.salt);
		s.serverSalt = littleEndianToNative!long(salt);
		s.timeOffset = _queue.session.counter.timeOffset;
		s.userId = userId;
		return s;
	}

	@property bool closed() const @safe pure nothrow { return _closed; }

	@property Duration readTimeout() const @safe pure nothrow { return _readTimeout; }
	@property void readTimeout(Duration d) @safe pure nothrow { _readTimeout = d; }

	@property Duration operationTimeout() const @safe pure nothrow { return _operationTimeout; }
	@property void operationTimeout(Duration d) @safe pure nothrow { _operationTimeout = d; }

	@property Duration pingInterval() const @safe pure nothrow { return _pingInterval; }
	@property void pingInterval(Duration d) @safe pure nothrow { _pingInterval = d; }

	@property Session session() const @safe pure nothrow { return _queue.session; }

	/// Sends `auth.bindTempAuthKey` with `bind_auth_key_inner` encrypted under
	/// the permanent key (MTProto 1.0); returns its msg_id for `waitFor`.
	long bindAuthKey(const(ubyte)[] permAuthKey, long permAuthKeyId,
		ulong nonce, int expiresAt) @safe
	{
		immutable id = _queue.session.counter.nextMsgId();
		PlainMessage inner;
		inner.sessionId = _queue.session.sessionId;
		inner.messageId = id;
		inner.seqNo = 0;
		inner.body = encodeBindAuthKeyInner(nonce, _authKeyId, permAuthKeyId,
			_queue.session.sessionId, expiresAt);
		auto encrypted = encryptMessageV1(inner, permAuthKey, permAuthKeyId, true);
		return send(encodeAuthBindTempAuthKey(permAuthKeyId, nonce, expiresAt, encrypted), id);
	}

	/// Enqueues `query` and sends it together with any owed acks, resends or keepalive.
	long send(const(ubyte)[] query, long messageId = 0) @safe
	{
		enforce!ConnectionException(!_closed, "connection is closed");
		auto msg = _queue.push(query, true, messageId);
		_flush(msg, true);
		return msg.messageId;
	}

	/// Sends one query and waits for its answer; used by simple callers.
	/// With `retryFloodWait`, waits and repeats on FLOOD_WAIT_x up to `maxFloodWait`.
	ubyte[] invoke(const(ubyte)[] query, bool retryFloodWait = false,
		int maxFloodWait = 60) @safe
	{
		while (true)
		{
			immutable id = send(query);
			auto resp = waitFor(id, _operationTimeout);
			if (resp.error !is null)
			{
				immutable wait = floodWaitSeconds(resp.error.text);
				if (retryFloodWait && wait > 0 && wait <= maxFloodWait)
				{
					sleep(wait.seconds);
					continue;
				}
				throw resp.error;
			}
			if (resp.result.length >= 4
				&& littleEndianToNative!uint(resp.result[0 .. 4]) == gzipPackedId)
				return gzipPayload(resp.result);
			return resp.result;
		}
	}

	/// Exports authorization for migrating to `dcId`.
	auto exportAuthorization(int dcId) @safe
	{
		return decodeExportedAuthorization(invoke(encodeAuthExportAuthorization(dcId)));
	}

	/// Imports an authorization exported from another DC.
	ubyte[] importAuthorization(long id, const(ubyte)[] bytes) @safe
	{
		return invoke(encodeAuthImportAuthorization(id, bytes));
	}

	/// Waits until the answer to `messageId` arrives, driving timers while waiting.
	Response waitFor(long messageId, Duration timeout = Duration.max) @safe
	{
		if (auto p = messageId in _responses)
		{
			auto resp = *p;
			_responses.remove(messageId);
			return resp;
		}
		auto deadline = timeout == Duration.max
			? MonoTime.max : MonoTime.currTime + timeout;
		while (true)
		{
			enforce!ConnectionException(!_closed, "connection is closed");
			auto remaining = deadline - MonoTime.currTime;
			enforce!ConnectionException(remaining > Duration.zero,
				"no rpc_result for the query");
			pump(min(remaining, _readTimeout));
			Response resp;
			bool found;
			if (auto p = 0L in _responses)
			{
				resp = *p;
				_responses.remove(0L);
				found = true;
			}
			else if (auto p = messageId in _responses)
			{
				resp = *p;
				_responses.remove(messageId);
				found = true;
			}
			if (found)
			{
				if (resp.error !is null)
				{
					immutable target = migrationDc(resp.error.text);
					if (target > 0)
						throw new DcMigrationException(target, resp.error.text);
				}
				return resp;
			}
		}
	}

	/// One read/timer cycle; safe to call from an event loop without blocking longer
	/// than `timeout` or the next keepalive/resend deadline.
	void pump(Duration timeout = Duration.zero) @safe
	{
		enforce!ConnectionException(!_closed, "connection is closed");
		if (auto timed = cast(TimedTransport) _transport)
		{
			auto wait = min(timeout, _nextTimerWait());
			if (!timed.waitForData(wait))
			{
				_flush();
				return;
			}
		}
		_receiveOne();
	}

	/// Flushes due acks, resends and keepalive without reading from the transport.
	void flushTimers() @safe
	{
		enforce!ConnectionException(!_closed, "connection is closed");
		_flush();
	}

	/// Takes updates delivered by the server since the previous call.
	ubyte[][] takeUpdates() @safe
	{
		auto result = _updates;
		_updates = null;
		return result;
	}

	/// Reattaches a new transport after a disconnect and resyncs the session.
	void reconnect(DhTransport transport) @safe
	{
		_transport = transport;
		_closed = false;
		_queue.session = Session.random();
		_filter.sessionId = _queue.session.sessionId;
		_filter.duplicates = typeof(_filter.duplicates)();
		_responses = null;
		// Force pending requests to be resent immediately on the new connection.
		_lastActivity = MonoTime.currTime - _queue.resendTimeoutMs.msecs;
		_lastPingAt = _lastActivity;
		_flush();
	}

	void close() @safe
	{
		_closed = true;
		_transport = null;
	}

	private Duration _nextTimerWait() const @safe
	{
		auto now = MonoTime.currTime;
		immutable sinceActivity = (now - _lastActivity).total!"msecs";
		immutable untilResend = _queue.resendTimeoutMs > sinceActivity
			? (_queue.resendTimeoutMs - sinceActivity).msecs : Duration.zero;
		immutable sincePing = now - _lastPingAt;
		immutable untilPing = sincePing < _pingInterval
			? _pingInterval - sincePing : Duration.zero;
		return min(untilResend, untilPing);
	}

	private void _receiveOne() @safe
	{
		try
		{
			auto packet = _transport.receive();
			if (packet.length == 4)
				return; // quick ack
			auto msg = decryptMessage(packet, _authKey, false);
			immutable nowSeconds = unixNow();
			if (!_filter.accept(msg, nowSeconds))
				return;
			_lastActivity = MonoTime.currTime;

			auto r = dispatch(_queue, msg.messageId, msg.body, nowSeconds);
			foreach (id; r.acks)
				_queue.acknowledge(id);
			foreach (reply; r.replies)
				_sendPlain(_makeOutgoing(reply, false));
			if (r.serverTime != 0)
			{
				_filter.timeOffset = r.serverTime - nowSeconds;
				_queue.session.counter.syncTime(cast(int) r.serverTime);
			}
			_updates ~= r.updates;
			if (r.keyDestroyed)
			{
				_authKey = null;
				_closed = true;
			}
			if (r.answeredMsgId != 0 || r.error !is null)
				_responses[r.answeredMsgId] = Response(r.answeredMsgId, r.result, r.error);
		}
		catch (Exception e)
		{
			_closed = true;
			throw e;
		}
		_flush();
	}

	private PlainMessage _makeOutgoing(const(ubyte)[] body, bool contentRelated) @safe
	{
		PlainMessage m;
		m.salt = _queue.session.salt;
		m.sessionId = _queue.session.sessionId;
		m.messageId = _queue.session.counter.nextMsgId();
		m.seqNo = _queue.session.counter.nextSeqNo(contentRelated);
		m.body = body.dup;
		return m;
	}

	private PlainMessage _makeContainer(const(PlainMessage)[] msgs) @safe
	{
		ContainerMessage[] inner;
		inner.reserve(msgs.length);
		foreach (ref m; msgs)
			inner ~= ContainerMessage(m.messageId, m.seqNo, m.body.dup);
		return _makeOutgoing(encodeMsgContainer(inner), false);
	}

	private void _sendPlain(const(PlainMessage) msg) @safe
	{
		_transport.send(encryptMessage(msg, _authKey, _authKeyId, true));
	}

	private void _flush(PlainMessage extra = PlainMessage.init,
		bool hasExtra = false) @safe
	{
		if (_closed)
			return;

		PlainMessage[] out_;
		auto acks = _queue.takeAcks();
		if (acks !is null)
			out_ ~= _makeOutgoing(acks, false);

		auto now = MonoTime.currTime;
		immutable deltaMs = (now - _lastActivity).total!"msecs";
		_lastActivity = now;
		foreach (m; _queue.dueResends(deltaMs > 0 ? deltaMs : 0))
			out_ ~= m;

		if (now - _lastPingAt >= _pingInterval)
		{
			++_lastPingId;
			auto ping = encodePingDelayDisconnect(_lastPingId,
				cast(int) _pingDelay.total!"seconds");
			out_ ~= _makeOutgoing(ping, false);
			_lastPingAt = now;
		}

		if (hasExtra)
		{
			if (out_.length == 0)
				_sendPlain(extra);
			else
			{
				out_ ~= extra;
				_sendPlain(_makeContainer(out_));
			}
			return;
		}
		if (out_.length == 1)
			_sendPlain(out_[0]);
		else if (out_.length > 1)
			_sendPlain(_makeContainer(out_));
	}
}

@safe unittest // migration errors raise DcMigrationException with the target DC
{
	import tgng.mtp.rtest: ScriptedTransport, serverMessage;
	import tgng.mtp.rpc: encodeRpcError, encodeRpcResult;
	import tgng.mtp.tl: TlWriter;
	import std.conv: hexString;

	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) (i + 17);
	auto t = new ScriptedTransport(key);
	auto conn = new MtpConnection(t, key, t.authKeyId, cast(ubyte[8]) [0, 0, 0, 0, 0, 0, 0, 0], 0);
	auto w = TlWriter();
	w.putConstructor(0x5e002502); // auth.sentCode stub
	auto query = w.data();
	immutable id = conn.send(query);
	auto err = encodeRpcResult(id, encodeRpcError(400, "PHONE_MIGRATE_1"));
	t.push(serverMessage(err, key, (unixNow() << 32) | 1L, conn.session.sessionId));

	int target;
	try
		conn.waitFor(id);
	catch (DcMigrationException e)
		target = e.targetDc;
	enforce(target == 1, "migration target DC is extracted");
}

@safe unittest // bindAuthKey sends auth.bindTempAuthKey with the inner key encrypted
{
	import tgng.mtp.api: authBindTempAuthKeyId;
	import tgng.mtp.rtest: ScriptedTransport;
	import tgng.mtp.service: bindAuthKeyInnerId, isMsgContainer, parseMsgContainer;
	import tgng.mtp.tl: TlReader;

	auto perm = new ubyte[256];
	foreach (i; 0 .. perm.length)
		perm[i] = cast(ubyte) (i + 13);
	auto temp = new ubyte[256];
	foreach (i; 0 .. temp.length)
		temp[i] = cast(ubyte) (i + 29);
	auto t = new ScriptedTransport(temp);
	auto conn = new MtpConnection(t, temp, t.authKeyId, cast(ubyte[8]) [0, 0, 0, 0, 0, 0, 0, 0], 0);
	immutable id = conn.bindAuthKey(perm, authKeyIdOf(perm), 0x1122334455667788UL, 3600);
	enforce(id != 0, "bind request has a message id");
	auto sent = t.sentMessages();
	enforce(sent.length == 1, "one outgoing message");
	const(ubyte)[] body = sent[0].body;
	if (isMsgContainer(body))
		body = parseMsgContainer(body)[0].body;
	auto r = TlReader(body);
	enforce(r.readConstructor() == authBindTempAuthKeyId, "auth.bindTempAuthKey");
	enforce(r.readLong() == authKeyIdOf(perm), "perm_auth_key_id");
	enforce(r.readLong() == 0x1122334455667788UL, "nonce");
	enforce(r.readInt() == 3600, "expires_at");
	auto encrypted = r.readBytes();
	enforce(encrypted.length >= 24 + 40 && (encrypted.length - 24) % 16 == 0,
		"encrypted bind_auth_key_inner");
}

@safe unittest // destroy_auth_key_ok closes the session
{
	import tgng.mtp.rtest: ScriptedTransport, serverMessage;
	import tgng.mtp.service: destroyAuthKeyOkId;
	import std.conv: hexString;

	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) (i + 9);
	auto t = new ScriptedTransport(key);
	auto conn = new MtpConnection(t, key, t.authKeyId, cast(ubyte[8]) [0, 0, 0, 0, 0, 0, 0, 0], 0);
	conn.send(_hex(hexString!"c4f9186b"));
	auto body = _hex(hexString!"d4e160f6"); // destroy_auth_key_ok#f660e1d4
	t.push(serverMessage(body, key, (unixNow() << 32) | 1L, conn.session.sessionId));
	conn.pump();
	enforce(conn.closed, "session is closed after key destruction");
}

@safe unittest // exported state resumes a session without a DH handshake
{
	import tgng.mtp.rtest: FakeRpcTransport;
	import tgng.mtp.state: SessionState;
	import tgng.mtp.api: encodeAuthImportBotAuthorization, isAuthAuthorization;

	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) (i + 5);
	ubyte[8] salt = [1, 2, 3, 4, 5, 6, 7, 8];
	auto conn = new MtpConnection(new FakeRpcTransport(key), key,
		authKeyIdOf(key), salt, -4);
	auto saved = SessionState.deserialize(conn.exportState(2, 42).serialize());
	enforce(saved.dcId == 2 && saved.userId == 42 && saved.timeOffset == -4,
		"state fields are exported");

	auto resumed = new MtpConnection(new FakeRpcTransport(key), saved);
	auto auth = resumed.invoke(encodeAuthImportBotAuthorization(1, "valid", "hash"));
	enforce(isAuthAuthorization(auth), "resumed session works");
}

@safe unittest // acks are sent back for the server message that carried the answer
{
	import tgng.mtp.rtest: ScriptedTransport, serverMessage;
	import tgng.mtp.rpc: encodeRpcResult;
	import std.conv: hexString;

	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) i;
	auto t = new ScriptedTransport(key);
	auto conn = new MtpConnection(t, key, t.authKeyId, cast(ubyte[8]) [0, 0, 0, 0, 0, 0, 0, 0], 0);
	auto query = _hex(hexString!"c4f9186b"); // help.getConfig
	immutable reqId = conn.send(query);

	immutable serverMsgId = (unixNow() << 32) | 1L;
	t.push(serverMessage(encodeRpcResult(reqId, _hex(hexString!"1cb5c415")), key,
		serverMsgId, conn.session.sessionId));
	auto resp = conn.waitFor(reqId, 5.seconds);
	enforce(resp.result == _hex(hexString!"1cb5c415"), "rpc_result is delivered");

	auto acks = t.ackBodies();
	enforce(acks.length == 1, "one msgs_ack was sent");
	enforce(littleEndianToNative!uint(acks[0][0 .. 4]) == msgsAckId, "msgs_ack constructor");
	enforce(littleEndianToNative!long(acks[0][8 .. 16]) == serverMsgId, "server msg_id is acked");
}

@safe unittest // bad_msg code 32 resends with the original msg_id and no duplicate
{
	import tgng.mtp.rtest: ScriptedTransport, serverMessage;
	import tgng.mtp.rpc: encodeRpcResult;
	import tgng.mtp.service: encodeBadMsgNotification;
	import std.conv: hexString;

	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) (i + 3);
	auto t = new ScriptedTransport(key);
	auto conn = new MtpConnection(t, key, t.authKeyId, cast(ubyte[8]) [0, 0, 0, 0, 0, 0, 0, 0], 0);
	conn.operationTimeout = 5.seconds;
	auto body = _hex(hexString!"c4f9186b");
	immutable reqId = conn.send(body);

	immutable badMsgId = (unixNow() << 32) | 1L;
	t.push(serverMessage(encodeBadMsgNotification(reqId, 1, 32), key,
		badMsgId, conn.session.sessionId));
	conn.pump();
	auto sent = t.sentMessages();
	enforce(sent.length == 2, "ack and resend were packed into one container");
	import tgng.mtp.service: isMsgContainer, parseMsgContainer;
	enforce(isMsgContainer(sent[1].body), "ack and resend share a container");
	bool resent = false;
	foreach (inner; parseMsgContainer(sent[1].body))
		if (inner.messageId == reqId && inner.body == body)
			resent = true;
	enforce(resent, "resend keeps the original msg_id and body");

	immutable okMsgId = (unixNow() << 32) | 3L;
	t.push(serverMessage(encodeRpcResult(reqId, _hex(hexString!"1cb5c415")), key,
		okMsgId, conn.session.sessionId));
	auto resp = conn.waitFor(reqId, 5.seconds);
	enforce(resp.result == _hex(hexString!"1cb5c415"), "resend is answered");
	enforce(conn.session.counter.contentRelated == 2, "seq_no was corrected and used for the resend");
}

@safe unittest // duplicate and out-of-window server messages are ignored
{
	import tgng.mtp.rtest: ScriptedTransport, serverMessage;
	import tgng.mtp.rpc: encodeRpcResult;
	import std.conv: hexString;

	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) (i + 7);
	auto t = new ScriptedTransport(key);
	auto conn = new MtpConnection(t, key, t.authKeyId, cast(ubyte[8]) [0, 0, 0, 0, 0, 0, 0, 0], 0);
	immutable reqId = conn.send(_hex(hexString!"c4f9186b"));
	immutable goodId = (unixNow() << 32) | 5L;
	immutable oldId = ((unixNow() - 400) << 32) | 5L;

	t.push(serverMessage(encodeRpcResult(reqId, _hex(hexString!"1cb5c415")), key,
		goodId, conn.session.sessionId));
	t.push(serverMessage(encodeRpcResult(reqId, _hex(hexString!"1cb5c415")), key,
		goodId, conn.session.sessionId));
	t.push(serverMessage(encodeRpcResult(reqId, _hex(hexString!"1cb5c415")), key,
		oldId, conn.session.sessionId));
	auto resp = conn.waitFor(reqId, 5.seconds);
	enforce(resp.result == _hex(hexString!"1cb5c415"), "fresh answer is accepted");
	auto acks = t.ackBodies();
	enforce(acks.length == 1, "duplicate and stale messages produce no extra acks");
}

@safe unittest // server ping yields pong, updates are delivered, reconnect resends
{
	import tgng.mtp.rtest: ScriptedTransport, serverMessage;
	import tgng.mtp.service: encodePing, parsePong;
	import std.conv: hexString;

	auto key = new ubyte[256];
	foreach (i; 0 .. key.length)
		key[i] = cast(ubyte) (i + 11);
	auto t = new ScriptedTransport(key);
	auto conn = new MtpConnection(t, key, t.authKeyId, cast(ubyte[8]) [0, 0, 0, 0, 0, 0, 0, 0], 0);
	conn.send(_hex(hexString!"c4f9186b"));

	immutable pingMsgId = (unixNow() << 32) | 7L;
	t.push(serverMessage(encodePing(0x11223344L), key, pingMsgId, conn.session.sessionId));
	conn.pump();
	auto pongs = t.pongBodies();
	enforce(pongs.length == 1 && parsePong(pongs[0]).pingId == 0x11223344L,
		"server ping is answered with pong");

	immutable updateMsgId = (unixNow() << 32) | 9L;
	auto update = _hex(hexString!"74ae4240");
	t.push(serverMessage(update, key, updateMsgId, conn.session.sessionId));
	conn.pump();
	auto updates = conn.takeUpdates();
	enforce(updates.length == 1 && updates[0] == update, "update is delivered to the caller");

	auto t2 = new ScriptedTransport(key);
	conn.reconnect(t2);
	enforce(t2.sentMessages().length >= 1, "pending request is resent on reconnect");
	enforce(t2.sentMessages()[0].sessionId == conn.session.sessionId,
		"reconnect uses the new session id");
}
