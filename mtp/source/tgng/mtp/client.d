/// High-level client facade for applications built on `tgng:mtp`.
///
/// No file I/O or global state: the application supplies credentials, proxy
/// settings and optional persisted SessionState, and decides how to encrypt
/// and store the state exported by `exportState`.
module tgng.mtp.client;

import tgng.mtp.api: ClientConfig, ExportedAuthorization, LoginTokenResult,
	UpdatesState, decodeLoginToken, decodeUpdatesState, encodeAccountGetPassword,
	encodeAuthExportLoginToken, encodeAuthImportAuthorization,
	encodeAuthImportBotAuthorization, encodeAuthImportLoginToken, encodeHelpGetConfig,
	encodeInitConnection, encodeInvokeWithLayer, encodeUpdatesGetState,
	invokeWithLayerId, mtprotoLayer;
import tgng.mtp.connection: ConnectionException, DcMigrationException, MtpConnection;
import tgng.mtp.dcoptions: DcOption, parseConfig, selectDcOption;
import tgng.mtp.dh: performHandshake;
import tgng.mtp.objects: UpdateInfo;
import tgng.mtp.proxy: MtproxyLink, parseMtproxyLink;
import tgng.mtp.rpc: RpcError;
import tgng.mtp.rsa: RsaPublicKey, knownPublicKeys;
import tgng.mtp.srp: computeCheckPassword, parseAccountPassword;
import tgng.mtp.state: SessionState;
import tgng.mtp.transport: connectMtproto, HandshakeTransport;
import tgng.mtp.updates: UpdateTracker;
import tgng.mtp.obfuscated: ObfuscatedTransport;
import tgng.mtp.framing: FramingKind;

import core.time: Duration, minutes, seconds, MonoTime;
import core.thread: Thread;
import std.base64: Base64URL;
import std.bitmanip: littleEndianToNative;
import std.exception: enforce;
import std.process: environment;
import vibe.core.stream: blocking;

/// Options supplied by the application when creating `MtpClient`.
struct ClientOptions
{
	ClientConfig config;
	/// `t.me/proxy?...` link; when set, takes precedence over socksHost.
	string mtproxyUrl;
	/// Optional SOCKS5 tunnel (also used for MTProxy links).
	string socksHost;
	ushort socksPort;
	int dcId = 2;
	/// Persisted state to resume instead of running a DH handshake.
	SessionState state;
	bool hasState;
	Duration connectTimeout = 20.seconds;
	Duration readTimeout = 30.seconds;
	Duration operationTimeout = 60.seconds;
}

/// Raised on client-level errors.
class ClientException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

/// Async-friendly facade over transport, session, DC migration and updates.
final class MtpClient
{
	private
	{
		ClientOptions _options;
		MtproxyLink _mtproxy;
		MtpConnection _conn;
		UpdateTracker _tracker;
		DcOption[] _dcOptions;
		int _activeDc;
	}

	this(ClientOptions options) @safe
	{
		_options = options;
		if (options.mtproxyUrl.length > 0)
			_mtproxy = parseMtproxyLink(options.mtproxyUrl);
		_tracker = new UpdateTracker();
	}

	@property bool connected() const @safe pure nothrow { return _conn !is null && !_conn.closed; }
	@property int activeDc() const @safe pure nothrow { return _activeDc; }
	@property const(ClientOptions) options() const @safe pure nothrow { return _options; }

	/// Opens the first connection, resuming `options.state` when provided.
	void connect() @blocking
	{
		_activeDc = _options.dcId;
		if (_options.hasState && _options.state.dcId != 0)
			_activeDc = _options.state.dcId;
		_openConnection(_activeDc, _options.hasState && _options.state.dcId == _activeDc);
		_fetchConfig();
	}

	/// Wraps a user API query in `invokeWithLayer(initConnection(query))`.
	ubyte[] envelope(const(ubyte)[] query, bool initConnection = true) const @safe
	{
		if (query.length >= 4
			&& littleEndianToNative!uint(query[0 .. 4]) == invokeWithLayerId)
			return query.dup;
		if (initConnection)
			return encodeInvokeWithLayer(mtprotoLayer,
				encodeInitConnection(_options.config, query));
		return encodeInvokeWithLayer(mtprotoLayer, query);
	}

	/// Sends a query, handling DC migration and optional FLOOD_WAIT retries.
	ubyte[] invoke(const(ubyte)[] query, bool retryFloodWait = false) @blocking
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		foreach (hop; 0 .. 4)
		{
			try
				return _conn.invoke(envelope(query), retryFloodWait);
			catch (DcMigrationException e)
			{
				ExportedAuthorization auth;
				if (hop < 3)
				{
					try
						auth = _conn.exportAuthorization(e.targetDc);
					catch (RpcError)
					{}
				}
				_switchDc(e.targetDc, auth);
			}
		}
		throw new ClientException("too many DC migrations");
	}

	/// Feeds updates and difference results into the update tracker.
	void pump(Duration timeout = Duration.zero) @safe
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		_conn.pump(timeout);
		foreach (raw; _conn.takeUpdates())
			_tracker.onUpdate(raw);
		if (_tracker.needsDifference)
			_syncDifference();
	}

	/// Decoded events accumulated since the previous call.
	UpdateInfo[] takeEvents() @safe
	{
		return _tracker.takeEvents();
	}

	/// State for the application to encrypt and persist.
	SessionState exportState(long userId = 0) const @safe
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		return _conn.exportState(_activeDc, userId);
	}

	/// Logs in with a bot token via `auth.importBotAuthorization`.
	ubyte[] importBotAuthorization(string botToken) @blocking
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		return invoke(encodeAuthImportBotAuthorization(_options.config.apiId,
			botToken, _options.config.apiHash));
	}

	/// Completes 2FA via account.getPassword + SRP + auth.checkPassword.
	ubyte[] checkPassword(string cloudPassword) @blocking
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		auto info = parseAccountPassword(invoke(encodeAccountGetPassword()));
		if (environment.get("TG_DEBUG_SRP").length > 0)
		{
			import std.digest: toHexString;
			import tgng.mtp.crypto: sha256;
			import std.stdio: stderr;
			stderr.writeln("SRP g=", info.algo.g, " srp_id=", info.srpId,
				" salt1=", toHexString(sha256(info.algo.salt1)[])[0 .. 16],
				" salt2=", toHexString(sha256(info.algo.salt2)[])[0 .. 16],
				" B=", toHexString(sha256(info.srpB)[])[0 .. 16],
				" p=", toHexString(sha256(info.algo.p)[])[0 .. 16]);
		}
		enforce!ClientException(info.srpB.length > 0, "2FA password is not set");
		return invoke(computeCheckPassword(cloudPassword, info));
	}

	/// Requests a login token for QR login (`auth.exportLoginToken`).
	LoginTokenResult requestLoginToken() @blocking
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		return decodeLoginToken(invoke(encodeAuthExportLoginToken(
			_options.config.apiId, _options.config.apiHash)));
	}

	/// Imports a login token on the DC from `loginTokenMigrateTo`.
	LoginTokenResult importLoginToken(const(ubyte)[] token) @blocking
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		return decodeLoginToken(invoke(encodeAuthImportLoginToken(token)));
	}

	/// Polls QR login until accepted; `onQr` receives the `tg://login?token=...` URL
	/// each time a new token is issued (about every 30 seconds).
	void waitForLoginToken(void delegate(string) onQr, Duration timeout = 10.minutes) @blocking
	{
		auto deadline = MonoTime.currTime + timeout;
		const(ubyte)[] lastToken;
		while (MonoTime.currTime < deadline)
		{
			enforce!ClientException(connected, "MtpClient is not connected");
			auto res = requestLoginToken();
			final switch (res.kind)
			{
			case LoginTokenResult.Kind.token:
				if (onQr !is null && res.token != lastToken)
				{
					lastToken = res.token.dup;
					onQr(("tg://login?token=" ~ Base64URL.encode(res.token)).idup);
				}
				Thread.sleep(2.seconds);
				break;
			case LoginTokenResult.Kind.migrateTo:
				ExportedAuthorization emptyAuth;
				_switchDc(res.dcId, emptyAuth);
				auto imported = importLoginToken(res.token);
				enforce!ClientException(imported.kind == LoginTokenResult.Kind.success,
					"login token import did not succeed");
				return;
			case LoginTokenResult.Kind.success:
				return;
			}
		}
		throw new ClientException("QR login timed out");
	}

	/// Initializes the update tracker with `updates.getState` (call after login).
	void syncUpdates() @blocking
	{
		enforce!ClientException(connected, "MtpClient is not connected");
		auto state = decodeUpdatesState(invoke(encodeUpdatesGetState()));
		_tracker.reset(state);
	}

	/// Updates the current `pts`/`qts`/`seq` state in the tracker.
	void resetUpdates(UpdatesState state) @safe
	{
		_tracker.reset(state);
	}

	void close() @safe
	{
		if (_conn !is null)
			_conn.close();
	}

	private void _openConnection(int dcId, bool resume) @blocking
	{
		auto framed = _mtproxy.host.length > 0
			? connectMtproto(_mtproxy.host, _mtproxy.port,
				_options.socksHost, _options.socksPort, null, null,
				_mtproxy.padded ? ObfuscatedTransport.paddedIntermediate : ObfuscatedTransport.abridged,
				_mtproxy.padded ? FramingKind.paddedIntermediate : FramingKind.abridged,
				cast(short) dcId, _options.connectTimeout, _options.readTimeout,
				_mtproxy.secret[])
			: connectMtproto(_dcHost(dcId), _dcPort(dcId),
				_options.socksHost, _options.socksPort, null, null,
				ObfuscatedTransport.intermediate, FramingKind.intermediate,
				cast(short) dcId, _options.connectTimeout, _options.readTimeout);

		auto transport = new HandshakeTransport(framed);
		if (resume)
		{
			_conn = new MtpConnection(transport, _options.state);
		}
		else
		{
			auto result = performHandshake(transport, knownPublicKeys(), dcId);
			_conn = new MtpConnection(transport, result.authKey, cast(long) result.authKeyId,
				result.serverSalt, result.timeOffset);
		}
		_conn.operationTimeout = _options.operationTimeout;
		_activeDc = dcId;
	}

	private void _fetchConfig() @safe
	{
		auto body = _conn.invoke(envelope(encodeHelpGetConfig()));
		auto info = parseConfig(body);
		_dcOptions = info.dcOptions;
	}

	private void _switchDc(int dcId, const ref ExportedAuthorization auth) @blocking
	{
		if (_conn !is null)
			_conn.close();
		_openConnection(dcId, false);
		_fetchConfig();
		if (auth.id != 0 && auth.bytes.length > 0)
			_conn.invoke(envelope(encodeAuthImportAuthorization(auth.id, auth.bytes)));
	}

	private static immutable string[string] fallbackDcHosts = [
		"1": "149.154.175.53", "2": "149.154.167.51", "3": "149.154.175.100",
		"4": "149.154.167.91", "5": "91.108.56.130",
	];

	private string _dcHost(int dcId) const @safe
	{
		auto opt = selectDcOption(_dcOptions, dcId);
		if (opt.id != 0)
			return opt.ipAddress;
		import std.conv: to;
		return fallbackDcHosts.get(dcId.to!string, "149.154.167.50");
	}

	private ushort _dcPort(int dcId) const @safe
	{
		auto opt = selectDcOption(_dcOptions, dcId);
		return opt.id != 0 ? opt.port : cast(ushort) 443;
	}

	private void _syncDifference() @safe
	{
		foreach (_; 0 .. 8)
		{
			if (_tracker.needsFullResync)
			{
				auto state = decodeUpdatesState(_conn.invoke(envelope(encodeUpdatesGetState())));
				_tracker.reset(state);
			}
			auto diff = _conn.invoke(envelope(_tracker.differenceQuery()));
			_tracker.onDifference(diff);
			if (!_tracker.needsDifference)
				return;
		}
	}
}
