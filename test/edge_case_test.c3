//! Adversarial checks: the payloads real clients actually send, not the tidy ones.
//!
//! Each test here exists because the generated codec or the framer could plausibly
//! get it wrong: JSON numbers that are integers where the model says decimal,
//! out-of-range `uinteger`s, unknown enum values, UTF-8 byte counts, and the
//! untagged unions that the metaModel resolves by shape.

module lsp_edge_test;

import lsp_types;
import lsp_rpc;
import std::collections::object;
import std::core::string;
import std::encoding::json;

// ---------------------------------------------------------------- helpers
fn Diagnostic? parse_diagnostic(String text)
{
	Object* o = json::parse(tmem, text)!;
	return lsp_types::decode_diagnostic(tmem, o);
}

// ---------------------------------------------------------------- numbers
fn void test_decimal_accepts_integer_json() @test
{
	// VS Code writes `{"red": 1, "green": 0, ...}`, not `1.0`. A strict
	// "must be a JSON float" rule would reject a perfectly legal Color.
	Object* o = json::parse(tmem, `{"red":1,"green":0,"blue":0,"alpha":0.5}`)!!;
	Color c = lsp_types::decode_color(tmem, o)!!;
	assert(c.red == 1.0, "integer JSON decodes into a decimal field");
	assert(c.green == 0.0, "integer 0 becomes 0.0");
	assert(c.alpha == 0.5, "a real float is still accepted");

	// And it encodes back as a number, not a string.
	Object* back = c.to_object(tmem);
	assert(back.get("red")!!.is_float(), "decimal re-encodes as a JSON number");

	// A string is still not a number.
	Object* bad = json::parse(tmem, `{"red":"1","green":0,"blue":0,"alpha":1}`)!!;
	if (catch lsp_types::decode_color(tmem, bad))
	{
		// expected
	}
	else
	{
		assert(false, "a string in a decimal field must be rejected");
	}
}

fn void test_uinteger_rejects_negative() @test
{
	Object* o = json::parse(tmem, `{"line":-1,"character":0}`)!!;
	if (catch lsp_types::decode_position(tmem, o))
	{
		// expected: a negative value is not a uinteger
	}
	else
	{
		assert(false, "negative uinteger must be rejected");
	}
}

fn void test_uinteger_rejects_overflow() @test
{
	// LSP `uinteger`: 0 .. 2^31-1. Not 2^32-1 — that is `uint`'s ceiling, not the spec's.
	Object* edge = json::parse(tmem, `{"line":2147483647,"character":0}`)!!;
	lsp_types::Position p = lsp_types::decode_position(tmem, edge)!!;
	assert((long)p.line == 2147483647, "2^31-1 is the largest legal uinteger");

	Object* over = json::parse(tmem, `{"line":2147483648,"character":0}`)!!;
	if (catch lsp_types::decode_position(tmem, over))
	{
		// expected: 2^31 is outside the spec range
	}
	else
	{
		assert(false, "uinteger above 2^31-1 must be rejected");
	}
}

fn void test_integer_range() @test
{
	// LSP `integer`: -2^31 .. 2^31-1. `Diagnostic.code` is the union string|integer.
	Diagnostic hi = parse_diagnostic(`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"m","code":2147483647}`)!!;
	assert(hi.code.value.kind == DiagnosticCodeKind.INTEGER, "numeric code picks the integer arm");
	assert(hi.code.value.integer == 2147483647, "2^31-1 is the largest legal integer");

	Diagnostic lo = parse_diagnostic(`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"m","code":-2147483648}`)!!;
	assert(lo.code.value.integer == -2147483648, "-2^31 is the smallest legal integer");

	if (catch parse_diagnostic(`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"m","code":2147483648}`))
	{
		// expected: 2^31 overflows a signed 32-bit integer
	}
	else
	{
		assert(false, "integer above 2^31-1 must be rejected");
	}

	if (catch parse_diagnostic(`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"m","code":-2147483649}`))
	{
		// expected: -2^31-1 underflows
	}
	else
	{
		assert(false, "integer below -2^31 must be rejected");
	}
}

fn void test_integer_rejects_fraction() @test
{
	Object* o = json::parse(tmem, `{"line":1.5,"character":0}`)!!;
	if (catch lsp_types::decode_position(tmem, o))
	{
		// expected: 1.5 is not an integer
	}
	else
	{
		assert(false, "fractional line must be rejected");
	}
}

fn void test_closed_enum_rejects_unknown_value() @test
{
	// `DiagnosticSeverity` is a closed set in the metaModel: 1..4 and nothing
	// else. Inventing a fifth value is a protocol violation, not forward
	// compatibility, so the decoder refuses the message instead of carrying a
	// number whose meaning nobody defined.
	if (catch parse_diagnostic(`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"m","severity":99}`))
	{
		// expected
	}
	else
	{
		assert(false, "an out-of-set closed enum must be rejected");
	}

	// The declared values still decode.
	Diagnostic ok = parse_diagnostic(`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"m","severity":2}`)!!;
	assert(ok.severity.value == lsp_types::DiagnosticSeverity.WARNING, "declared value decodes");
}

fn void test_open_enum_accepts_unknown_value() @test
{
	// `WatchKind` is marked `supportsCustomValues` in the metaModel, so a peer may
	// send bits this build never heard of and they must survive untouched.
	Object* o = json::parse(tmem, `{"globPattern":"**/*.c3","kind":8}`)!!;
	FileSystemWatcher w = lsp_types::decode_file_system_watcher(tmem, o)!!;
	assert((long)w.kind.value == 8, "open enum keeps an unknown value");

	Object* back = w.to_object(tmem);
	assert(back.get("kind")!!.to_value(long)!! == 8, "and writes it back unchanged");
}

fn void test_required_null_is_an_error() @test
{
	if (catch parse_diagnostic(`{"range":null,"message":"m"}`))
	{
		// expected: `range` is required and not nullable
	}
	else
	{
		assert(false, "null in a required property must fail");
	}
}

// ---------------------------------------------------------------- unions
fn void test_document_filter_discrimination() @test
{
	Object* lang = json::parse(tmem, `{"language":"c3"}`)!!;
	DocumentFilter a = lsp_types::decode_document_filter(tmem, lang)!!;
	assert(a.kind == DocumentFilterKind.TEXT_DOCUMENT_FILTER, "language-only filter is a TextDocumentFilter");
	assert(a.text_document_filter.kind == TextDocumentFilterKind.TEXT_DOCUMENT_FILTER_LANGUAGE,
		"language-only filter picks the language variant");

	Object* scheme = json::parse(tmem, `{"scheme":"file"}`)!!;
	DocumentFilter b = lsp_types::decode_document_filter(tmem, scheme)!!;
	assert(b.text_document_filter.kind == TextDocumentFilterKind.TEXT_DOCUMENT_FILTER_SCHEME,
		"scheme-only filter picks the scheme variant");

	Object* nb = json::parse(tmem, `{"notebook":"jupyter","cell":{"language":"python"}}`)!!;
	DocumentFilter c = lsp_types::decode_document_filter(tmem, nb)!!;
	assert(c.kind == DocumentFilterKind.NOTEBOOK_CELL_TEXT_DOCUMENT_FILTER,
		"notebook filter picks the notebook variant, not the text-document one");
}

// ---------------------------------------------------------------- text
fn void test_utf8_through_codec() @test
{
	Diagnostic d = parse_diagnostic(`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}},"message":"未定义标识符：变量”诊断“"}`)!!;
	assert(d.message.string == "未定义标识符：变量”诊断“", "non-ASCII message survives decode");

	Object* back = d.to_object(tmem);
	String text = json::marshal_try(tmem, back)!!;
	Object* again = json::parse(tmem, text)!!;
	Diagnostic d2 = lsp_types::decode_diagnostic(tmem, again)!!;
	assert(d2.message.string == d.message.string, "non-ASCII message survives a full round trip");
}

fn void test_utf8_content_length_counts_bytes() @test
{
	String body = `{"message":"诊断"}`;
	String frame = lsp_rpc::encode(tmem, body);
	lsp_rpc::Frame f = lsp_rpc::first_frame(frame)!!;
	assert(f.body == body, "utf-8 body survives framing");

	String expected = string::format(tmem, "Content-Length: %d\r\n\r\n", body.len);
	assert(frame.starts_with(expected), "Content-Length is the byte length");

	// A peer that counted characters instead of bytes under-reports the length.
	// The framer reads exactly what was declared, so the truncation has to show
	// up as an unparsable body rather than as silently valid JSON.
	String short_header = string::format(tmem, "Content-Length: %d\r\n\r\n%s", body.len - 4, body);
	lsp_rpc::Frame cut = lsp_rpc::first_frame(short_header)!!;
	if (catch json::parse(tmem, cut.body))
	{
		// expected: the byte-short frame cannot be parsed
	}
	else
	{
		assert(false, "a character-counted Content-Length must not yield parsable JSON");
	}
}

fn void test_length_header_tolerances() @test
{
	lsp_rpc::Frame a = lsp_rpc::first_frame("Content-Length: 002\r\n\r\n{}")!!;
	assert(a.body == "{}", "leading zeros in Content-Length are accepted");

	lsp_rpc::Frame b = lsp_rpc::first_frame("Content-Length:   2  \r\n\r\n{}")!!;
	assert(b.body == "{}", "whitespace around the length is trimmed");

	// VS Code sends the media type with a charset parameter.
	lsp_rpc::Frame c = lsp_rpc::first_frame("Content-Length: 2\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{}")!!;
	assert(c.body == "{}", "a parametrized Content-Type does not break framing");

	// A negative length is not a length.
	if (catch lsp_rpc::first_frame("Content-Length: -5\r\n\r\n{}"))
	{
		// expected
	}
	else
	{
		assert(false, "a negative Content-Length must be rejected");
	}

	// A length near usize.max must not wrap around into a "complete" frame.
	if (catch lsp_rpc::first_frame("Content-Length: 18446744073709551615\r\n\r\n{}"))
	{
		// expected: the frame simply is not complete
	}
	else
	{
		assert(false, "an absurd Content-Length must not decode");
	}
}

// ---------------------------------------------------------------- real payload
fn void test_realistic_publish_diagnostics() @test
{
	String payload = `{"uri":"file:///src/main.c3","version":7,"diagnostics":[{"range":{"start":{"line":3,"character":4},"end":{"line":3,"character":9}},"severity":1,"code":"E0308","codeDescription":{"href":"https://c3-lang.org/errors/E0308"},"source":"c3c","message":"expected 'int', found 'String'","tags":[1],"relatedInformation":[{"location":{"uri":"file:///src/main.c3","range":{"start":{"line":1,"character":0},"end":{"line":1,"character":3}}},"message":"declared here"}],"data":{"phase":"check","pass":2}},{"range":{"start":{"line":9,"character":0},"end":{"line":9,"character":1}},"message":"unused variable"}]}`;

	lsp_types::PublishDiagnosticsParams p = lsp_types::decode_publish_diagnostics_params(tmem, json::parse(tmem, payload)!!)!!;
	assert(p.diagnostics.len == 2, "both diagnostics decoded");
	assert(p.version.present, "version present");
	assert(p.version.value == 7, "version value");

	lsp_types::Diagnostic d = p.diagnostics[0];
	assert((long)d.severity.value == 1, "severity decoded as an enum");
	assert(d.code.value.kind == DiagnosticCodeKind.STRING, "string-or-integer `code` picks the string arm");
	assert(d.code.value.string == "E0308", "string code value");
	assert(d.code_description.value.href == "https://c3-lang.org/errors/E0308", "codeDescription href");
	assert(d.related_information.value.len == 1, "relatedInformation decoded");
	assert(d.message.kind == DiagnosticMessageKind.STRING, "plain message picks the string arm");
	assert(d.message.string == "expected 'int', found 'String'", "message preserved verbatim");
	assert((long)d.tags.value[0] == 1, "tags keep their enum value");
	assert(d.severity.present == true, "explicit severity is present");
	assert(p.diagnostics[1].severity.present == false, "an absent optional stays absent");

	// Encode, reparse, decode again: the same facts must come back.
	String text = json::marshal_try(tmem, p.to_object(tmem))!!;
	lsp_types::PublishDiagnosticsParams q = lsp_types::decode_publish_diagnostics_params(tmem, json::parse(tmem, text)!!)!!;
	assert(q.diagnostics.len == 2, "encode/decode keeps the diagnostic count");
	assert(q.diagnostics[0].message.string == d.message.string, "message survives the round trip");
	assert((long)q.diagnostics[0].severity.value == 1, "severity survives the round trip");
	assert(q.diagnostics[0].related_information.value.len == 1, "relatedInformation survives the round trip");
}

fn void test_optional_null_roundtrip() @test
{
	// `initializationOptions` sent as an explicit null must come back as null,
	// not be dropped and not be turned into a value.
	String payload = `{"processId":null,"rootUri":null,"capabilities":{},"initializationOptions":null}`;
	lsp_types::InitializeParams p = lsp_types::decode_initialize_params(tmem, json::parse(tmem, payload)!!)!!;
	assert(p.initialization_options.present, "explicit null marks the field present");
	assert(p.initialization_options.is_null, "explicit null marks the field null");
	assert(p.root_uri.kind == InitializeParamsRootUriKind.NONE, "rootUri: null picks the NONE arm");

	String text = json::marshal_try(tmem, p.to_object(tmem))!!;
	assert(text.contains(`"initializationOptions":null`), "explicit null re-encodes as null");
	assert(text.contains(`"rootUri":null`), "nullable union re-encodes as null");
}
