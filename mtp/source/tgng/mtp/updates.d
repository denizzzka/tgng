/// Update state machine: pts/qts/seq tracking and difference recovery.
module tgng.mtp.updates;

import tgng.mtp.api: UpdatesState, encodeUpdatesGetDifference,
	updatesDifferenceId, updatesDifferenceEmptyId, updatesDifferenceSliceId,
	updatesStateId;
import tgng.mtp.objects: UpdateInfo, decodeUpdate, decodeUpdates;
import tgng.mtp.tl: TlWriter;
import tgng.mtp.tlwalk: TlWalker;

import std.exception: enforce;

enum uint updatesDifferenceTooLongId = 0x4afe8f6d;
enum uint updatesChannelDifferenceEmptyId = 0x3e11affb;
enum uint updatesChannelDifferenceTooLongId = 0xa4bcc6fe;
enum uint updatesChannelDifferenceId = 0x2064674e;
enum uint inputChannelId = 0xaf3b65c0;
enum uint channelMessagesFilterEmptyId = 0x94d42ee7;

/// Raised on malformed update/difference data.
class UpdateTrackerException: Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
	{
		super(msg, file, line);
	}
}

/// Tracks common and per-channel update counters.
final class UpdateTracker
{
	private
	{
		UpdatesState _state;
		int[int] _channelPts;
		bool[int] _channelTooLong;
		bool _needsDifference;
		UpdateInfo[] _events;
	}

	this(UpdatesState initial = UpdatesState.init) @safe
	{
		_state = initial;
	}

	@property const(UpdatesState) state() const @safe pure nothrow { return _state; }
	@property bool needsDifference() const @safe pure nothrow { return _needsDifference; }
	@property bool needsFullResync() const @safe pure nothrow { return _state.pts == 0; }

	/// Starts from a fresh `updates.getState` answer.
	void reset(UpdatesState state) @safe
	{
		_state = state;
		_needsDifference = false;
	}

	/// Consumes one raw update container (`updates`, `updateShort`, `updatesTooLong`).
	void onUpdate(const(ubyte)[] body) @safe
	{
		auto info = decodeUpdates(body);
		if (info.tooLong)
		{
			_needsDifference = true;
			return;
		}
		foreach (ref u; info.updates)
		{
			if (u.pts != 0)
				_state.pts += u.ptsCount;
			if (u.date > _state.date)
				_state.date = u.date;
			_events ~= u;
		}
		if (info.date > _state.date)
			_state.date = info.date;
		if (info.seq > _state.seq)
			_state.seq = info.seq;
	}

	/// Query for `updates.getDifference` from the current counters.
	ubyte[] differenceQuery() const @safe
	{
		return encodeUpdatesGetDifference(_state.pts, _state.date, _state.qts);
	}

	/// Consumes one `updates.Difference` answer.
	void onDifference(const(ubyte)[] body) @safe
	{
		auto w = TlWalker(body);
		immutable ctor = w.readUint();
		switch (ctor)
		{
		case updatesDifferenceEmptyId:
			_state.date = w.readInt();
			_state.seq = w.readInt();
			_needsDifference = false;
			return;
		case updatesDifferenceTooLongId:
			_state.pts = 0;
			_needsDifference = true;
			return;
		case updatesDifferenceId:
		case updatesDifferenceSliceId:
			immutable slice = ctor == updatesDifferenceSliceId;
			w.skipValue("Vector<Message>");
			w.skipValue("Vector<EncryptedMessage>");
			enforce!UpdateTrackerException(w.readUint() == 0x1cb5c415,
				"other_updates without vector");
			immutable count = w.readInt();
			enforce!UpdateTrackerException(count >= 0, "negative other_updates count");
			foreach (_; 0 .. count)
			{
				auto start = w.pos;
				w.skipObject();
				auto u = decodeUpdate(w.data[start .. w.pos]);
				if (u.pts != 0)
					_state.pts += u.ptsCount;
				_events ~= u;
			}
			w.skipValue("Vector<Chat>");
			w.skipValue("Vector<User>");
			enforce!UpdateTrackerException(w.readUint() == updatesStateId,
				"difference without updates.state");
			_state = UpdatesState(w.readInt(), w.readInt(), w.readInt(), w.readInt());
			_needsDifference = slice;
			return;
		default:
			throw new UpdateTrackerException("TL: not an updates.Difference");
		}
	}

	/// Query for `updates.getChannelDifference` on a channel peer.
	ubyte[] channelDifferenceQuery(long channelId, long accessHash, int limit = 100) const @safe
	{
		auto w = TlWriter();
		w.putConstructor(0x3173d78);
		w.putInt(0); // flags, no force
		w.putConstructor(inputChannelId);
		w.putLong(cast(ulong) channelId);
		w.putLong(cast(ulong) accessHash);
		w.putConstructor(channelMessagesFilterEmptyId);
		w.putInt(_channelPts.get(cast(int) channelId, 1));
		w.putInt(limit);
		return w.data;
	}

	/// Consumes `updates.ChannelDifference`; returns true when final.
	bool onChannelDifference(int channelId, const(ubyte)[] body) @safe
	{
		auto w = TlWalker(body);
		immutable ctor = w.readUint();
		switch (ctor)
		{
		case updatesChannelDifferenceEmptyId:
			immutable flags = w.readInt();
			immutable pts = w.readInt();
			if (pts > 0)
				_channelPts[channelId] = pts;
			return (flags & 1) != 0;
		case updatesChannelDifferenceTooLongId:
			_channelTooLong[channelId] = true;
			return (w.readInt() & 1) != 0;
		case updatesChannelDifferenceId:
			immutable flags = w.readInt();
			immutable pts = w.readInt();
			if (pts > 0)
				_channelPts[channelId] = pts;
			if ((flags & (1 << 1)) != 0)
				w.readInt(); // timeout
			w.skipValue("Vector<Message>");
			enforce!UpdateTrackerException(w.readUint() == 0x1cb5c415,
				"other_updates without vector");
			immutable count = w.readInt();
			enforce!UpdateTrackerException(count >= 0, "negative other_updates count");
			foreach (_; 0 .. count)
			{
				auto start = w.pos;
				w.skipObject();
				_events ~= decodeUpdate(w.data[start .. w.pos]);
			}
			w.skipValue("Vector<Chat>");
			w.skipValue("Vector<User>");
			return (flags & 1) != 0;
		default:
			throw new UpdateTrackerException("TL: not an updates.ChannelDifference");
		}
	}

	/// Takes decoded events accumulated so far.
	UpdateInfo[] takeEvents() @safe
	{
		auto result = _events;
		_events = null;
		return result;
	}
}

@safe unittest // updateShort advances pts by pts_count
{
	import std.bitmanip: nativeToLittleEndian;

	auto tracker = new UpdateTracker(UpdatesState(10, 0, 100, 1));
	auto body = new ubyte[4 + 4 + 4 + 4 + 4 + 4 + 4 + 4];
	body[0 .. 4] = nativeToLittleEndian(0x78d4dec1U)[]; // updateShort
	body[4 .. 8] = nativeToLittleEndian(0xa20db0e5U)[]; // updateDeleteMessages
	body[8 .. 12] = nativeToLittleEndian(0x1cb5c415U)[]; // vector<int>
	body[12 .. 16] = nativeToLittleEndian(1);
	body[16 .. 20] = nativeToLittleEndian(7);
	body[20 .. 24] = nativeToLittleEndian(20); // pts
	body[24 .. 28] = nativeToLittleEndian(2);  // pts_count
	body[28 .. 32] = nativeToLittleEndian(105); // date
	tracker.onUpdate(body);
	enforce(tracker.state.pts == 12 && tracker.state.date == 105, "pts and date advanced");
	auto events = tracker.takeEvents();
	enforce(events.length == 1 && events[0].deletedIds == [7], "delete event delivered");
}

@safe unittest // differenceEmpty updates date and seq
{
	import std.bitmanip: nativeToLittleEndian;

	auto tracker = new UpdateTracker(UpdatesState(10, 0, 100, 1));
	tracker.onDifference(nativeToLittleEndian(0x5d75a138U)[]
		~ nativeToLittleEndian(200) ~ nativeToLittleEndian(3));
	enforce(tracker.state.date == 200 && tracker.state.seq == 3 && !tracker.needsDifference,
		"differenceEmpty updates date and seq");
}

@safe unittest // differenceEmpty and differenceTooLong
{
	import std.bitmanip: nativeToLittleEndian;

	auto tracker = new UpdateTracker(UpdatesState(10, 1, 100, 1));
	tracker.onDifference(nativeToLittleEndian(updatesDifferenceTooLongId)[]
		~ nativeToLittleEndian(50));
	enforce(tracker.state.pts == 0 && tracker.needsDifference, "tooLong forces resync");
}

@safe unittest // channelDifferenceEmpty updates channel pts
{
	import std.bitmanip: nativeToLittleEndian;

	auto tracker = new UpdateTracker();
	auto body = nativeToLittleEndian(updatesChannelDifferenceEmptyId)[]
		~ nativeToLittleEndian(1) ~ nativeToLittleEndian(77);
	enforce(tracker.onChannelDifference(42, body), "empty final difference");
	auto query = tracker.channelDifferenceQuery(42, 99);
	enforce(query.length > 4 && query[4] == 0, "getChannelDifference query");
}
