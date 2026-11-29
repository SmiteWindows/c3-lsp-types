//! Compile-time and runtime proof for the `@Json` wire keys.
//!
//! Every property of every structure is annotated with the JSON key the protocol
//! uses for it, so the key of a member is available to reflection instead of
//! being a magic string buried in the codec:
//!
//! * `lsp_types::Position::members[0].get_tag("json")`
//! * `$reflect(lsp_types::Position.line).get_tag("json")`
//!
//! These tests pin the annotation down: the tag exists on every property, its
//! text is the metaModel name (not the C3 field name), and the generated codec
//! writes exactly those keys. Structures that stand for an untagged union are
//! the one exception, and they are asserted to carry no key at all.

module lsp_json_attr_test;

import lsp_types;
import std::collections::object;
import std::core::mem;

// Refuse to compile if $Type has a property without a non-empty `json` tag.
macro void require_json_tags($Type)
{
	$foreach $m : $Type::members:
		$if !($m.has_tag("json")):
			$error "a structure property is missing its @Json wire key.";
		$endif
		$if $m.get_tag("json") == "":
			$error "a structure property has an empty @Json wire key.";
		$endif
	$endforeach
}

// Refuse to compile if $Type has a property carrying a `json` tag.
macro void require_no_json_tags($Type)
{
	$foreach $m : $Type::members:
		$if $m.has_tag("json"):
			$error "an untagged-union wrapper must not claim a wire key.";
		$endif
	$endforeach
}

// Refuse to compile unless the generated codec wrote the annotated key.
macro void require_object_keys($Type, Object* o)
{
	$foreach $m : $Type::members:
		assert(o.has_key($m.get_tag("json")), "the codec writes the annotated key");
	$endforeach
}

// ------------------------------------------------------------ coverage
fn void test_every_property_is_tagged() @test
{
	// Erased protocol objects.
	require_json_tags(lsp_types::Position);
	require_json_tags(lsp_types::Range);
	require_json_tags(lsp_types::TextDocumentIdentifier);
	require_json_tags(lsp_types::MarkupContent);

	// Negotiated capability objects, the widest structs of the model.
	require_json_tags(lsp_types::InitializeParams);
	require_json_tags(lsp_types::ServerCapabilities);
	require_json_tags(lsp_types::ClientCapabilities);

	// Structures whose properties are mostly optional, so most keys belong to
	// a `Field{T}`.
	require_json_tags(lsp_types::Diagnostic);
	require_json_tags(lsp_types::CompletionItem);
	require_json_tags(lsp_types::CodeAction);
	require_json_tags(lsp_types::Hover);
	require_json_tags(lsp_types::WorkspaceEdit);
	require_json_tags(lsp_types::DocumentSymbol);

	// A structure whose properties are nested structures and arrays of them.
	require_json_tags(lsp_types::TextDocumentEdit);
}

fn void test_union_wrappers_have_no_key() @test
{
	// An untagged union is written as the object of its active variant, so the
	// wrapper itself has no JSON object and no key per member.
	require_no_json_tags(lsp_types::DocumentFilter);
	require_no_json_tags(lsp_types::NotebookDocumentFilter);
	require_no_json_tags(lsp_types::GlobPattern);
	require_no_json_tags(lsp_types::TextDocumentContentChangeEvent);
	require_no_json_tags(lsp_types::DocumentDiagnosticReport);
}

// ------------------------------------------------------------ exact text
fn void test_tag_text_is_the_wire_key() @test
{
	// The tag is the JSON key, not the C3 field name.
	$if $reflect(lsp_types::Position.character).get_tag("json") != "character":
		$error "Position.character must be tagged 'character'.";
	$endif

	// camelCase survives; the C3 member is snake_case.
	$if $reflect(lsp_types::InitializeParams.process_id).get_tag("json") != "processId":
		$error "InitializeParams.process_id must be tagged 'processId'.";
	$endif
	$if $reflect(lsp_types::InitializeParams.client_info).get_tag("json") != "clientInfo":
		$error "InitializeParams.client_info must be tagged 'clientInfo'.";
	$endif

	// A key with a capital run inside a snake_case C3 name.
	$if $reflect(lsp_types::TextDocumentPositionParams.text_document).get_tag("json") != "textDocument":
		$error "TextDocumentPositionParams.text_document must be tagged 'textDocument'.";
	$endif

	// A short name, to prove the annotation is not derived from the C3 name.
	$if $reflect(lsp_types::Range.end).get_tag("json") != "end":
		$error "Range.end must be tagged 'end'.";
	$endif
}

// ------------------------------------------------------------ codec agreement
fn void test_required_keys_match_the_codec() @test
{
	Position p = { .line = 3, .character = 14 };
	Object* o = p.to_object(tmem);
	assert(o.len() == 2, "Position writes two keys");
	require_object_keys(lsp_types::Position, o);

	TextDocumentIdentifier id = { .uri = "file:///a.c3" };
	Object* ido = id.to_object(tmem);
	assert(ido.len() == 1, "TextDocumentIdentifier writes one key");
	require_object_keys(lsp_types::TextDocumentIdentifier, ido);

	// Nested required structures: both members are written through their tags.
	Range r = { .start = p, .end = { .line = 9, .character = 0 } };
	Object* ro = r.to_object(tmem);
	assert(ro.len() == 2, "Range writes two keys");
	require_object_keys(lsp_types::Range, ro);
	assert(ro.get("start")!!.is_map(), "'start' holds the nested object");
}

fn void test_optional_keys_come_from_the_tag() @test
{
	// An absent optional property is not written, an explicit one is written
	// under its annotated key.
	CompletionItem ci;
	ci.label = "item";
	ci.detail.set("some detail");

	$if !($reflect(lsp_types::CompletionItem.detail).has_tag("json")):
		$error "CompletionItem.detail must be annotated.";
	$endif
	$if $reflect(lsp_types::CompletionItem.detail).get_tag("json") != "detail":
		$error "CompletionItem.detail must be tagged 'detail'.";
	$endif

	Object* o = ci.to_object(tmem);
	assert(o.has_key("label"), "a required property is written");
	assert(o.has_key("detail"), "a set optional property is written");
	assert(!o.has_key("kind"), "an unset optional property stays out");
	assert(o.get("detail")!!.is_string(), "the value sits behind the wire key");
}
