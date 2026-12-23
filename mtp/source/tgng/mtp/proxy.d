/// Parsing of MTProto proxy links and secrets (`t.me/proxy?...`).
///
/// Reference: Telegram Desktop `mtproto/mtproto_proxy_data.cpp` and
/// `mtproto/connection_tcp.cpp` (`TcpConnection::Protocol::Create`).
module tgng.mtp.proxy;

import std.algorithm: all;
import std.array: split;
import std.base64: Base64URL;
import std.conv: to;
import std.exception: enforce;
import std.string: indexOf;

/// Raised on a malformed proxy link or secret.
class ProxyException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

/// Decoded MTProto proxy link.
struct MtproxyLink
{
	string host;
	ushort port;
	/// 16-byte key extracted from `ee`/`dd`/plain secret.
	ubyte[16] secret;
	/// True for `ee` / `dd` secrets, which use padded intermediate framing.
	bool padded;
}

/// Decodes a proxy secret from hex or base64url into a 16-byte key.
ubyte[16] decodeMtproxySecret(string password) @safe
{
	enforce!ProxyException(password.length >= 32, "proxy secret is too short");
	ubyte[] raw;
	if (password.all!(c => isHexDigit(c)))
	{
		enforce!ProxyException(password.length % 2 == 0, "odd hex secret length");
		raw = new ubyte[password.length / 2];
		foreach (i; 0 .. raw.length)
			raw[i] = cast(ubyte) ((hexValue(password[2 * i]) << 4)
				| hexValue(password[2 * i + 1]));
	}
	else
	{
		enforce!ProxyException(password.length % 4 != 1,
			"invalid base64url secret length");
		auto cleaned = password;
		while (cleaned.length > 0 && cleaned[$ - 1] == '=')
			cleaned = cleaned[0 .. $ - 1];
		enforce!ProxyException(cleaned.all!(c => isBase64UrlChar(c)),
			"invalid characters in proxy secret");
		while (cleaned.length % 4 != 0)
			cleaned ~= '=';
		raw = cast(ubyte[]) Base64URL.decode(cleaned).dup;
	}

	ubyte[16] key;
	if (raw.length == 16)
	{
		key[] = raw[];
		return key;
	}
	enforce!ProxyException(raw.length >= 17, "unsupported proxy secret size");
	if (raw[0] == 0xdd)
	{
		enforce!ProxyException(raw.length == 17, "dd secret must be 17 bytes");
		key[] = raw[1 .. 17];
		return key;
	}
	enforce!ProxyException(raw[0] == 0xee && raw.length >= 21,
		"unsupported proxy secret prefix");
	key[] = raw[1 .. 17];
	return key;
}

/// Parses `https://t.me/proxy?server=...&port=...&secret=...` or `tg://proxy?...`.
MtproxyLink parseMtproxyLink(string url) @safe
{
	immutable queryAt = url.indexOf('?');
	enforce!ProxyException(queryAt >= 0, "proxy link without query");
	string host;
	ushort port;
	string password;
	foreach (part; url[queryAt + 1 .. $].split('&'))
	{
		immutable eq = part.indexOf('=');
		if (eq < 0)
			continue;
		immutable name = part[0 .. eq];
		immutable value = part[eq + 1 .. $];
		if (name == "server")
			host = value;
		else if (name == "port")
			port = value.to!ushort;
		else if (name == "secret")
			password = value;
	}
	enforce!ProxyException(host.length > 0 && port != 0 && password.length > 0,
		"proxy link missing server, port or secret");
	MtproxyLink link;
	link.host = host;
	link.port = port;
	link.secret = decodeMtproxySecret(password);
	link.padded = true;
	return link;
}

private bool isHexDigit(dchar c) @safe pure nothrow
{
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

private ubyte hexValue(char c) @safe pure nothrow
{
	if (c >= '0' && c <= '9')
		return cast(ubyte) (c - '0');
	if (c >= 'a' && c <= 'f')
		return cast(ubyte) (c - 'a' + 10);
	return cast(ubyte) (c - 'A' + 10);
}

private bool isBase64UrlChar(dchar c) @safe pure nothrow
{
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		|| (c >= '0' && c <= '9') || c == '_' || c == '-';
}

@safe unittest // plain 16-byte hex secret
{
	auto key = decodeMtproxySecret("000102030405060708090a0b0c0d0e0f");
	enforce(key == cast(ubyte[16]) [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
		"plain secret is decoded");
}

@safe unittest // dd-prefixed padded secret
{
	auto key = decodeMtproxySecret("dd000102030405060708090a0b0c0d0e0f");
	enforce(key[0] == 0 && key[15] == 15, "dd prefix and domain suffix are stripped");
}

@safe unittest // ee-prefixed secret with domain tag
{
	immutable domainHex = "6578616d706c652e636f6d"; // example.com
	auto key = decodeMtproxySecret("ee000102030405060708090a0b0c0d0e0f" ~ domainHex);
	enforce(key[0] == 0 && key[15] == 15, "ee prefix and domain tag are stripped");
}

@safe unittest // base64url secret from a t.me/proxy link
{
	import std.base64: Base64URL;
	auto raw = cast(ubyte[]) "\xee\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f".dup;
	raw ~= cast(const(ubyte)[]) "example.com";
	immutable secret = Base64URL.encode(raw);
	auto link = parseMtproxyLink("https://t.me/proxy?server=proxy.example&port=443&secret=" ~ secret);
	enforce(link.host == "proxy.example" && link.port == 443, "link host and port");
	enforce(link.padded, "ee secret uses padded framing");
	enforce(link.secret[0] == 0 && link.secret[15] == 15, "base64url secret is decoded");
}

@safe unittest // malformed secrets are rejected
{
	bool rejected;
	try
		decodeMtproxySecret("11223344");
	catch (ProxyException)
		rejected = true;
	enforce(rejected, "short secret is rejected");

	rejected = false;
	try
		decodeMtproxySecret("aa000102030405060708090a0b0c0d0e0f");
	catch (ProxyException)
		rejected = true;
	enforce(rejected, "unknown prefix is rejected");
}
