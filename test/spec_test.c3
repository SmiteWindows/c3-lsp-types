// ---------------------------------------------------------------------------
// spec_test.c3 - behavioural tests for the generated lsp_types / lsp_codec.
//
// These are @test functions, so they run under `c3c test` together with the
// generated round-trip suite (test/generated_roundtrip_test.c3).
// ---------------------------------------------------------------------------
module lsp_spec_test;

import lsp_types;
import std::collections::map;
import std::collections::maybe;
import std::collections::object;
import std::core::mem;
import std::core::mem::alloc;
import std::encoding::json;

// ---------------------------------------------------------------- basics
fn void test_position_roundtrip() @test
{
	Position p;
	p.line = 3;
	p.character = 7;

	Object* o = p.to_object(tmem);
	String s = json::marshal_try(tmem, o)!!;
	assert(s == `{"line":3,"character":7}`, "Position encodes as {line,character}, got: %s", s);

	Position back = lsp_types::decode_position(tmem, o)!!;
	assert(back.line == 3 && back.character == 7, "Position round-trips");
}

// ------------------------------------------------- Field: absent / null / value
fn void test_field_three_states() @test
{
	ClientInfo info;
	info.name = "client";

	// absent
	Object* o1 = info.to_object(tmem);
	String s1 = json::marshal_try(tmem, o1)!!;
	assert(s1 == `{"name":"client"}`, "absent optional is omitted, got: %s", s1);

	// explicit null
	info.version.set_null();
	Object* o2 = info.to_object(tmem);
	String s2 = json::marshal_try(tmem, o2)!!;
	assert(s2.contains(`"version":null`), "explicit null is written, got: %s", s2);

	// value
	info.version.set("1.0");
	Object* o3 = info.to_object(tmem);
	String s3 = json::marshal_try(tmem, o3)!!;
	assert(s3.contains(`"version":"1.0"`), "value is written, got: %s", s3);

	// the three states survive decoding as well
	ClientInfo back = lsp_types::decode_client_info(tmem, o1)!!;
	assert(!back.version.present, "absent stays undefined after decode");
	assert(!back.version.has_value(), "has_value() is false for undefined");
	assert(!back.version.get().has_value, "Maybe is empty for undefined");
	assert(back.version.or("fallback") == "fallback", "or() falls back for undefined");

	ClientInfo back_null = lsp_types::decode_client_info(tmem, o2)!!;
	assert(back_null.version.present && back_null.version.is_null, "null stays null after decode");

	ClientInfo back_val = lsp_types::decode_client_info(tmem, o3)!!;
	assert(back_val.version.has_value(), "value stays a value after decode");
	maybe::Maybe{String} found = back_val.version.get();
	assert(found.has_value, "Maybe is non-empty for a value");
	assert(found.value == "1.0", "Maybe carries the decoded value");
}

// ------------------------------------------------- required nullable properties
fn void test_initialize_params() @test
{
	String src = `{"processId":1234,"clientInfo":{"name":"test-client","version":"1.0"},"rootUri":null,"capabilities":{},"workspaceFolders":[{"uri":"file:///a","name":"a"}]}`;
	Object* o = json::parse(tmem, src)!!;
	InitializeParams p = lsp_types::decode_initialize_params(tmem, o)!!;

	assert(p.process_id.kind == InitializeParamsProcessIdKind.INTEGER, "processId tagged INTEGER");
	assert(p.process_id.integer == 1234, "processId value");
	assert(p.client_info.has_value(), "clientInfo present with a value");
	assert(p.client_info.value.name == "test-client", "clientInfo.name");
	assert(p.root_uri.kind == InitializeParamsRootUriKind.NONE, "rootUri decoded as null");
	assert(!p.locale.present, "absent locale stays undefined");
	assert(p.workspace_folders.has_value(), "workspaceFolders present");
	assert(p.workspace_folders.value.kind == WorkspaceFoldersInitializeParamsWorkspaceFoldersKind.WORKSPACE_FOLDER_LIST,
		"workspaceFolders tagged as a list");
	assert(p.workspace_folders.value.workspace_folder_list.len == 1, "one workspace folder");
	assert(p.workspace_folders.value.workspace_folder_list[0].name == "a", "workspace folder name");

	Object* e = p.to_object(tmem);
	String out = json::marshal_try(tmem, e)!!;
	assert(out.contains(`"processId":1234`), "re-encoded processId");
	assert(out.contains(`"rootUri":null`), "explicit null rootUri survives");
	assert(!out.contains(`"locale"`), "undefined locale still omitted");

	InitializeParams q = lsp_types::decode_initialize_params(tmem, e)!!;
	assert(q.process_id.integer == 1234, "round-tripped processId");
	assert(q.root_uri.kind == InitializeParamsRootUriKind.NONE, "round-tripped null rootUri");
	assert(!q.locale.present, "round-tripped absent locale");
}

fn void test_missing_required_field() @test
{
	Object* o = json::parse(tmem, `{"character":1}`)!!;
	Position? bad = lsp_types::decode_position(tmem, o);
	if (catch err = bad)
	{
		assert(err == lsp_types::MISSING_FIELD, "missing required key raises MISSING_FIELD");
	}
	else
	{
		assert(false, "decoding a Position without line should fail");
	}
}

// ------------------------------------------------------------- or (union) types
fn void test_content_change_variants() @test
{
	Object* whole = json::parse(tmem, `{"text":"hello"}`)!!;
	TextDocumentContentChangeEvent w = lsp_types::decode_text_document_content_change_event(tmem, whole)!!;
	assert(w.kind == TextDocumentContentChangeEventKind.TEXT_DOCUMENT_CONTENT_CHANGE_WHOLE_DOCUMENT,
		"change without range is tagged WHOLE_DOCUMENT");
	assert(w.text_document_content_change_whole_document.text == "hello", "whole text");

	Object* partial_obj = json::parse(tmem,
		`{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}},"text":"hello"}`)!!;
	TextDocumentContentChangeEvent pc = lsp_types::decode_text_document_content_change_event(tmem, partial_obj)!!;
	assert(pc.kind == TextDocumentContentChangeEventKind.TEXT_DOCUMENT_CONTENT_CHANGE_PARTIAL,
		"change with range is tagged PARTIAL");
	assert(pc.text_document_content_change_partial.range.end.character == 5, "partial range end");

	Object* e = pc.to_object(tmem);
	String out = json::marshal_try(tmem, e)!!;
	assert(out.contains(`"range"`) && out.contains(`"text":"hello"`), "partial re-encodes range+text");
}

fn void test_union_mismatch() @test
{
	// DocumentHighlightKind is integer | string: an array matches neither variant.
	Object* arr = json::parse(tmem, `[1,2,3]`)!!;
	MarkedString? bad = lsp_types::decode_marked_string(tmem, arr);
	if (catch err = bad)
	{
		assert(err == lsp_types::TYPE_MISMATCH, "unmatched union raises TYPE_MISMATCH");
	}
	else
	{
		assert(false, "array is not a MarkedString");
	}
}

fn void test_union_with_literal_variant() @test
{
	// SemanticTokensOptions.range is `boolean | { start, end }`.
	Object* empty = json::parse(tmem, `{}`)!!;
	SemanticTokensOptionsRange r = lsp_types::decode_semantic_tokens_options_range(tmem, empty)!!;
	assert(r.kind == SemanticTokensOptionsRangeKind.SEMANTIC_TOKENS_OPTIONS_RANGE_ITEM,
		"empty object matches the literal variant");

	Object* flag = json::parse(tmem, `true`)!!;
	SemanticTokensOptionsRange b = lsp_types::decode_semantic_tokens_options_range(tmem, flag)!!;
	assert(b.kind == SemanticTokensOptionsRangeKind.BOOLEAN, "boolean matches the boolean variant");
	assert(b.boolean, "boolean value");
}

// ---------------------------------------------------------------- maps
fn void test_workspace_edit_map() @test
{
	TextEdit te;
	te.range.start.line = 2;
	te.range.start.character = 0;
	te.range.end.line = 2;
	te.range.end.character = 4;
	te.new_text = "bye";

	TextEdit[] edits = alloc::new_array(tmem, TextEdit, 1);
	edits[0] = te;

	map::HashMap{String, TextEdit[]} changes;
	changes.init(tmem);
	changes.set("file:///tmp/a.c3", edits);

	WorkspaceEdit we;
	we.changes.set(changes);

	Object* o = we.to_object(tmem);
	String s = json::marshal_try(tmem, o)!!;
	assert(s.contains(`"changes"`) && s.contains("file:///tmp/a.c3"), "changes map encoded");
	assert(s.contains(`"newText":"bye"`), "TextEdit newText encoded");

	WorkspaceEdit v = lsp_types::decode_workspace_edit(tmem, o)!!;
	assert(v.changes.has_value(), "changes decoded");
	assert(v.changes.value.len() == 1, "one map entry");
	if (try TextEdit[] got = v.changes.value.get("file:///tmp/a.c3"))
	{
		assert(got.len == 1 && got[0].new_text == "bye", "map value decoded");
	}
	else
	{
		assert(false, "map lookup should succeed");
	}
}

// ----------------------------------------------------- enums of both flavours
fn void test_diagnostics() @test
{
	PublishDiagnosticsParams params;
	params.uri = "file:///tmp/b.c3";
	Diagnostic d;
	d.range.start.line = 1;
	d.range.start.character = 2;
	d.range.end.line = 1;
	d.range.end.character = 6;
	d.message.kind = DiagnosticMessageKind.STRING;
	d.message.string = "unused variable";
	d.severity.set(DiagnosticSeverity.ERROR);
	params.diagnostics = alloc::new_array(tmem, Diagnostic, 1);
	params.diagnostics[0] = d;

	Object* o = params.to_object(tmem);
	String s = json::marshal_try(tmem, o)!!;
	assert(s.contains(`"severity":1`), "constset severity encodes as a number");
	assert(s.contains(`"message":"unused variable"`), "union message encodes as a bare string");
	assert(!s.contains(`"version"`), "absent version omitted");

	PublishDiagnosticsParams v = lsp_types::decode_publish_diagnostics_params(tmem, o)!!;
	assert(v.diagnostics.len == 1, "one diagnostic");
	assert(v.diagnostics[0].severity.value == DiagnosticSeverity.ERROR, "constset round-trips");
	assert(v.diagnostics[0].message.kind == DiagnosticMessageKind.STRING, "union tagged STRING");
	assert(v.diagnostics[0].message.string == "unused variable", "message text round-trips");
	assert(!v.version.present, "version stays undefined");
}

fn void test_string_enum() @test
{
	assert(lsp_types::SEMANTIC_TOKEN_TYPES_NAMESPACE == "namespace", "string enum constant");
	assert(lsp_types::SEMANTIC_TOKEN_TYPES_STRUCT == "struct", "string enum constant");

	// open set: a value outside the spec must survive decoding untouched
	Object* o = json::parse(tmem, `{"tokenTypes":["namespace","vendor-specific"],"tokenModifiers":[]}`)!!;
	SemanticTokensLegend legend = lsp_types::decode_semantic_tokens_legend(tmem, o)!!;
	assert(legend.token_types.len == 2, "two token types");
	assert(legend.token_types[1] == "vendor-specific", "unknown string enum value is preserved");
}

// ------------------------------------------------- recursive type
fn void test_selection_range_chain() @test
{
	SelectionRange root;
	root.range.start.line = 0;
	root.range.end.line = 5;
	root.parent.set(alloc::new(tmem, SelectionRange));
	root.parent.value.range.start.line = 1;
	root.parent.value.range.end.line = 1;
	root.parent.value.parent.clear();

	Object* o = root.to_object(tmem);
	String s = json::marshal_try(tmem, o)!!;
	assert(s.contains(`"parent"`), "nested parent encoded");

	SelectionRange v = lsp_types::decode_selection_range(tmem, o)!!;
	assert(v.parent.has_value(), "parent pointer decoded");
	if (v.parent.has_value())
	{
		assert(!v.parent.value.parent.present, "nested parent absent");
	}
}

// ------------------------------------------------- opaque LSPAny passthrough
fn void test_lsp_any() @test
{
	// ExecuteCommandResult is `LSPAny | null`, so the DOM node must pass through untouched.
	Object* raw = json::parse(tmem, `{"anything":[1,2,{"deep":true}]}`)!!;
	ExecuteCommandResult r = lsp_types::decode_execute_command_result(tmem, raw)!!;
	assert(r.kind == ExecuteCommandResultKind.LSPANY, "arbitrary JSON is tagged LSPANY");

	Object* encoded = r.to_object(tmem);
	String a = json::marshal_try(tmem, raw)!!;
	String b = json::marshal_try(tmem, encoded)!!;
	assert(a == b, "LSPAny round-trips byte for byte");

	Object* nothing = json::parse(tmem, `null`)!!;
	ExecuteCommandResult n = lsp_types::decode_execute_command_result(tmem, nothing)!!;
	assert(n.kind == ExecuteCommandResultKind.NONE, "JSON null maps to the NONE tag");
	assert(n.to_object(tmem).is_null(), "NONE encodes back to JSON null");
}

// ------------------------------------------------------ minimal constructors
fn void test_blank_values() @test
{
	ServerCapabilities caps = lsp_types::blank_server_capabilities(tmem);
	Object* o = caps.to_object(tmem);
	String s = json::marshal_try(tmem, o)!!;
	assert(s == "{}", "a blank ServerCapabilities has no properties, got: %s", s);

	WorkspaceEdit edit = lsp_types::blank_workspace_edit(tmem);
	assert(!edit.changes.present, "blank leaves optional maps undefined");

	Diagnostic d = lsp_types::blank_diagnostic(tmem);
	assert(!d.severity.present, "blank leaves optional constsets undefined");
	assert(d.message.kind == DiagnosticMessageKind.STRING, "blank picks a scalar union variant");
}

// ------------------------------------------------------------ method metadata
fn void test_method_tables() @test
{
	assert(lsp_types::method_kind("textDocument/definition") == MethodKind.TEXT_DOCUMENT_DEFINITION,
		"method_kind resolves a request");
	assert(lsp_types::method_kind("textDocument/didOpen") == MethodKind.TEXT_DOCUMENT_DID_OPEN,
		"method_kind resolves a notification");
	assert(lsp_types::method_kind("chat/unknown") == MethodKind.UNKNOWN, "unknown method");

	assert(lsp_types::method_name(MethodKind.TEXT_DOCUMENT_HOVER) == "textDocument/hover", "method_name");
	assert(lsp_types::method_name(MethodKind.UNKNOWN) == "", "unknown method has no name");

	MethodInfo info = lsp_types::method_info(MethodKind.TEXT_DOCUMENT_HOVER);
	assert(info.name == "textDocument/hover", "method_info name");
	assert(info.is_request, "hover is a request");
	assert(info.params_type == "HoverParams", "method_info params type, got: %s", info.params_type);
	assert(info.result_type.contains("Hover"), "method_info result type");

	MethodInfo note = lsp_types::method_info(MethodKind.TEXT_DOCUMENT_DID_OPEN);
	assert(!note.is_request, "didOpen is a notification");
	assert(!lsp_types::is_request_kind(MethodKind.TEXT_DOCUMENT_DID_OPEN), "is_request_kind false");
	assert(lsp_types::is_request_kind(MethodKind.TEXT_DOCUMENT_HOVER), "is_request_kind true");
}
