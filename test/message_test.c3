//! Behaviour tests for the request id and the three envelopes in `src/lsp_rpc.c3`.

module lsp_message_test;

import lsp_rpc;
import lsp_types;
import std::collections::object;
import std::encoding::json;

<*
 Marshal a message, parse it back, and return the parsed copy.

 Every test below compares what a peer would receive, not the DOM the builder
 happened to hand out, so a builder that "works" only until it is serialised
 cannot pass.

 @param message : "the message DOM to send"
 @return "the same message as the peer would decode it"
*>
fn Object* round_trip(Object* message)
{
	String text = json::marshal_try(tmem, message)!!;
	return json::parse(tmem, text)!!;
}

fn void test_integer_and_string_ids_are_distinct() @test
{
	lsp_rpc::RequestId number = lsp_rpc::id_of_int(1);
	lsp_rpc::RequestId text = lsp_rpc::id_of_string("1");

	assert(!number.equals(text), "1 and \"1\" are different ids");
	assert(number.equals(lsp_rpc::id_of_int(1)), "an integer id equals itself");
	assert(text.equals(lsp_rpc::id_of_string("1")), "a string id equals itself");
}

fn void test_response_keeps_the_id_type() @test
{
	Object* message = lsp_rpc::response_message(tmem, lsp_rpc::id_of_int(7), object::new_obj(tmem));
	Object* back = round_trip(message);

	Object* id = back.get("id")!!;
	assert(id.is_int(), "an integer id is not turned into a string");
	assert(!id.is_string(), "and is not stringified on the way out");
	assert(lsp_rpc::read_id(back)!!.integer == 7, "the value survives the round trip");
	assert(back.has_key("result"), "a response carries result");
	assert(!back.has_key("error"), "a response does not carry error");
}

fn void test_string_id_survives_the_round_trip() @test
{
	Object* message = lsp_rpc::response_message(tmem, lsp_rpc::id_of_string("7"), object::new_obj(tmem));
	Object* back = round_trip(message);

	assert(back.get("id")!!.is_string(), "a string id stays a string");
	lsp_rpc::RequestId id = lsp_rpc::read_id(back)!!;
	assert(id.kind == lsp_rpc::RequestIdKind.STRING, "and is read back as the string form");
	assert(id.string == "7", "with its bytes intact");
	assert(!id.equals(lsp_rpc::id_of_int(7)), "which is still not the integer 7");
}

fn void test_null_result_is_still_a_member() @test
{
	Object* message = lsp_rpc::response_message(tmem, lsp_rpc::id_of_int(1), null);
	Object* back = round_trip(message);

	assert(back.has_key("result"), "\"result\" is present even when there is nothing to return");
	assert(back.get("result")!!.is_null(), "and it is JSON null, not an absent member");
}

fn void test_error_response_shape() @test
{
	Object* message = lsp_rpc::error_message(tmem, lsp_rpc::id_of_string("a-1"),
		(long)lsp_types::LSPErrorCodes.REQUEST_CANCELLED, "cancelled by the client");
	Object* back = round_trip(message);

	assert(!back.has_key("result"), "an error response has no result member");
	Object* error = back.get("error")!!;
	assert(error.get_long("code")!! == -32800, "the code is an integer, not a string");
	assert(error.get_string("message")!! == "cancelled by the client", "the message survives");
	assert(!error.has_key("data"), "data is omitted when it is not given");
}

fn void test_error_data_is_kept_when_given() @test
{
	Object* data = object::new_obj(tmem);
	data.set("retry", false);
	Object* message = lsp_rpc::error_message(tmem, lsp_rpc::id_of_int(3), -32603, "boom", data);
	Object* error = round_trip(message).get("error")!!;

	assert(error.has_key("data"), "data is kept when it is given");
	Object* back = error.get("data")!!;
	assert(back.get_bool("retry")!! == false, "and survives as a JSON value");
}

fn void test_notification_has_no_id() @test
{
	Object* message = lsp_rpc::notification_message(tmem, lsp_types::METHOD__PROGRESS);
	Object* back = round_trip(message);

	assert(!back.has_key("id"), "a notification has no id");
	assert(lsp_rpc::is_notification(back), "and reads as a notification");
	assert(back.get_string("method")!! == "$/progress", "the method survives");
	assert(!back.has_key("params"), "params is omitted when there is nothing to send");

	if (catch err = lsp_rpc::read_id(back))
	{
		assert(err == lsp_rpc::NO_ID, "a missing id is NO_ID, not a malformed id");
	}
	else
	{
		assert(false, "a notification has no id to read");
	}
}

fn void test_notification_params_are_kept() @test
{
	Object* params = object::new_obj(tmem);
	params.set("token", "t-1");
	Object* message = lsp_rpc::notification_message(tmem, lsp_types::METHOD__PROGRESS, params);
	Object* back = round_trip(message);

	assert(back.get("params")!!.get_string("token")!! == "t-1", "params travels with the notification");
	assert(!back.has_key("id"), "and does not make it a request");
}

fn void test_request_round_trips_through_a_frame() @test
{
	Object* params = object::new_obj(tmem);
	params.set("processId", 42);
	Object* request = lsp_rpc::request_message(tmem, lsp_rpc::id_of_string("init-1"),
		lsp_types::METHOD_INITIALIZE, params);

	String body = json::marshal_try(tmem, request)!!;
	String frame = lsp_rpc::encode(tmem, body);
	lsp_rpc::Frame decoded = lsp_rpc::first_frame(frame)!!;
	assert(decoded.wire_len == frame.len, "the frame is self describing");

	Object* back = json::parse(tmem, decoded.body)!!;
	lsp_rpc::RequestId id = lsp_rpc::read_id(back)!!;
	assert(id.kind == lsp_rpc::RequestIdKind.STRING, "the id keeps its JSON type");
	assert(id.string == "init-1", "and its bytes");
	assert(back.get_string("method")!! == "initialize", "the method survives the frame");
}

fn void test_fractional_id_is_rejected() @test
{
	Object* message = json::parse(tmem, `{"jsonrpc":"2.0","id":1.5,"method":"x"}`)!!;
	if (catch err = lsp_rpc::read_id(message))
	{
		assert(err == lsp_rpc::BAD_ID, "1.5 is not an id");
	}
	else
	{
		assert(false, "a fractional id must not be accepted");
	}
}

fn void test_boolean_id_is_rejected() @test
{
	Object* message = json::parse(tmem, `{"jsonrpc":"2.0","id":true,"method":"x"}`)!!;
	if (catch err = lsp_rpc::read_id(message))
	{
		assert(err == lsp_rpc::BAD_ID, "true is not an id");
	}
	else
	{
		assert(false, "a boolean id must not be accepted");
	}
}

fn void test_null_id_is_the_unknown_form() @test
{
	Object* message = json::parse(tmem,
		`{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse"}}`)!!;
	lsp_rpc::RequestId id = lsp_rpc::read_id(message)!!;
	assert(id.is_unknown(), "a null id is the UNKNOWN form");

	// The reply to an unparseable request has to echo that null, so the same id
	// must be able to write itself back out.
	Object* reply = lsp_rpc::error_message(tmem, id, -32700, "parse error");
	Object* back = round_trip(reply);
	assert(back.get("id")!!.is_null(), "and writes back as JSON null");
}

fn void test_id_bytes_and_escapes_survive() @test
{
	String raw = "req-\"7\"\\\t\n ünïcode";
	Object* message = lsp_rpc::request_message(tmem, lsp_rpc::id_of_string(raw), "textDocument/hover");

	String body = json::marshal_try(tmem, message)!!;
	String frame = lsp_rpc::encode(tmem, body);
	lsp_rpc::Frame decoded = lsp_rpc::first_frame(frame)!!;
	assert(decoded.wire_len == frame.len, "Content-Length counts bytes, not characters");

	Object* back = json::parse(tmem, decoded.body)!!;
	lsp_rpc::RequestId id = lsp_rpc::read_id(back)!!;
	assert(id.equals(lsp_rpc::id_of_string(raw)), "quotes, backslashes, tabs and multi-byte text all return intact");
}

fn void test_cancel_params_id_reads_like_any_other() @test
{
	Object* params = json::parse(tmem, `{"id":"req-7"}`)!!;
	lsp_rpc::RequestId id = lsp_rpc::read_id(params)!!;

	assert(id.equals(lsp_rpc::id_of_string("req-7")),
		"a $/cancelRequest id compares with the request id without a conversion step");
	assert(!id.equals(lsp_rpc::id_of_int(7)), "and does not match the integer with the same digits");
}

fn void test_unknown_id_never_matches_a_real_one() @test
{
	lsp_rpc::RequestId unknown = lsp_rpc::id_unknown();

	assert(unknown.equals(lsp_rpc::id_unknown()), "two unknown ids are the same absence of an id");
	assert(!unknown.equals(lsp_rpc::id_of_int(0)), "not the integer zero");
	assert(!unknown.equals(lsp_rpc::id_of_string("")), "not the empty string");
}

fn void test_every_envelope_names_the_version() @test
{
	Object* request = lsp_rpc::request_message(tmem, lsp_rpc::id_of_int(1), "m");
	Object* response = lsp_rpc::response_message(tmem, lsp_rpc::id_of_int(1), null);
	Object* failure = lsp_rpc::error_message(tmem, lsp_rpc::id_unknown(), -32700, "e");
	Object* note = lsp_rpc::notification_message(tmem, "m");

	assert(request.get_string("jsonrpc")!! == "2.0", "a request names the version");
	assert(response.get_string("jsonrpc")!! == "2.0", "a response names the version");
	assert(failure.get_string("jsonrpc")!! == "2.0", "an error response names the version");
	assert(note.get_string("jsonrpc")!! == "2.0", "a notification names the version");
}
