/// Parsing of DC options from `help.getConfig`, `updateDcOptions` and
/// `help.configSimple` (`telegram_api.tl`).
module tgng.mtp.dcoptions;

import tgng.mtp.tl: TlReader;

import std.array: Appender;
import std.exception: enforce;
import std.string: split;

/// Raised on malformed DC option TL data.
class DcOptionsException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

enum uint configId = 0xcc1a241e;
enum uint dcOptionId = 0x18b7a10d;
enum uint updateDcOptionsId = 0x8e5e9873;
enum uint configSimpleId = 0x5a592a6c;
enum uint accessPointRuleId = 0x4679b65f;
enum uint ipPortId = 0xd433ad73;
enum uint ipPortSecretId = 0x37982646;
enum uint vectorId = 0x1cb5c415;

/// One data center endpoint.
struct DcOption
{
	int id;
	string ipAddress;
	ushort port;
	bool ipv6;
	bool mediaOnly;
	bool tcpoOnly;
	bool cdn;
	bool isStatic;
	bool thisPortOnly;
}

/// Decoded `help.getConfig` result.
struct ConfigInfo
{
	int thisDc;
	bool testMode;
	bool forceTryIpv6;
	DcOption[] dcOptions;
}

/// Decodes `config#cc1a241e` and extracts its `dc_options` vector.
ConfigInfo parseConfig(const(ubyte)[] body) @safe
{
	auto r = TlReader(body);
	enforce!DcOptionsException(r.readConstructor() == configId, "not a config");
	immutable flags = cast(uint) r.readInt();
	r.readInt(); // date
	r.readInt(); // expires
	ConfigInfo info;
	info.testMode = r.readInt() != 0;
	info.thisDc = r.readInt();
	info.forceTryIpv6 = (flags & (1 << 14)) != 0;
	info.dcOptions = _readOptionVector(r);
	return info;
}

/// Decodes `updateDcOptions#8e5e9873` (a bare update body).
DcOption[] parseUpdateDcOptions(const(ubyte)[] body) @safe
{
	auto r = TlReader(body);
	enforce!DcOptionsException(r.readConstructor() == updateDcOptionsId,
		"not an updateDcOptions");
	return _readOptionVector(r);
}

/// Decodes `help.configSimple#5a592a6c` into DC options from its access rules.
DcOption[] parseConfigSimple(const(ubyte)[] body) @safe
{
	auto r = TlReader(body);
	enforce!DcOptionsException(r.readConstructor() == configSimpleId,
		"not a help.configSimple");
	r.readInt(); // date
	r.readInt(); // expires
	enforce!DcOptionsException(r.readConstructor() == vectorId,
		"configSimple without rules vector");
	immutable count = r.readInt();
	enforce!DcOptionsException(count >= 0, "negative rules count");
	DcOption[] result;
	foreach (_; 0 .. count)
	{
		enforce!DcOptionsException(r.readConstructor() == accessPointRuleId,
			"not an accessPointRule");
		r.readBytes(); // phone_prefix_rules
		immutable dcId = r.readInt();
		enforce!DcOptionsException(r.readConstructor() == vectorId,
			"rule without ips vector");
		immutable ipCount = r.readInt();
		enforce!DcOptionsException(ipCount >= 0, "negative ips count");
		foreach (__; 0 .. ipCount)
		{
			immutable id = r.readConstructor();
			enforce!DcOptionsException(id == ipPortId || id == ipPortSecretId,
				"not an ipPort");
			ubyte[4] ip = r.readBytes();
			DcOption opt;
			opt.id = dcId;
			opt.ipAddress = _ipv4String(ip);
			opt.port = cast(ushort) r.readInt();
			if (id == ipPortSecretId)
				r.readBytes(); // secret
			result ~= opt;
		}
	}
	return result;
}

/// Selects the best non-CDN, non-media option for `dcId` and IP version;
/// returns an empty `DcOption` (id 0) when none matches.
DcOption selectDcOption(const(DcOption)[] options, int dcId,
	bool preferIpv6 = false) @safe
{
	foreach (wantV6; [preferIpv6, !preferIpv6])
	{
		foreach (ref opt; options)
			if (opt.id == dcId && !opt.mediaOnly && !opt.cdn
				&& opt.ipv6 == wantV6)
				return opt;
	}
	return DcOption.init;
}

private DcOption[] _readOptionVector(ref TlReader r) @safe
{
	enforce!DcOptionsException(r.readConstructor() == vectorId,
		"dc_options without vector constructor");
	immutable count = r.readInt();
	enforce!DcOptionsException(count >= 0, "negative dc_options count");
	DcOption[] options;
	options.reserve(cast(size_t) count);
	foreach (_; 0 .. count)
		options ~= _readOption(r);
	return options;
}

private DcOption _readOption(ref TlReader r) @safe
{
	enforce!DcOptionsException(r.readConstructor() == dcOptionId, "not a dcOption");
	immutable flags = cast(uint) r.readInt();
	DcOption opt;
	opt.ipv6 = (flags & (1 << 0)) != 0;
	opt.mediaOnly = (flags & (1 << 1)) != 0;
	opt.tcpoOnly = (flags & (1 << 2)) != 0;
	opt.cdn = (flags & (1 << 3)) != 0;
	opt.isStatic = (flags & (1 << 4)) != 0;
	opt.thisPortOnly = (flags & (1 << 5)) != 0;
	opt.id = r.readInt();
	opt.ipAddress = cast(string) r.readBytes().idup;
	opt.port = cast(ushort) r.readInt();
	if ((flags & (1 << 10)) != 0)
		r.readBytes(); // secret
	return opt;
}

private string _ipv4String(ubyte[4] ip) @safe pure nothrow
{
	import std.conv: to;
	return ip[0].to!string ~ "." ~ ip[1].to!string ~ "."
		~ ip[2].to!string ~ "." ~ ip[3].to!string;
}

@safe unittest // config#cc1a241e with one IPv4 and one IPv6 option
{
	import std.bitmanip: nativeToLittleEndian;

	auto w = new Appender!(ubyte[])();
	void putInt(int v) { w.put(nativeToLittleEndian(v)[]); }
	void putStr(string s)
	{
		enforce(s.length < 254);
		w.put(cast(ubyte) s.length);
		w.put(cast(const(ubyte)[]) s);
		size_t pad = (1 + s.length + 3) & ~cast(size_t) 3;
		w.put(new ubyte[pad - 1 - s.length]);
	}
	putInt(cast(int) configId); // config
	putInt(1 << 14);           // force_try_ipv6
	putInt(1_700_000_000);     // date
	putInt(3600);              // expires
	putInt(cast(int) 0x997275b5); // boolTrue
	putInt(2);                 // this_dc
	putInt(cast(int) vectorId);
	putInt(2);
	// dcOption: ipv4, id=2
	putInt(cast(int) dcOptionId);
	putInt(0);
	putInt(2);
	putStr("149.154.167.51");
	putInt(443);
	// dcOption: ipv6, id=2
	putInt(cast(int) dcOptionId);
	putInt(1);
	putInt(2);
	putStr("2001:67c:4e8:f002::a");
	putInt(443);

	auto info = parseConfig(w.data);
	enforce(info.thisDc == 2 && info.testMode && info.forceTryIpv6, "config header");
	enforce(info.dcOptions.length == 2, "two dc options");
	auto opt = selectDcOption(info.dcOptions, 2, false);
	enforce(opt.id == 2 && opt.ipAddress == "149.154.167.51" && opt.port == 443,
		"IPv4 option selected");
	auto v6 = selectDcOption(info.dcOptions, 2, true);
	enforce(v6.id == 2 && v6.ipv6, "IPv6 option selected");
}

@safe unittest // updateDcOptions with a CDN entry skipped by selectDcOption
{
	import std.bitmanip: nativeToLittleEndian;

	auto w = new Appender!(ubyte[])();
	void putInt(int v) { w.put(nativeToLittleEndian(v)[]); }
	void putStr(string s)
	{
		w.put(cast(ubyte) s.length);
		w.put(cast(const(ubyte)[]) s);
		size_t pad = (1 + s.length + 3) & ~cast(size_t) 3;
		w.put(new ubyte[pad - 1 - s.length]);
	}
	putInt(cast(int) updateDcOptionsId);
	putInt(cast(int) vectorId);
	putInt(1);
	putInt(cast(int) dcOptionId);
	putInt(1 << 3); // cdn
	putInt(5);
	putStr("149.154.175.100");
	putInt(443);

	auto options = parseUpdateDcOptions(w.data);
	enforce(options.length == 1 && options[0].cdn && options[0].id == 5, "cdn option parsed");
	enforce(selectDcOption(options, 5).id == 0, "cdn is not selected for main DC");
}

@safe unittest // help.configSimple access point rules
{
	import std.bitmanip: nativeToLittleEndian;

	auto w = new Appender!(ubyte[])();
	void putInt(int v) { w.put(nativeToLittleEndian(v)[]); }
	void putStr(string s)
	{
		w.put(cast(ubyte) s.length);
		w.put(cast(const(ubyte)[]) s);
		size_t pad = (1 + s.length + 3) & ~cast(size_t) 3;
		w.put(new ubyte[pad - 1 - s.length]);
	}
	putInt(cast(int) configSimpleId);
	putInt(1_700_000_000);
	putInt(3600);
	putInt(cast(int) vectorId);
	putInt(1);
	putInt(cast(int) accessPointRuleId);
	putStr(""); // phone_prefix_rules
	putInt(2);  // dc_id
	putInt(cast(int) vectorId);
	putInt(1);
	putInt(cast(int) ipPortId);
	putStr("\x95\x9a\xa7\x33"); // 149.154.167.51
	putInt(443);

	auto options = parseConfigSimple(w.data);
	enforce(options.length == 1 && options[0].ipAddress == "149.154.167.51"
		&& options[0].port == 443 && options[0].id == 2, "configSimple option");
}
