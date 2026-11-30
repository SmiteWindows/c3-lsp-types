//! End-to-end demo: one `initialize` request frames, decodes, and answers.
//!
//! Build & run from the project root:
//!
//! ```text
//! c3c build example && out/example.exe
//! ```

module initialize_demo;

import lsp_types;
import lsp_rpc;
import std::collections::maybe;
import std::collections::object;
import std::encoding::json;
import std::io;

fn void main()
{
	// ---- 1) base protocol: a client's JSON-RPC text inside one frame
	String envelope =
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":4242,"rootUri":"file:///work","capabilities":{}}}`;
	String wire = lsp_rpc::encode(tmem, envelope);
	lsp_rpc::Frame frame = lsp_rpc::first_frame(wire)!!;
	io::printfn("framed %d bytes of payload", frame.body.len);

	// ---- 2) JSON text -> DOM
	Object* message = json::parse(tmem, frame.body)!!;
	String method = message.get_string("method") ?? "";
	Object* params_json = message.get("params")!!;

	// ---- 3) method dispatch table, generated from the metaModel
	MethodKind kind = lsp_types::method_kind(method);
	MethodInfo info = lsp_types::method_info(kind);
	io::printfn("%s is a %s: params %s -> result %s",
		info.name, info.is_request ? "request" : "notification",
		info.params_type, info.result_type);

	// ---- 4) DOM -> strongly typed params
	InitializeParams params = lsp_types::decode_initialize_params(tmem, params_json)!!;

	if (params.process_id.kind == InitializeParamsProcessIdKind.INTEGER)
	{
		io::printfn("client pid = %d", params.process_id.integer);
	}
	String root = params.root_uri.kind == InitializeParamsRootUriKind.DOCUMENT_URI
		? params.root_uri.document_uri
		: "(none)";
	io::printfn("root uri = %s", root);

	// Optional properties: `get()` is non-faulting, it returns an empty Maybe.
	maybe::Maybe{String} locale = params.locale.get();
	if (locale.has_value)
	{
		io::printfn("locale = %s", locale.value);
	}

	// ---- 5) typed result -> DOM -> text, starting from a blank instance
	InitializeResult result = lsp_types::blank_initialize_result(tmem);
	result.capabilities.position_encoding.set(lsp_types::POSITION_ENCODING_KIND_UTF8);

	// `hoverProvider` is `boolean | HoverOptions`; tag the variant, then assign.
	ServerCapabilitiesHoverProvider hover;
	hover.kind = ServerCapabilitiesHoverProviderKind.BOOLEAN;
	hover.boolean = true;
	result.capabilities.hover_provider.set(hover);

	ServerInfo server_info;
	server_info.name = "c3-lsp-types";
	server_info.version.set("0.5.1");
	result.server_info.set(server_info);

	String response = json::marshal_try(tmem, result.to_object(tmem))!!;
	io::printfn("result = %s", response);

	// ---- 6) envelope: the result goes back under the id the client used
	lsp_rpc::RequestId id = lsp_rpc::read_id(message)!!;
	Object* reply = lsp_rpc::response_message(tmem, id, result.to_object(tmem));
	String wire_reply = lsp_rpc::encode(tmem, json::marshal_try(tmem, reply)!!);
	io::printfn("reply = %d bytes, jsonrpc %s, id echoed",
		wire_reply.len, reply.get_string("jsonrpc")!!);
}

