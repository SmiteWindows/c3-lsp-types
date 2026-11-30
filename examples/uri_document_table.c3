//! A server loop that keeps a document table and publishes diagnostics.
//!
//! Every key and every member below is an `alias ... = String` from the
//! metaModel (`DocumentUri`, `Uri`, `LanguageKind`, `MarkupKind`). Because C3
//! `alias` is a transparent alias, none of this needs a conversion: the uri a
//! client sends is the uri we store, compare, slice and send back.
//!
//! Build & run from the project root:
//!
//! ```text
//! c3c build uri-demo && out/uri-demo.exe
//! ```

module uri_document_table;

import lsp_types;
import lsp_rpc;
import std::collections::map;
import std::collections::object;
import std::encoding::json;
import std::io;

const String TODO_MARKER = "TODO";

<* A server only accepts absolute `file:` URIs; reject everything else at the boundary. *>
fn bool is_file_uri(lsp_types::DocumentUri uri) @inline
{
	return uri.starts_with("file:///");
}

<* The path half of a `file:///` URI -- still a plain `String`, no wrapper to unwrap. *>
fn String path_of(lsp_types::DocumentUri uri) @inline
{
	return uri[8..];
}

<* Byte offset -> LSP `Position`. ASCII keeps byte, UTF-16 and code point columns equal. *>
fn lsp_types::Position position_at(String text, sz offset)
{
	uint line = 0;
	sz line_start = 0;
	for (sz i = 0; i < offset; i++)
	{
		if (text[i] == '\n')
		{
			line++;
			line_start = i + 1;
		}
	}
	return { .line = line, .character = (uint)(offset - line_start) };
}

<*
 Diagnostic message is `string | MarkupContent`: pick an arm, then hand it over.
 Here the markdown arm renders nicer in editors that support it.
*>
fn lsp_types::Diagnostic[] diagnose(String text)
{
	lsp_types::Diagnostic[] result;
	if (!text.contains(TODO_MARKER)) return result;
	sz at = text.index_of(TODO_MARKER) ?? 0;

	lsp_types::Position start = position_at(text, at);
	lsp_types::MarkupContent body = {
		.kind = lsp_types::MARKUP_KIND_MARKDOWN,
		.value = "**TODO** left in the buffer.",
	};
	lsp_types::DiagnosticMessage message = {
		.kind = lsp_types::DiagnosticMessageKind.MARKUP_CONTENT,
		.markup_content = body,
	};
	lsp_types::Position stop = { .line = start.line, .character = start.character + 4 };
	lsp_types::Range range = { .start = start, .end = stop };

	// Only the required members go in the literal; the optional ones are `Field{T}`.
	lsp_types::Diagnostic d = {
		.range = range,
		.message = message,
	};
	d.severity.set(lsp_types::DiagnosticSeverity.HINT);
	d.source.set("uri-document-table");
	// `{ d }` would be a *stack* array: it dies with this frame. Allocate it.
	lsp_types::Diagnostic[] one = mem::new_array(lsp_types::Diagnostic, 1);
	one[0] = d;
	return one;
}

fn void publish(lsp_types::DocumentUri uri, lsp_types::TextDocumentItem doc)
{
	lsp_types::PublishDiagnosticsParams params = { .uri = uri, .diagnostics = diagnose(doc.text) };
	params.version.set(doc.version);
	Object* payload = params.to_object(tmem);
	String body = json::marshal_try(tmem, payload)!!;

	Object* notification = lsp_rpc::notification_message(tmem, "textDocument/publishDiagnostics", payload);
	String frame = lsp_rpc::encode(tmem, json::marshal_try(tmem, notification)!!);
	io::printfn("  <- %d diagnostics, %d-byte frame", params.diagnostics.len, frame.len);
	io::printfn("     %s", body);
}

fn void main()
{
	// What a client would put on the wire, in this order.
	String[] inbox =
	{
		`{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///work/a.c3","languageId":"c3","version":1,"text":"fn void main() {}\n// TODO: say hi\n"}}}`,
		`{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///work/a.c3","version":2},"contentChanges":[{"text":"fn void main() {}\n"}]}}`,
		`{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"untitled:Untitled-1","languageId":"c3","version":1,"text":"TODO"}}}`,
	};

	// The whole table: a `DocumentUri` key is a `String` key.
	map::HashMap{lsp_types::DocumentUri, lsp_types::TextDocumentItem} docs;

	foreach (wire_in : inbox)
	{
		// ---- framing: wire bytes -> one JSON body
		lsp_rpc::Frame frame = lsp_rpc::first_frame(lsp_rpc::encode(tmem, wire_in))!!;
		Object* message = json::parse(tmem, frame.body)!!;
		String method = message.get_string("method") ?? "";
		Object* params_json = message.get("params")!!;
		io::printfn("%s", method);

		if (method == "textDocument/didOpen")
		{
			lsp_types::DidOpenTextDocumentParams params =
				lsp_types::decode_did_open_text_document_params(tmem, params_json)!!;
			lsp_types::DocumentUri uri = params.text_document.uri;
			if (!is_file_uri(uri))
			{
				io::printfn("  rejected %s: not a file: URI", uri);
				continue;
			}
			io::printfn("  open %s (%s) v%d, %d bytes",
				path_of(uri), params.text_document.language_id,
				params.text_document.version, params.text_document.text.len);
			docs.set(uri, params.text_document);
			publish(uri, params.text_document);
		}
		else if (method == "textDocument/didChange")
		{
			lsp_types::DidChangeTextDocumentParams params =
				lsp_types::decode_did_change_text_document_params(tmem, params_json)!!;
			lsp_types::DocumentUri uri = params.text_document.uri;
			lsp_types::TextDocumentItem* doc = docs.get_ref(uri) ?? null;
			if (doc == null)
			{
				io::printfn("  unknown document %s", uri);
				continue;
			}
			// This server asks for full sync, so only the whole-document arm applies.
			foreach (change : params.content_changes)
			{
				if (change.kind == lsp_types::TextDocumentContentChangeEventKind.TEXT_DOCUMENT_CONTENT_CHANGE_WHOLE_DOCUMENT)
				{
					doc.text = change.text_document_content_change_whole_document.text;
				}
			}
			doc.version = params.text_document.version;
			io::printfn("  changed %s -> v%d", path_of(uri), doc.version);
			publish(uri, *doc);
		}
	}

	// A uri is just a string, so equality against a literal needs no helper.
	lsp_types::TextDocumentItem* kept = docs.get_ref("file:///work/a.c3") ?? null;
	if (kept != null)
	{
		io::printfn("table holds %s v%d", kept.uri, kept.version);
	}
}
