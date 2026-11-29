//! Behaviour tests for the hand-written base-protocol framer in `src/lsp_rpc.c3`.

module lsp_rpc_test;

import lsp_rpc;
import std::collections::object;
import std::core::dstring;

fn void test_encode_shape() @test
{
	String body = `{"jsonrpc":"2.0","id":1}`;
	String frame = lsp_rpc::encode(tmem, body);
	String expected_header = "Content-Length: 24\r\n\r\n";
	assert(frame.starts_with(expected_header), "header advertises the body length");
	assert(frame.ends_with(body), "body is appended verbatim");
	assert(frame.len == expected_header.len + body.len, "frame is header plus body");
}

fn void test_encode_typed() @test
{
	String frame = lsp_rpc::encode_typed(tmem, "{}", lsp_rpc::JSONRPC_MEDIA_TYPE);
	assert(frame.contains("Content-Type: application/vscode-jsonrpc"), "content type is written");
	assert(frame.contains("\r\n\r\n"), "header terminator present");
	assert(frame.ends_with("\r\n\r\n{}"), "body follows the blank line");
}

fn void test_decode_roundtrip() @test
{
	String body = `{"jsonrpc":"2.0","method":"initialize","id":0}`;
	String frame = lsp_rpc::encode(tmem, body);
	lsp_rpc::Frame decoded = lsp_rpc::first_frame(frame)!!;
	assert(decoded.body == body, "body survives the round trip");
	assert(decoded.content_type == lsp_rpc::JSONRPC_MEDIA_TYPE,
		"an absent Content-Type reports the protocol default, not an empty string");
	assert(decoded.wire_len == frame.len, "whole buffer is one frame");
}

fn void test_decode_typed_roundtrip() @test
{
	String frame = lsp_rpc::encode_typed(tmem, `{"id":1}`, lsp_rpc::JSONRPC_MEDIA_TYPE);
	lsp_rpc::Frame decoded = lsp_rpc::first_frame(frame)!!;
	assert(decoded.content_type == lsp_rpc::JSONRPC_MEDIA_TYPE, "content type is recovered");
	assert(decoded.body == `{"id":1}`, "body is recovered");
}

fn void test_partial_buffer() @test
{
	String frame = lsp_rpc::encode(tmem, `{"a":1}`);
	usz cursor = 0;

	// Not even the header terminator: the framer must ask for more bytes.
	if (catch err = lsp_rpc::next_frame(frame[..8], &cursor))
	{
		assert(err == lsp_rpc::NEED_MORE_DATA, "short header means NEED_MORE_DATA");
	}
	else
	{
		assert(false, "a truncated header must not decode");
	}
	assert(cursor == 0, "a failed decode does not move the cursor");

	// Header complete, body short.
	usz split = lsp_rpc::HEADER_END.len + 20;
	if (catch err = lsp_rpc::next_frame(frame[..split], &cursor))
	{
		assert(err == lsp_rpc::NEED_MORE_DATA, "short body means NEED_MORE_DATA");
	}
	else
	{
		assert(false, "a truncated body must not decode");
	}
}

fn void test_header_errors() @test
{
	if (catch err = lsp_rpc::first_frame("X-Trace: 1\r\n\r\n{}"))
	{
		assert(err == lsp_rpc::MISSING_LENGTH, "a frame without Content-Length is rejected");
	}
	else
	{
		assert(false, "missing Content-Length must fail");
	}

	if (catch err = lsp_rpc::first_frame("Content-Length: two\r\n\r\n{}"))
	{
		assert(err == lsp_rpc::BAD_LENGTH, "non-numeric length is rejected");
	}
	else
	{
		assert(false, "bad Content-Length must fail");
	}

	if (catch err = lsp_rpc::first_frame("Content-Length: 2\r\nbroken\r\n\r\n{}"))
	{
		assert(err == lsp_rpc::MALFORMED_HEADER, "a header line without a colon is rejected");
	}
	else
	{
		assert(false, "malformed header must fail");
	}
}

fn void test_case_insensitive_header() @test
{
	lsp_rpc::Frame? decoded = lsp_rpc::first_frame("content-length: 2\r\n\r\n{}");
	if (catch err = decoded)
	{
		assert(false, "lowercase Content-Length should decode");
	}
	else
	{
		lsp_rpc::Frame f = decoded;
		assert(f.body == "{}", "lowercase header name decodes");
	}
}

fn void test_stream_of_frames() @test
{
	String[3] bodies = { `{"id":1}`, `{"id":22}`, `{"id":333}` };
	DString buf = dstring::new(tmem);
	foreach (b : bodies) buf.append_string(lsp_rpc::encode(tmem, b));
	String stream = buf.str_view();

	assert(lsp_rpc::count_frames(stream) == 3, "three frames are counted");
	// A cut-off tail is not an error, the incomplete frame simply is not counted.
	assert(lsp_rpc::count_frames(stream[..stream.len - 3]) == 2, "a partial tail stays uncounted");

	usz cursor = 0;
	usz seen = 0;
	while (seen < 3)
	{
		lsp_rpc::Frame? next = lsp_rpc::next_frame(stream, &cursor);
		if (catch err = next)
		{
			assert(err == lsp_rpc::NEED_MORE_DATA, "stream ended early");
			break;
		}
		lsp_rpc::Frame f = next;
		assert(f.body == bodies[seen], "frame %d keeps its order", seen);
		seen++;
	}
	assert(seen == 3, "three frames are decoded");
	assert(cursor == stream.len, "cursor lands at the end of the stream");
}

// ---------------------------------------------------------------- batch guard

fn void test_batch_body_detection() @test
{
	// The base protocol forbids batching, so this must be recognised on the raw
	// text, before any decoder sees an array where it expected an object.
	assert(lsp_rpc::is_batch_body(`[{"jsonrpc":"2.0","id":1}]`), "array body is a batch");
	assert(lsp_rpc::is_batch_body("  \r\n\t[{}]"), "leading whitespace does not hide it");
	assert(!lsp_rpc::is_batch_body(`{"jsonrpc":"2.0","id":1}`), "object body is not a batch");
	assert(!lsp_rpc::is_batch_body(""), "empty body is not a batch");
	assert(!lsp_rpc::is_batch_body("null"), "JSON null is not a batch");
}

fn void test_single_message_refuses_batch() @test
{
	// A named refusal, not a stray TYPE_MISMATCH from some decoder.
	if (catch err = lsp_rpc::single_message(tmem, `[{"jsonrpc":"2.0","method":"exit"}]`))
	{
		assert(err == lsp_rpc::BATCH_NOT_SUPPORTED, "batch is refused by name");
	}
	else
	{
		assert(false, "a batch body must not parse as one message");
	}
}

fn void test_single_message_parses_one_object() @test
{
	Object* o = lsp_rpc::single_message(tmem, `{"jsonrpc":"2.0","id":7}`)!!;
	assert(o.is_map(), "a single message parses into an object");
	assert(o.get("id")!!.to_value(long)!! == 7, "the body is decoded, not copied");

	// Malformed JSON still fails, and with the parser's fault rather than ours.
	if (catch err = lsp_rpc::single_message(tmem, `{"jsonrpc":`))
	{
		assert(err != lsp_rpc::BATCH_NOT_SUPPORTED, "truncated JSON is not a batch");
	}
	else
	{
		assert(false, "truncated JSON must fail");
	}
}

fn void test_batch_survives_the_frame_round_trip() @test
{
	// The guard must still see the array after a body has been framed and cut
	// back out, which is the path a real transport takes.
	String batch = `[{"jsonrpc":"2.0","id":1},{"jsonrpc":"2.0","id":2}]`;
	String frame = lsp_rpc::encode(tmem, batch);
	lsp_rpc::Frame f = lsp_rpc::first_frame(frame)!!;
	assert(f.body == batch, "framing is byte-transparent");
	assert(lsp_rpc::is_batch_body(f.body), "and the guard still recognises it");
}