/// MTProto obfuscated2 transport wrapper.
///
/// Wraps a `ConnectionStream` so that all traffic looks like random noise:
/// a 64-byte header seeds two AES-256-CTR keystreams, and every byte after
/// the header is XORed with them.
module tgng.mtp.obfuscated;

import vibe.core.stream: ConnectionStream, IOMode, blocking;

import tgng.mtp.crypto: AesCtr, randomBytes, sha256;

import core.time: Duration;
import std.bitmanip: nativeToLittleEndian;
import std.exception: enforce;

@safe:

private enum HeaderSize = 64;
private enum KeyOffset = 8;
private enum KeySize = 32;
private enum IvOffset = 40;
private enum IvSize = 16;
private enum TransportOffset = 56;

/// Transport flavour encoded in the obfuscated2 header.
enum ObfuscatedTransport
{
	abridged,
	intermediate,
	full,
	/// Padded intermediate (`0xdddddddd`), used by MTProto proxy secrets.
	paddedIntermediate,
}

/// Stream wrapper that applies the obfuscated2 layer.
///
/// The handshake sends a single 64-byte header, half of which is plain
/// random material used only to seed the two AES-CTR keystreams; after
/// that every byte on the wire is keystream-applied.
final class ObfuscatedStream: ConnectionStream
{
	private
	{
		ConnectionStream _inner;
		AesCtr _enc;
		AesCtr _dec;
		ubyte[] _pending;
		size_t _pendingOffset;
		ubyte[16] _secret;
		bool _hasSecret;
	}

	/// Wraps `inner` and performs the obfuscated2 handshake.
	this(ConnectionStream inner, ObfuscatedTransport transport = ObfuscatedTransport.abridged, short dcId = 0)
	{
		_start(inner, transport, dcId);
	}

	/// Wraps `inner` for an MTProto proxy with a 16-byte secret.
	this(ConnectionStream inner, const(ubyte)[] secret,
		ObfuscatedTransport transport = ObfuscatedTransport.paddedIntermediate, short dcId = 0) @safe
	{
		enforce(secret.length == 16, "MTProxy secret must be 16 bytes");
		_secret[] = secret[];
		_hasSecret = true;
		_start(inner, transport, dcId);
	}

	private void _start(ConnectionStream inner, ObfuscatedTransport transport, short dcId) @safe
	{
		ubyte[HeaderSize] header;
		_makeHeader(header, transport, dcId);

		auto wire = _configure(inner, header);
		_inner.write(wire, IOMode.all);
		_inner.flush();
	}

	/// Sets up both keystreams and returns the wire header: plain bytes 0..56,
	/// encrypted bytes 56..64 (the transport marker is hidden this way).
	private ubyte[] _configure(ConnectionStream inner, const ref ubyte[HeaderSize] localHeader) @safe
	{
		_inner = inner;
		_pending = null;
		_pendingOffset = 0;

		auto source = localHeader[8 .. 56];
		ubyte[32] encKey;
		if (_hasSecret)
			encKey = sha256(localHeader[KeyOffset .. KeyOffset + KeySize] ~ _secret[]);
		else
			encKey[] = source[0 .. KeySize];
		_enc.init(encKey[], localHeader[IvOffset .. IvOffset + IvSize]);

		// The peer decrypts with the reversed header, so we do the same.
		auto rev = _reverseHeader(localHeader);
		auto revSource = rev[8 .. 56];
		ubyte[32] decKey;
		if (_hasSecret)
			decKey = sha256(revSource[0 .. KeySize] ~ _secret[]);
		else
			decKey[] = revSource[0 .. KeySize];
		_dec.init(decKey[], rev[IvOffset .. IvOffset + IvSize]);

		auto wire = localHeader[].dup;
		_enc.apply(wire);
		wire[0 .. TransportOffset] = localHeader[0 .. TransportOffset];
		return wire;
	}

	@property bool connected() const { return _inner.connected; }

	void close() @blocking
	{
		_enc.destroy();
		_dec.destroy();
		_inner.close();
	}

	bool waitForData(Duration timeout = Duration.max) @blocking
	{
		if (_pendingOffset < _pending.length) return true;
		return _inner.waitForData(timeout);
	}

	@property bool empty() @blocking
	{
		if (_pendingOffset < _pending.length) return false;
		return _inner.empty;
	}

	@property ulong leastSize() @blocking
	{
		if (_pendingOffset < _pending.length) return _pending.length - _pendingOffset;
		return _inner.leastSize;
	}

	@property bool dataAvailableForRead()
	{
		return _pendingOffset < _pending.length || _inner.dataAvailableForRead;
	}

	const(ubyte)[] peek()
	{
		if (_pendingOffset < _pending.length)
			return _pending[_pendingOffset .. $];
		return null;
	}

	size_t read(scope ubyte[] dst, IOMode mode) @blocking
	{
		if (_pendingOffset < _pending.length) {
			auto n = dst.length < _pending.length - _pendingOffset
				? dst.length : _pending.length - _pendingOffset;
			dst[0 .. n] = _pending[_pendingOffset .. _pendingOffset + n];
			_pendingOffset += n;
			if (n == dst.length || mode == IOMode.once) return n;
		}

		auto n = _inner.read(dst, mode);
		if (n == 0) return 0;
		_dec.apply(dst[0 .. n]);
		return n;
	}

	size_t write(scope const(ubyte)[] bytes, IOMode mode) @blocking
	{
		enforce(mode == IOMode.all, "ObfuscatedStream supports only IOMode.all for writes.");
		auto encrypted = new ubyte[bytes.length];
		encrypted[] = bytes;
		_enc.apply(encrypted);
		return _inner.write(encrypted, IOMode.all);
	}

	void flush() @blocking { _inner.flush(); }
	void finalize() @blocking { _inner.finalize(); }

	private static void _makeHeader(ref ubyte[HeaderSize] header, ObfuscatedTransport transport, short dcId = 0) @trusted
	{
		do {
			randomBytes(header[]);
		} while (header[0] == 0xef
			|| (header[4] == 0 && header[5] == 0 && header[6] == 0 && header[7] == 0));

		final switch (transport) {
			case ObfuscatedTransport.abridged:
				// The spec pads short identifiers to four bytes: 0xef => 0xefefefef.
				header[TransportOffset .. TransportOffset + 4] = 0xef;
				break;
			case ObfuscatedTransport.intermediate:
				header[TransportOffset] = 0xee;
				header[TransportOffset + 1] = 0xee;
				header[TransportOffset + 2] = 0xee;
				header[TransportOffset + 3] = 0xee;
				break;
			case ObfuscatedTransport.full:
				foreach (i; 0 .. 8)
					header[TransportOffset + i] = 0xee;
				break;
			case ObfuscatedTransport.paddedIntermediate:
				header[TransportOffset .. TransportOffset + 4] = 0xdd;
				break;
		}

		if (dcId != 0)
			header[TransportOffset + 4 .. TransportOffset + 6] = nativeToLittleEndian(dcId)[];
	}

	private static ubyte[HeaderSize] _reverseHeader(const ref ubyte[HeaderSize] header)
	{
		ubyte[HeaderSize] reversed = void;
		foreach (i; 0 .. HeaderSize)
			reversed[i] = header[HeaderSize - 1 - i];
		return reversed;
	}
}

@safe unittest // the transport marker occupies the documented header offsets
{
	foreach (transport; [ObfuscatedTransport.abridged, ObfuscatedTransport.intermediate,
		ObfuscatedTransport.full]) {
		ubyte[HeaderSize] header;
		ObfuscatedStream._makeHeader(header, transport);

		enforce(header[0] != 0xef, "the first byte must not collide with the abridged marker");
		final switch (transport) {
			case ObfuscatedTransport.abridged:
				enforce(header[TransportOffset .. TransportOffset + 4] == [0xef, 0xef, 0xef, 0xef],
					"abridged marker");
				break;
			case ObfuscatedTransport.intermediate:
				enforce(header[TransportOffset .. TransportOffset + 4] == [0xee, 0xee, 0xee, 0xee],
					"intermediate marker");
				break;
			case ObfuscatedTransport.full:
				enforce(header[TransportOffset .. TransportOffset + 8] == [0xee, 0xee, 0xee, 0xee, 0xee, 0xee, 0xee, 0xee],
					"full marker");
				break;
			case ObfuscatedTransport.paddedIntermediate:
				enforce(header[TransportOffset .. TransportOffset + 4] == [0xdd, 0xdd, 0xdd, 0xdd],
					"padded intermediate marker");
				break;
		}
	}
}

@safe unittest // secret mode hides the 0xdddddddd marker and derives keys from the secret
{
	import tgng.mtp.crypto: AesCtr, sha256;

	ubyte[16] secret;
	foreach (i; 0 .. 16)
		secret[i] = cast(ubyte) (i + 1);
	auto sink = new LoopbackStream();
	auto stream = new ObfuscatedStream(sink, secret[], ObfuscatedTransport.paddedIntermediate, 2);
	scope(exit) stream.close();

	auto wire = sink.output;
	enforce(wire.length == 64, "64-byte header");
	enforce(wire[0] != 0xef, "first byte is not the abridged marker");
	enforce(wire[56 .. 60] != [0xdd, 0xdd, 0xdd, 0xdd], "transport marker is hidden");

	// The proxy decrypts the hidden marker with the key derived from the
	// plaintext part of the header plus the secret.
	auto key = sha256(wire[8 .. 40] ~ secret[]);
	auto iv = wire[40 .. 56].idup;
	AesCtr dec;
	dec.init(key[], iv);
	auto skip = new ubyte[TransportOffset];
	dec.apply(skip);
	auto tail = wire[56 .. 64].dup;
	dec.apply(tail);
	enforce(tail[0 .. 4] == [0xdd, 0xdd, 0xdd, 0xdd], "padded intermediate marker");
	enforce(tail[4 .. 6] == [2, 0], "dc id");

	// Subsequent payload bytes continue the same CTR keystream from offset 64.
	auto payload = new ubyte[32];
	foreach (i; 0 .. 32)
		payload[i] = cast(ubyte) (i + 1);
	auto copy = payload.dup;
	stream.write(copy, IOMode.all);
	auto sent = sink.output[64 .. $].dup;
	dec.apply(sent);
	enforce(sent == payload, "payload uses the spec CTR keystream");
}

@safe unittest // _makeHeader rejects headers that could be mistaken for a frame prefix
{
	foreach (_; 0 .. 8) {
		ubyte[HeaderSize] header;
		ObfuscatedStream._makeHeader(header, ObfuscatedTransport.abridged);
		// `header[4 .. 8]` must not be an all-zero prefix, and `header[0]` is never 0xef.
		enforce(header[0] != 0xef, "rejected first byte");
		enforce(!(header[4] == 0 && header[5] == 0 && header[6] == 0 && header[7] == 0),
			"rejected all-zero length prefix");
	}
}

@safe unittest // _reverseHeader inverts byte order
{
	ubyte[HeaderSize] header;
	foreach (i; 0 .. HeaderSize) header[i] = cast(ubyte) i;
	auto reversed = ObfuscatedStream._reverseHeader(header);
	foreach (i; 0 .. HeaderSize)
		enforce(reversed[i] == cast(ubyte) (HeaderSize - 1 - i), "reversed byte order");
}

@safe unittest // write rejects IOMode.once, matching the whole-message contract
{
	auto wire = new LoopbackStream();
	auto stream = new ObfuscatedStream(wire);
	scope(exit) stream.close();

	bool thrown;
	try
		stream.write([1, 2, 3, 4], IOMode.once);
	catch (Exception)
		thrown = true;
	enforce(thrown, "ObfuscatedStream must reject IOMode.once on writes");
}

/// One-ended in-memory stream. Writes append to `output`; reads consume
/// `input`, which may be handed in from another instance to link the ends.
private final class LoopbackStream: ConnectionStream
{
	private ubyte[] _input;
	private size_t _offset;
	private ubyte[] _output;

	this(ubyte[] input = null)
	{
		_input = input;
	}

	@property ubyte[] output() { return _output; }

	@property bool connected() const { return true; }

	void close() @blocking {}

	bool waitForData(Duration timeout = Duration.max) @blocking
	{
		return _offset < _input.length;
	}

	@property bool empty() @blocking { return _offset >= _input.length; }

	@property ulong leastSize() @blocking { return _input.length - _offset; }

	@property bool dataAvailableForRead() { return _offset < _input.length; }

	const(ubyte)[] peek() { return _input[_offset .. $]; }

	size_t read(scope ubyte[] dst, IOMode mode) @blocking
	{
		auto avail = _input.length - _offset;
		auto n = dst.length < avail ? dst.length : avail;
		enforce(n > 0 || mode != IOMode.all, "LoopbackStream is out of data.");
		dst[0 .. n] = _input[_offset .. _offset + n];
		_offset += n;
		return n;
	}

	size_t write(scope const(ubyte)[] bytes, IOMode mode) @blocking
	{
		enforce(mode == IOMode.all, "LoopbackStream supports only IOMode.all for writes.");
		_output ~= bytes;
		return bytes.length;
	}

	void flush() @blocking {}
	void finalize() @blocking {}
}
