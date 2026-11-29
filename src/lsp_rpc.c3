<*
 Minimal, allocation-explicit implementation of the LSP base protocol
 (JSON-RPC 2.0 message framing), hand written rather than generated.

 The generated `lsp_types` and `lsp_codec` modules describe *what* travels over
 the wire; this module describes *how* a message is cut into frames:

```text
Content-Length: 42\r\n
Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n
\r\n
the JSON body
```

 Reading is treated as a stream problem: a partial buffer is not an error, it is
 simply `NEED_MORE_DATA`. The caller keeps the buffer and a cursor, and every
 successful call advances the cursor past exactly one frame.

 The module also spells the message shapes themselves — the request id and the
 three envelopes — because those belong to JSON-RPC 2.0 rather than to the LSP
 metaModel. They depend on nothing but the `Object*` DOM, so a server can use
 them without touching the generated types.
*>
module lsp_rpc;

import std::collections::object;
import std::core::dstring;
import std::encoding::json;

<*
 The header/body separator. Per the base protocol every header line ends with a
 CRLF pair and the body starts after one empty line.
*>
const String HEADER_END = "\r\n\r\n";

<* Header name carrying the body length in bytes (not characters). *>
const String LENGTH_NAME = "Content-Length";

<* Header name carrying the payload media type. *>
const String TYPE_NAME = "Content-Type";

<* The media type every LSP message uses unless a peer sends another one. *>
const String JSONRPC_MEDIA_TYPE = "application/vscode-jsonrpc; charset=utf-8";

<* The buffer does not yet hold a complete frame; feed more bytes and retry. *>
excuse NEED_MORE_DATA;

<* A complete header block arrived but no `Content-Length` was among the headers. *>
excuse MISSING_LENGTH;

<* `Content-Length` was present but is not a non-negative integer. *>
excuse BAD_LENGTH;

<* A header line is not of the form `Name: value`. *>
excuse MALFORMED_HEADER;

<* The peer sent a JSON-RPC batch array, which the base protocol forbids. *>
excuse BATCH_NOT_SUPPORTED;

<*
 One decoded frame: a JSON document plus the transport metadata around it.

 `body` is a view into the buffer that was parsed, `content_type` is the declared
 media type (or the protocol default when the header was absent), and `wire_len`
 counts every byte the frame occupied, header included.
*>
struct Frame
{
	String body;
	String content_type;
	usz wire_len;
}

// ---------------------------------------------------------------- comparisons

<*
 ASCII-only case folding, enough for header names (`content-length` is legal).

 @param c : "the character to fold"
 @return "the lower-case form when `c` is A-Z, otherwise `c` unchanged"
*>
fn char lower_ascii(char c) @inline
{
	if (c >= 'A' && c <= 'Z') return (char)(c + 32);
	return c;
}

<*
 True when `line` starts with `name` followed by a colon, ignoring ASCII case.

 @param line : "the trimmed header line"
 @param name : "the header name to match, already in its canonical spelling"
 @return "true when the line belongs to that header"
*>
fn bool header_is(String line, String name)
{
	if (line.len <= name.len) return false;
	if (line[name.len] != ':') return false;
	foreach (i, c : name)
	{
		if (lower_ascii(line[i]) != lower_ascii(c)) return false;
	}
	return true;
}

// ------------------------------------------------------------------- encoding

<*
 Write only the `Content-Length` header block for `body` into `out`.

 @param out : "destination buffer, appended to"
 @param body : "the body whose byte length is advertised"
*>
fn void write_header(DString* out, String body) @inline
{
	out.appendf("Content-Length: %d\r\n\r\n", body.len);
}

<*
 Encode one JSON document as a single LSP frame with only a `Content-Length`
 header.

 @param a : "allocator that owns the returned string"
 @param body : "the JSON text; its byte length is what the header advertises"
 @return "the header, the blank line, then the body verbatim"
 @require body.len > 0 : "an LSP message is a JSON document, never an empty string"
*>
fn String encode(Allocator a, String body)
{
	DString out = dstring::new(a);
	write_header(&out, body);
	out.append_string(body);
	return out.str_view();
}

<*
 Encode one frame with an explicit `Content-Type` header.

 @param a : "allocator that owns the returned string"
 @param body : "the JSON text; its byte length is what the header advertises"
 @param content_type : "the media type to declare, e.g. JSONRPC_MEDIA_TYPE"
 @return "both headers, the blank line, then the body verbatim"
 @require body.len > 0 : "an LSP message is a JSON document, never an empty string"
 @require content_type.len > 0 : "an empty Content-Type is not a media type"
*>
fn String encode_typed(Allocator a, String body, String content_type)
{
	DString out = dstring::new(a);
	out.appendf("Content-Length: %d\r\n", body.len);
	out.appendf("Content-Type: %s\r\n\r\n", content_type);
	out.append_string(body);
	return out.str_view();
}

// ------------------------------------------------------------------- decoding

<*
 Locate `needle` in `haystack`, reporting the offset through `at`.

 @param haystack : "text to search"
 @param needle : "non-empty substring to look for"
 @param at : "receives the byte offset when the substring is found"
 @return "true when `needle` occurs in `haystack`"
*>
fn bool find_word(String haystack, String needle, usz* at)
{
	sz? index = haystack.index_of(needle);
	if (catch index) return false;
	*at = (usz)index;
	return true;
}

<*
 Parse a decimal byte count.

 @param digits : "header value with surrounding whitespace already trimmed"
 @param out : "receives the parsed count"
 @return "false for empty, negative or non-numeric input"
*>
fn bool parse_length(String digits, usz* out)
{
	ulong? value = digits.to_ulong();
	if (catch value) return false;
	*out = (usz)value;
	return true;
}

<*
 Decode exactly one frame starting at the cursor.

 The cursor advances only on success, so a caller can retry with a longer buffer
 after `NEED_MORE_DATA` without losing its place.

 @param buf : "buffer holding zero or more frames; may end mid-frame"
 @param cursor : "read position, advanced by `wire_len` on success only"
 @return "the frame that starts at the cursor"
 @return? NEED_MORE_DATA, MISSING_LENGTH, BAD_LENGTH, MALFORMED_HEADER : "the frame, or the first problem that stopped the parse"
*>
fn Frame? next_frame(String buf, usz* cursor)
{
	usz start = *cursor;
	if (start > buf.len) return MALFORMED_HEADER~;
	String rest = buf[start..];
	usz sep;
	if (!find_word(rest, HEADER_END, &sep)) return NEED_MORE_DATA~;

	String header = rest[0 : sep];
	usz content_length = 0;
	bool has_length = false;
	// The base protocol makes Content-Type optional with this exact default, so a
	// frame that omits it still reports the media type a peer has to assume.
	String content_type = JSONRPC_MEDIA_TYPE;

	usz pos = 0;
	while (pos < header.len)
	{
		String line = header[pos..];
		usz eol;
		if (find_word(line, "\r\n", &eol))
		{
			line = line[0 : eol];
			pos += eol + 2;
		}
		else
		{
			// Last line without a trailing CRLF: consume the rest of the block.
			pos = header.len;
		}
		line = line.trim();
		if (!line.len) continue;

		if (header_is(line, LENGTH_NAME))
		{
			usz length;
			if (!parse_length(line[LENGTH_NAME.len + 1..].trim(), &length)) return BAD_LENGTH~;
			content_length = length;
			has_length = true;
		}
		else if (header_is(line, TYPE_NAME))
		{
			content_type = line[TYPE_NAME.len + 1..].trim();
		}
		else if (line.contains_char(':'))
		{
			// Unknown headers are tolerated: the base protocol lets peers ignore them.
			continue;
		}
		else
		{
			return MALFORMED_HEADER~;
		}
	}

	if (!has_length) return MISSING_LENGTH~;

	usz body_at = start + sep + HEADER_END.len;
	// Compare lengths instead of computing body_at + content_length: a hostile or
	// corrupt Content-Length near usize.max would otherwise wrap around.
	if (content_length > buf.len - body_at) return NEED_MORE_DATA~;
	usz body_end = body_at + content_length;

	Frame frame =
	{
		.body = buf[body_at : content_length],
		.content_type = content_type,
		.wire_len = body_end - start,
	};
	*cursor = body_end;
	return frame;
}

<*
 Decode one frame at the very start of `buf`, ignoring any remainder.

 @param buf : "buffer whose first bytes should hold a frame"
 @return "the first frame in the buffer"
 @return? NEED_MORE_DATA, MISSING_LENGTH, BAD_LENGTH, MALFORMED_HEADER : "the frame, or the same faults as `next_frame`"
*>
fn Frame? first_frame(String buf)
{
	usz cursor = 0;
	return next_frame(buf, &cursor);
}

<*
 Count the complete frames in `buf`, stopping at the first partial one.

 @param buf : "a buffer that may hold several frames, the last one possibly cut"
 @return "the number of whole frames at the front of the buffer"
*>
fn usz count_frames(String buf)
{
	usz cursor = 0;
	usz count = 0;
	while (cursor < buf.len)
	{
		usz before = cursor;
		if (catch next_frame(buf, &cursor))
		{
			// A trailing partial frame is expected and terminates the scan.
			return count;
		}
		if (cursor == before) return count;
		count++;
	}
	return count;
}

// ---------------------------------------------------------------- batch guard

<*
 True when `body` is a JSON array, i.e. an attempt to batch several messages.

 The base protocol is explicit: "The protocol currently does not support JSON-RPC
 batch messages; protocol clients and servers must not send JSON-RPC requests in
 batches." A body whose first non-whitespace byte is `[` is exactly that, and the
 check runs on the raw text so the caller can name the refusal before paying for
 a parse.

 @param body : "the frame body as it arrived, without the headers"
 @return "true when the body would be a batch array"
*>
fn bool is_batch_body(String body)
{
	for (usz i = 0; i < body.len; i++)
	{
		char c = body[i];
		if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
		return c == '[';
	}
	return false;
}

<*
 Parse one message body, refusing a batch array with `BATCH_NOT_SUPPORTED`.

 Every frame carries exactly one JSON-RPC message, so an array is a protocol
 error and not an empty result: handing it to a decoder would surface as
 `TYPE_MISMATCH`, which reads like a malformed field rather than a violated rule.

 @param a : "allocator that owns the parsed DOM"
 @param body : "the frame body as it arrived, without the headers"
 @return "the parsed message, always a JSON object"
 @return? BATCH_NOT_SUPPORTED, json::UNEXPECTED_CHARACTER, json::INVALID_ESCAPE_SEQUENCE, json::INVALID_NUMBER, json::MAX_DEPTH_REACHED : "no message, or the reason this body is not a single message"
*>
fn Object*? single_message(Allocator a, String body)
{
	if (is_batch_body(body)) return BATCH_NOT_SUPPORTED~;
	return json::parse(a, body);
}

// --------------------------------------------------------------- request ids

<* The value every message carries in its `jsonrpc` member. *>
const String JSONRPC_VERSION = "2.0";

<*
 The JSON type of a request id.

 A peer may send an integer or a string, and the two are different ids even when
 they print alike: `1` and `"1"` are not interchangeable. The third arm is not a
 value the peer can send as a request id — it records that the id could not be
 determined at all, which is what a parse-error response has to answer with.
*>
enum RequestIdKind : char
{
	INTEGER,
	STRING,
	UNKNOWN,
}

<*
 One request id, tagged so the integer form, the string form and the absent form
 never mix.

 The members are flat rather than an untagged union, matching how the generated
 types spell their own two-variant ids (`CancelParamsId`): `kind` alone decides
 which member carries the value, and only `write_to` and `read_id` look at it,
 so no caller can read the wrong half by accident.
*>
struct RequestId
{
	RequestIdKind kind;
	long integer;  // INTEGER
	String string;  // STRING
}

<*
 An integer id, e.g. `1`.

 @param value : "the id the peer used"
 @return "the same id, tagged as an integer"
*>
fn RequestId id_of_int(long value) @inline
{
	return { .kind = RequestIdKind.INTEGER, .integer = value };
}

<*
 A string id, e.g. `"1"`.

 @param value : "the id the peer used; the bytes are kept verbatim"
 @return "the same id, tagged as a string"
*>
fn RequestId id_of_string(String value) @inline
{
	return { .kind = RequestIdKind.STRING, .string = value };
}

<*
 The id of a response whose request could not be identified.

 The base protocol says such a response must carry `id: null`; that is a third
 state, not an integer or a string, so it gets its own tag instead of being
 smuggled through as `0` or `""`.

 @return "an id that writes as JSON null"
*>
fn RequestId id_unknown() @inline
{
	return { .kind = RequestIdKind.UNKNOWN };
}

<*
 True for `id_unknown()`, i.e. when the message this id came from had no
 identifiable request behind it.

 @return "true when the id is the absent form"
*>
fn bool RequestId.is_unknown(&self) @inline
{
	return self.kind == RequestIdKind.UNKNOWN;
}

<*
 Equality that respects the tag: `1` never equals `"1"`.

 Two unknown ids compare equal — they are the same absence of an id — but an
 unknown id never equals a real one, which is what keeps a parse-error response
 from ever matching a pending request.

 @param other : "the id to compare against"
 @return "true when both ids name the same request"
*>
fn bool RequestId.equals(&self, RequestId other)
{
	if (self.kind != other.kind) return false;
	switch (self.kind)
	{
		case INTEGER:
			return self.integer == other.integer;
		case STRING:
			return self.string == other.string;
		case UNKNOWN:
			return true;
	}
}

<*
 Write this id into `message` under the key `id`, in the JSON type it carries.

 @param message : "the message being built; an existing id member is replaced"
*>
fn void RequestId.write_to(&self, Object* message)
{
	switch (self.kind)
	{
		case INTEGER:
			message.set("id", self.integer);
		case STRING:
			message.set("id", self.string);
		case UNKNOWN:
			message.set("id", object::new_null());
	}
}

<* `message` carries no `id` member at all, so it is a notification. *>
excuse NO_ID;

<* `message` carries an `id`, but it is not an integer or a string. *>
excuse BAD_ID;

<*
 The id of `message`.

 The same function serves a request, a response and a `$/cancelRequest` params
 object, because all three spell the id the same way; that is also why a
 cancel request compares with `equals` without any conversion step.

 A missing `id` is a notification, reported as `NO_ID` rather than as a
 malformed id. Anything else in that slot — a fraction, a bool, an object — is
 `BAD_ID`: coercing it would make the response echo an id the peer cannot match,
 and the peer would wait forever instead of seeing one clear refusal.

 @param message : "a decoded message, or a params object that carries an id"
 @return "the id as it arrived, tag included"
 @return? NO_ID, BAD_ID : "no id member, or an id that is neither an integer nor a string"
*>
fn RequestId? read_id(Object* message)
{
	Object*? found = message.get("id");
	if (catch found) return NO_ID~;
	Object* id = found;

	if (id.is_int())
	{
		long? number = id.to_value(long);
		if (catch number) return BAD_ID~;
		return id_of_int(number);
	}
	if (id.is_string())
	{
		String? text = id.to_value(String);
		if (catch text) return BAD_ID~;
		return id_of_string(text);
	}
	if (id.is_null()) return id_unknown();
	return BAD_ID~;
}

<*
 True when `message` is a notification, i.e. it has no `id` member to answer.

 @param message : "a decoded message"
 @return "true when there is no id to echo back"
*>
fn bool is_notification(Object* message) @inline
{
	return !message.has_key("id");
}

// ------------------------------------------------------------------ envelopes

<*
 Build a successful response.

 `result` is written even when it is JSON null: the base protocol requires the
 member on success, so "this method returns nothing" and "this member is
 missing" have to stay distinguishable. A `null` argument means the former.

 @param a : "allocator that owns the message"
 @param id : "the id of the request being answered"
 @param result : "the result DOM, or null for a method that returns nothing"
 @return "a complete response, with the `jsonrpc`, `id` and `result` members set"
*>
fn Object* response_message(Allocator a, RequestId id, Object* result)
{
	if (result == null) result = object::new_null();

	Object* message = object::new_obj(a);
	message.set("jsonrpc", JSONRPC_VERSION);
	id.write_to(message);
	message.set("result", result);
	return message;
}

<*
 Build an error response.

 Only one of `result` and `error` may appear, so the two constructors are
 separate and neither can produce the forbidden combination.

 @param a : "allocator that owns the message"
 @param id : "the id of the request being answered, or id_unknown() when it could not be read"
 @param code : "a JSON-RPC or LSP error code, e.g. LSPErrorCodes.REQUEST_CANCELLED"
 @param message : "a short, human readable description of the failure"
 @param data : "extra machine readable detail, or null to omit the member"
 @return "a complete error response, with the `jsonrpc`, `id` and `error` members set"
*>
fn Object* error_message(Allocator a, RequestId id, long code, String message, Object* data = null)
{
	Object* error = object::new_obj(a);
	error.set("code", code);
	error.set("message", message);
	if (data != null) error.set("data", data);

	Object* envelope = object::new_obj(a);
	envelope.set("jsonrpc", JSONRPC_VERSION);
	id.write_to(envelope);
	envelope.set("error", error);
	return envelope;
}

<*
 Build a notification, the shape used for every message that must not be
 answered.

 No `id` is written, so the receiver cannot mistake it for a request, and
 `params` is omitted rather than nulled when there is nothing to send.

 @param a : "allocator that owns the message"
 @param method : "the method name, e.g. lsp_types::METHOD__PROGRESS"
 @param params : "the params DOM, or null to omit the member"
 @return "a complete notification, with `jsonrpc`, `method` and, when given, `params`"
*>
fn Object* notification_message(Allocator a, String method, Object* params = null)
{
	Object* message = object::new_obj(a);
	message.set("jsonrpc", JSONRPC_VERSION);
	message.set("method", method);
	if (params != null) message.set("params", params);
	return message;
}

<*
 Build a request, the shape a client sends to a server.

 A server rarely needs this — it answers instead — but a test, a client and a
 proxy all do, and the id handling is exactly what the other side has to match.

 @param a : "allocator that owns the message"
 @param id : "the id this request will be answered with"
 @param method : "the method name"
 @param params : "the params DOM, or null to omit the member"
 @return "a complete request, with `jsonrpc`, `id`, `method` and, when given, `params`"
*>
fn Object* request_message(Allocator a, RequestId id, String method, Object* params = null)
{
	Object* message = object::new_obj(a);
	message.set("jsonrpc", JSONRPC_VERSION);
	id.write_to(message);
	message.set("method", method);
	if (params != null) message.set("params", params);
	return message;
}