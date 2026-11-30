//! Behaviour tests for the `@Since` attribute in `src/lsp_types.c3`.
//!
//! A plain `@since "3.16.0"` annotation is documentation the compiler drops; the
//! `@Since("3.16.0")` attribute macro lowers to `@tag("since", ...)` and survives.
//! These tests are the proof: every read below goes through reflection, so a tag
//! that failed to attach is a missing tag, not a silent no-op.

module lsp_since_test;

import lsp_types;

fn void test_struct_declaration_tag() @test
{
	assert((String)lsp_types::CallHierarchyPrepareParams::get_tag("since") == "3.16.0",
		"a struct keeps the version the metaModel gives it");
	assert((String)lsp_types::ClientFoldingRangeOptions::get_tag("since") == "3.18.0",
		"and a later one keeps its own");
}

fn void test_constset_declaration_tag() @test
{
	// A constset does not take attributes from its doc block, so the tag sits after
	// the name; without that placement this read fails.
	assert((String)lsp_types::DiagnosticTag::get_tag("since") == "3.15.0",
		"an integer enumeration carries its version");
	assert((String)lsp_types::SymbolTag::get_tag("since") == "3.16",
		"two-part versions survive as written");
}

fn void test_untagged_declaration_has_no_tag() @test
{
	assert(!lsp_types::Range::has_tag("since"), "a 3.0 type carries no version at all");
	assert(!lsp_types::Position::has_tag("since") == false,
		"Position does carry one: 3.17.0 added negotiated position encoding");
	assert((String)lsp_types::Position::get_tag("since") == "3.17.0",
		"and it is the version from the metaModel, not the prose around it");
}

fn void test_member_tag() @test
{
	assert((String)$reflect(lsp_types::FoldingRange.collapsed_text).get_tag("since") == "3.17.0",
		"a member carries the version of the property, not of its struct");
	assert((String)$reflect(lsp_types::InitializeParams.locale).get_tag("since") == "3.16.0",
		"which works the same on an optional member");
}

fn void test_member_without_tag() @test
{
	assert(!$reflect(lsp_types::Position.line).has_tag("since"),
		"a member the metaModel does not version carries no tag");
	assert($reflect(lsp_types::Position.line).has_tag("json"),
		"and still carries its wire key");
}

fn void test_union_wrapper_tag() @test
{
	assert((String)lsp_types::DocumentFilter::get_tag("since") == "3.17.0",
		"an untagged-union wrapper is a struct too, and keeps its version");
}

fn String collapsed_text_since() @inline
{
	// The shape a server uses to gate a feature: the tag is read at compile time,
	// so a version check costs nothing at run time and cannot disagree with itself.
	$if $reflect(lsp_types::FoldingRange.collapsed_text).has_tag("since"):
		return (String)$reflect(lsp_types::FoldingRange.collapsed_text).get_tag("since");
	$else
		return "";
	$endif
}

fn void test_compile_time_branch() @test
{
	assert(collapsed_text_since() == "3.17.0", "a tag is readable in a compile-time branch");
}

fn void test_every_tag_is_a_version() @test
{
	// The tag is spliced from the metaModel, so it has to stay a bare version: a note
	// such as "3.18.0 ServerInfo type name added." must not leak into the tag, or a
	// comparison against a negotiated version would never match.
	String[] tags =
	{
		(String)lsp_types::ServerInfo::get_tag("since"),
		(String)lsp_types::ClientInfo::get_tag("since"),
		(String)lsp_types::Position::get_tag("since"),
		(String)lsp_types::DiagnosticTag::get_tag("since"),
	};
	foreach (tag : tags)
	{
		assert(tag.len > 2, "a tag is never empty");
		assert(tag.contains("."), "a tag looks like a version");
		assert(!tag.contains(" "), "prose stays in the doc comment");
	}
}

