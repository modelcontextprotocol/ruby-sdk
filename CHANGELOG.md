# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.16.0] - 2027-01-01

This release adds the poll mode of the Events extension (SEP-3415), which is Beta: a server describes its event types with `MCP::EventType`
and serves them with `events/list` and `events/poll`, and `MCP::Client#watch_events` follows a subscription from a cursor; the push and webhook modes are not part of it.
The OAuth client now exchanges an authorization code only when the authorization response carries a matching `iss`: a `callback_handler` has to return
`[code, state, iss]`, and an authorization server that sends no `iss` has to be named with the new `issuer:` keyword of `MCP::Client::OAuth::Provider`.
The Changed entries alter what earlier releases accepted or sent under the exceptions described in [VERSIONING.md](VERSIONING.md).

### Added

- Add the poll mode of the Events extension (#939)

### Changed

- Validate annotations given as a Hash to content classes (#913)
- Instrument requests that are refused before their dispatch (#918)
- Pass the locale on to a stdio server process (#922)
- Raise `AbstractMethodError` from the methods a subclass is to implement (#925)
- Refuse IPv6 ranges that carry an IPv4 address in OAuth discovery (#929)
- Treat names under `localhost` as loopback when refusing private destinations (#932)
- Match no resource template with a URI that holds a dot-dot segment or a NUL (#940)
- Keep the flags of the global configuration that a server's configuration does not set (#941)
- Read the whole `Host` header and require a scheme in the `Origin` (#942)
- Serve every POST under a modern protocol version header on the modern path (#947)
- Give each handler call its own copy of the `server_context` (#948)
- Require a token verifier to return an access token or nil (#957)
- Require the `iss` of an authorization response unless the provider names its issuer (#969)

### Fixed

- Redact the request from the errors the OAuth flow retains (#910)
- Run no frame that the stdio transport reads after it was closed (#911)
- Restart a stdio server that ends on the `server/discover` probe (#915)
- Keep the requested scope when a token response has none (#916)
- Resume an SSE stream after a network error (#917)
- Repeat only the refused message when a token expires during a request (#919)
- Keep `Rack::Deflater` from compressing the SSE responses (#920)
- End the keepalive thread of a GET stream with the stream (#921)
- Check whether an integer is a multiple without writing it out (#923)
- Recheck the token deadline of a `subscriptions/listen` stream right before a delivery writes to it (#924)
- Keep the token request parameters out of the `inspect` of the OAuth providers (#926)
- Keep response text out of two more OAuth errors (#927)
- Keep the JSON parser's message out of the errors for OAuth responses (#928)
- Say that the SSE stream ended when a failure ended it (#931)
- Use `uri.hostname` when connecting to JWKS and introspection endpoints (#933)
- Accept icons in `define_tool` and `define_prompt` (#934)
- Lock the era of a stdio connection from the messages of a batch (#938)
- Keep custom headers out of the errors of the HTTP client (#944)
- Name the missing `faraday` gem when the HTTP client is used (#945)
- Answer a name that is not a string without repeating it (#956)
- Keep the query of the server URL out of status and connection errors (#958)
- Send a refused request again with the tokens another request renewed (#959)
- Skip resumption when a modern HTTP stream closes before the response (#961)

## [1.15.0] - 2026-12-25

This release adds Server Cards (SEP-2127), which is Beta: `MCP::ServerCard` builds the public document that tells a client what a server is
and where to connect, and `MCP::ServerCard::Middleware` serves it.
It also adds helpers for MCP Apps templates (SEP-1865): `MCP::Apps.html_resource` serves the HTML of a user interface
with its `_meta.ui` (content security policy, permissions, domain), next to `resource_meta` and `html_contents`.
The Changed entries alter what earlier releases accepted or sent under the exceptions described in [VERSIONING.md](VERSIONING.md).

### Added

- Serve MCP Apps templates with their `_meta.ui` per SEP-1865 (#794)
- Add server-side support for Server Cards per SEP-2127 (#834)

### Changed

- Bind a sealed `requestState` to the principal it was issued to (#791)
- Stop recomputing schema-derived data on every `tools/call` (#793)
- Require HTTPS for the ID-JAG token exchange endpoint (#815)
- Report transport failures through the server configuration (#821)
- Match JSON Schema `pattern` closer to its ECMA-262 meaning (#822)
- Share the stdio read timeout across response frames (#833)
- Report the remaining failures through a given exception reporter (#841)
- Send the published OAuth resource unchanged (#855)
- Serialize annotations given as a Hash to a resource instance (#863)
- Limit the number of messages in a JSON-RPC batch (#870)
- Raise `RequestHandlerError` for a request that cannot be written as JSON (#882)
- Raise `ServerError` for a JSON-RPC error a modern server sends with a 400 or 404 (#887)
- Answer a handler that raises a `ScriptError` or a `SystemStackError` with an internal error (#888)
- Read a capabilities Hash with String keys in `MCP::Server::Capabilities.new` (#890)
- Send resource updates of a modern request only to listen streams (#894)
- Reject an input schema whose root type is not object (#905)
- Refuse Protected Resource Metadata that names no resource (#906)
- Refresh stored OAuth tokens only for the `resource` they were requested for (#907)
- Send a stored OAuth token only to the MCP server it was obtained for (#908)
- Limit the elements of tool call arguments to 25,000 by default with `max_tool_call_argument_elements`
- Resolve the references of a tool schema when it is compiled
- Refuse a tool schema that declares an OpenAPI dialect
- Leave the content keywords of a schema as annotations
- Validate the target of a schema reference once at each place of a value
- Give a pattern of a tool schema a time limit for one match

### Fixed

- Honor String keys in declared server capabilities (#797)
- Report current server info after it is changed (#801)
- Surface unreachable legacy authorization server metadata (#814)
- Validate the JSON-RPC envelope of `subscriptions/listen` (#817)
- Leave out tool arguments that `call` does not declare (#819)
- Keep the userinfo and query of a token endpoint out of OAuth errors (#823)
- Send the status notifications of a task one at a time (#827)
- Propagate transport failures from cancellable requests (#829)
- Release streamed modern requests on transport close (#831)
- Omit extra arguments for parameterless tools (#837)
- Enforce the stdio deadline while reading a response frame (#843)
- Refuse deferred subscription streams after transport close (#845)
- Keep later stdio responses from a cancelled request (#847)
- Keep one extensions key when the Tasks extension is declared (#851)
- Route stdio client replies to the request they answer (#853)
- Refuse `Accept` types the client marked with `q=0` (#857)
- Accept String argument keys in `prompts/get` (#858)
- Let class-based resources ask for input with an `input_required` result (#860)
- Accept an `MCP::Tool::Annotations` object as tool annotations (#861)
- Drop the trailing slash from an issuer path before building discovery URLs (#864)
- Serialize `MCP::Content` objects in tool responses (#865)
- Load skills from a directory on Windows (#868)
- Wait for an in-flight JWKS refetch on an unknown `kid` (#871)
- Refuse a `tools/list` result whose tools are not a list of objects (#872)
- Treat an `x-mcp-header` that is not valid UTF-8 as an invalid tool definition (#873)
- Call a tool that declares a header on a property whose name is not valid UTF-8 (#874)
- Copy the resource and resource template lists given to a server (#876)
- Refuse a token whose `exp`, `nbf` or `scope` claim is not valid UTF-8 (#877)
- Keep a server request whose id or method cannot be written back from failing the HTTP client (#878)
- Tell a client result that has an `error` member from a JSON-RPC error over HTTP (#879)
- Refuse a next cursor that is not a string (#881)
- Raise `TaskFailedError` for a failed task whose error is not an object (#883)
- Fill no elicitation defaults from a requested schema that is not an object (#884)
- Write the contents of a `resources_read_handler` like those of a class-based resource (#889)
- Refuse a token response without an access token that is a token (#891)
- Send a modern stdio connection no notification that needs a subscription (#892)
- Drop a stream whose write fails with any system call error and serve the others (#895)
- Answer a server request the stdio client does not serve with Method not found (#896)
- Write one message at a time to stdout in the stdio server transport (#897)
- Pass the argument Hash itself to a tool whose `call` takes it as a positional parameter (#898)
- Keep listening after open streams drop (#900)
- Reopen the listening stream after a new token (#902)
- Validate against a copy of the compiled tool schema

## [1.14.0] - 2026-12-16

This release adds the Tasks extension (SEP-2663), which is Beta: given a `task_augmentation:`, a server answers a `tools/call` with
a task that the client polls, answers and cancels, and a `task_store:` and a `subscription_bus:` let several processes serve it.
The Changed entries alter what earlier releases accepted or sent under the exceptions described in [VERSIONING.md](VERSIONING.md).

### Added

- Support the core of the Tasks extension (#745)
- Support the `scp` claim in OAuth token verifiers (#778)
- Drive task input through `tasks/update` and `input_required` (#781)
- Push task status notifications and require the routing header of the task methods (#789)
- Carry task events over the subscription bus (#805)

### Changed

- Index tools and prompts assigned after construction (#782)
- Require a tool name at registration (#784)
- Require a prompt name at registration (#786)
- Never mark a list handler's result for shared caches (#792)
- Never mark contents built for the request for shared caches by the server's `cache_scope` alone (#806)

### Fixed

- Match HTTP response media types case-insensitively (#771)
- Preserve string-keyed resource read results (#773)
- Pass an empty Hash to prompt templates when arguments are absent (#780)
- Normalize Symbol tool and prompt names (#788)
- Release pending requests when cancellation delivery fails (#799)
- Ignore an `Mcp-Session-Id` on modern requests in stateless mode (#808)

## [1.13.1] - 2026-12-08

This release fixes how the client and the server interoperate with other SDKs: tool calls without arguments, prompt arguments,
and annotations on content. The Changed entry alters what a tool returns under the exceptions described in [VERSIONING.md](VERSIONING.md).

### Changed

- Preserve explicit null structured tool results (#764)

### Fixed

- Forward template arguments in `get_prompt` (#753)
- Validate tool definitions before registration (#754)
- Forward metadata when defining a server prompt (#755)
- Guard optional discovery identity metadata (#756)
- Read sampling and roots capabilities through the shared lookup (#757)
- Reject false pagination cursors (#758)
- Isolate default completion results (#759)
- Omit absent arguments from client tool calls (#762)
- Validate stdio arguments before starting the process (#766)
- Isolate subscription listener reporting failures (#768)
- Serialize `MCP::Annotations` given to content classes (#769)

## [1.13.0] - 2026-12-04

This release adds a pluggable subscription bus: given a `subscription_bus:` backed by a pub/sub system, the Streamable HTTP transport delivers
a change announced in one process to the `subscriptions/listen` streams that other processes hold. The client and the server also handle
malformed replies of their peer more strictly. The Changed entry rejects what earlier releases accepted under the exceptions described in [VERSIONING.md](VERSIONING.md).

### Added

- Add a pluggable subscription bus for `subscriptions/listen` streams (#744)

### Changed

- Validate transport timeouts and input round limits (#736)

### Fixed

- Unseal requestState tokens sealed with a fractional ttl (#714)
- Answer a server request whose client reply is malformed (#716)
- Check the ids of SSE messages in the HTTP client (#718)
- Handle malformed JSON-RPC errors in the client (#729)
- Honor cancellation in the input-required loop (#730)
- Enforce declared client capabilities and modes (#731)
- Treat a `null` or `false` `error` member of a client reply as an error on stdio (#732)
- Keep the private key and the headers out of `inspect` (#733)
- Keep the error code of a refusal that quotes bytes that are not valid UTF-8 (#734)
- Validate object results before reading client responses (#738)
- Read an elicitation mode the same way in `require_client_capability!` and name the mode a client left out (#742)
- Keep a delivery going when the exception reporter raises for one stream (#743)
- Match resource templates in linear time (#760)

## [1.12.0] - 2026-11-28

This release adds `tools_list_handler`, a block that returns the tools for a request, so the visible tools can depend on the caller.
With `stream_request_notifications: true`, the Streamable HTTP transport delivers the notifications of an MCP 2026-07-28 request
as they are emitted. The Changed entry rejects what earlier releases accepted under the exceptions described in [VERSIONING.md](VERSIONING.md):
registering a resource or a resource template without a member the specification requires now raises `ArgumentError`.

### Added

- Add a `tools_list_handler` for context-dependent tool lists (#690)
- Stream the notifications of a request as they are emitted (#703)
- Add `Content::ResourceLink` class for resource link content type (#710)

### Changed

- Refuse a resource registered without a member the spec requires (#711)

### Fixed

- Answer Invalid params when tool or prompt arguments are not an object (#691)
- Cancel in-flight requests when their session ends (#692)
- Keep a session with a request in flight from idle expiry (#695)
- Pass the access token to a handler the legacy `input_required` shim re-runs (#696)
- Send no error response to a cancelled request (#697)
- Refuse a duplicate SSE request that loses the stream claim (#699)
- Answer Invalid params for the remaining malformed `params` (#701)
- Refuse a request whose session ends while it is admitted (#705)
- Honor cancellation throughout the legacy `input_required` shim (#707)
- Name a `resources/read` request by its URI alone (#719)
- Release a request that `around_request` stops before its handler (#720)

## [1.11.0] - 2026-11-19

This release lets the Streamable HTTP transport resume the SSE streams of the handshake lifecycle (SEP-1699): given an `event_store:`,
it gives each event an id, and a client that reconnects with `Last-Event-ID` receives the events it missed, including the remaining
notifications and the response of a request still running. A handler can close its connection with `server_context.close_sse_stream`
so a long operation does not hold one open. The SDK defines the store contract, and `examples/in_memory_event_store.rb` is one to copy.

### Added

- Resume SSE streams from `Last-Event-ID` in the Streamable HTTP transport (#681)
- Accept every `Origin` with `allowed_origins: :any` and keep the `Host` check (#685)

### Fixed

- Select the advertised authorization server by the stored issuer (#680)
- Validate the issuer of machine-to-machine providers as an issuer URL (#682)
- Accept names under `localhost` for the URLs Protected Resource Metadata publishes (#683)
- Answer 401 to a JWT whose header is not an object (#686)
- Validate required params for `resources/read` (#687)
- Refuse integer request ids beyond 128 bits (#688)

## [1.10.0] - 2026-11-11

This release validates the `Mcp-Param-*` headers of a tool call against its body (SEP-2243) and adds an optional `issuer:` to
the machine-to-machine OAuth providers. The Changed entries alter defaults under the exceptions described in [VERSIONING.md](VERSIONING.md):
the stdio client passes the server process a reduced environment, a stalled SSE stream is closed after `stream_write_timeout:` seconds,
and an elicitation reply that does not match its schema raises.

### Added

- Validate `Mcp-Param-*` headers against the tool call body (#654)
- Add an optional `issuer:` to machine-to-machine providers (#674)

### Changed

- Restrict the environment the stdio client passes to the server process (#665)
- Validate elicitation replies before returning them (#669)
- Drop a stream whose reader stalls instead of blocking its writers (#676)

### Fixed

- Autoload `MCP::ServerContext` from the gem entry point (#656)
- Keep HTTP client handler exception details local (#664)
- Validate JWT algorithms against verification keys (#666)
- Keep logging levels per session (#667)
- Isolate instrumentation data per request (#668)
- Scrub the header and body values echoed into error responses (#671)
- Refuse ids and method names that cannot be encoded (#672)
- Apply `max_message_bytes` to remaining HTTP client responses (#673)
- Stop requiring `base64` in the OAuth client (#678)

## [1.9.0] - 2026-11-03

This release adds the Skills extension (SEP-2640): a server publishes Agent Skills from a directory or a handler,
and the client lists, reads and verifies them against the manifest digests. It also keeps a tool's `_meta` and
other members on the client, stops the output schema default from overriding a root `$dynamicRef`, and answers
request headers and `_meta` values the server could not read with a client error instead of failing. The Changed
entry alters an answer on the wire under the exceptions described in [VERSIONING.md](VERSIONING.md).

### Added

- Add the Skills extension (SEP-2640) (#635)

### Changed

- Refuse a `_meta` that is not an object as invalid params (#651)

### Fixed

- Skip the reaper join when close runs on the reaper thread (#637)
- Parse request headers as bytes so invalid UTF-8 cannot raise (#639)
- Keep a tool's `_meta`, `title`, `icons`, and `execution` on the client (#641)
- Refuse a skill URI that is not valid UTF-8 and escape the echoed strings (#646)
- Recognize a root `$dynamicRef` when defaulting an output schema to an object (#649)
- Handle a `_meta` that is not an object without raising (#650)

## [1.8.2] - 2026-10-27

This release finishes the encoding fixes of 1.8.1 on the client and the HTTP transport, which no longer fail
a request or a stream on a frame or a reply they cannot encode. The Changed entry alters what
a `subscriptions/listen` stream honors under the exceptions described in [VERSIONING.md](VERSIONING.md):
a `resources_subscribe_handler` that raises for a URI now narrows the acknowledgement, and the handler runs
for listen streams without a matching `resources_unsubscribe_handler` call.

### Changed

- Consult the `resources_subscribe_handler` for the resource URIs of a `subscriptions/listen` stream (#632)

### Fixed

- Strip stdio client frames as bytes (#627)
- Skip a stdio ping whose id cannot be encoded (#628)
- Answer an HTTP request whose reply cannot be generated with Internal error (#629)
- Drop a buffered notification that cannot be generated (#630)
- Report failed session notifications through the server configuration (#631)

## [1.8.1] - 2026-10-21

This release brings the server's JSON-RPC framing and capability advertisement, and the HTTP client's handling
of an `initialize` answered over SSE, in line with the MCP specification. The Changed entries alter answers on
the wire, as fixes of incorrect conformance under the exceptions described in [VERSIONING.md](VERSIONING.md).
Only senders of null ids and client code that read the error event of a 4xx or 5xx SSE answer, which the client
now raises as `RequestHandlerError`, have to change. A stdio server also survives a frame it cannot strip, parse
or answer.

### Changed

- Refuse a request whose id is null and do not run a request method sent without an id (#612)
- Leave the id out of an error response when the request id cannot be read (#615)
- Return from `initialize` as soon as its SSE response arrives and raise on an error-status SSE answer in the HTTP client (#617)
- Leave `listChanged` and `subscribe` out of a stateless server's `initialize` result (#620)

### Fixed

- Answer a method of an undeclared capability with Method not found (#611)
- Accept any string as a request id (#613)
- Ignore empty members of the `Accept` header (#616)
- Keep Ruby 2.7 from warning about keywords in `StdioTransport` (#621)
- Keep the stdio server running when a reply cannot be encoded (#623)
- Treat a JSON key that is not valid UTF-8 as a parse error (#624)
- Strip stdio frames as bytes (#625)

## [1.8.0] - 2026-10-16

This release adds OAuth 2.1 resource server support to `StreamableHTTPTransport`: bearer tokens are verified
by a JWT or an RFC 7662 introspection verifier (or one of your own), requests without a valid token get RFC 6750
challenges, and a Rack middleware serves the RFC 9728 Protected Resource Metadata document; token issuance stays
with an external authorization server.
The bundled client transports now reject server messages that are not JSON-RPC 2.0, which rejects what earlier
releases accepted and ships in a minor release under the exceptions described in [VERSIONING.md](VERSIONING.md):
a server whose responses lack `"jsonrpc": "2.0"` has to send the member, since there is no opt-out.

### Added

- Add OAuth 2.1 resource server support (#545)
- Add a scope selector for OAuth authorization-code clients (#579)

### Changed

- Reject server messages that are not JSON-RPC 2.0 in the client transports (#590)

### Fixed

- Redact the `Authorization` header from the errors the HTTP transport retains (#591)
- Close a refused SSE stream outside the registry lock (#592)
- Let the session reaper finish before the transport closes (#593)
- Bound the `subscriptions/listen` teardown on transport close (#595)
- Close a failed `subscriptions/listen` stream only from the path that removed its entry (#596)
- Accept any 2xx acknowledgement of a notification in the HTTP client (#600)

## [1.7.0] - 2026-10-05

This release lets a web application finish the OAuth authorization in the request that receives the redirect,
bounds the `initialize` request a session retains and the resource URIs a `subscriptions/listen` stream retains,
validates icons given as Hashes through `MCP::Icon`, and repairs two `subscriptions/listen` cases: a request that
cannot be encoded is refused, and a removed stream is marked closed.
The two bounds and the icon validation reject what earlier releases accepted and ship in a minor release under
the exceptions described in [VERSIONING.md](VERSIONING.md); raise `max_initialize_request_bytes:` and
`max_resource_subscription_bytes:` (or set them to `nil`) where the byte bounds are too tight, and give Hash icons only
the `MCP::Icon` members with a valid `src`.

### Added

- Let a web application finish authorization in the request that receives the redirect (#573)
- Bound the resource URIs a `subscriptions/listen` stream retains (#582)
- Bound the `initialize` request a session retains (#583)

### Changed

- Validate icons given as Hashes through `MCP::Icon` (#586)

### Fixed

- Refuse `subscriptions/listen` requests that cannot be encoded (#585)
- Mark a removed `subscriptions/listen` stream closed (#587)

## [1.6.1] - 2026-09-27

This release makes the OAuth client parse `WWW-Authenticate` headers and URLs in linear time and repairs
the lifecycle of `subscriptions/listen` streams: same-id streams are served, a keepalive thread ends with its slot,
and the acknowledgement precedes the closing result.

### Fixed

- Replace authorization request parameters the endpoint URL already carries (#566)
- Serve `subscriptions/listen` streams that carry the same request id (#567)
- End a listen stream's keepalive thread when its slot is freed (#569)
- Parse the `WWW-Authenticate` challenge in linear time (#571)
- Keep the acknowledgement first when the transport closes during a listen registration (#574)
- Resolve dot segments in linear time when canonicalizing a URL (#575)

## [1.6.0] - 2026-09-21

This release lets an application configure, on the OAuth provider, the requests the flow makes to
the authorization server: `token_request_params:` adds the parameters a server requires beyond the grant itself,
and `http_client_customizer:` adds middleware to the connection the flow uses for discovery, registration,
and token requests, behind a guard that refuses a request leaving the origin the flow asked for.
The legacy 2025-03-26 discovery path is now taken only when the server publishes no Protected Resource Metadata:
a fetch that failed to reach the server, or that answered `5xx` or `429`, raises `Flow::MetadataUnreachableError` instead,
and the metadata served on that path must name the MCP server's origin as its `issuer`. The `client_credentials`
and `jwt-bearer` grants run on that path, and a stored refresh token no longer crashes their providers.
`MCP::Icon.new` now refuses an icon the specification's schema rejects, such as one without `src` or
with `sizes` given as a String.
Three entries under "Changed" reject what earlier releases accepted and ship in a minor release under
the exceptions described in [VERSIONING.md](VERSIONING.md).

### Added

- Add `token_request_params:` to let a provider add parameters to the token requests it makes (#555)
- Add `http_client_customizer:` to let a provider customize the HTTP client the OAuth flow uses (#560)

### Changed

- Validate the issuer of legacy authorization server metadata (#556)
- Surface unreachable Protected Resource Metadata instead of falling back to legacy discovery (#561)
- Validate the `src` and `sizes` of an icon against the specification (#563)

### Fixed

- Omit the body `client_id` from token requests that authenticate with HTTP Basic (#548)
- Preserve the token endpoint's `error` and `error_description` in the raised error (#549)
- Let the `client_credentials` and `jwt-bearer` grants run without Protected Resource Metadata (#557)
- Let providers without a CIMD URL reader refresh their tokens (#559)

## [1.5.1] - 2026-09-09

This release keeps the HTTP client working with json 3.0. That release accepts the options of `JSON.parse`
as keywords only, and Faraday's JSON response middleware, through 2.14.3, passes them as a positional Hash,
which Ruby 3 no longer converts, so every JSON body the client received failed as an internal error.
The client now parses response bodies itself, the way it already handled streamed ones, and no longer
registers the middleware. A malformed JSON body delivered whole by an adapter without streaming support
now raises `RequestHandlerError` with `error_type: :parse_error`, as the streamed path already did.

### Fixed

- Parse HTTP client response bodies without Faraday's JSON middleware, which json 3.0 breaks (#546)

## [1.5.0] - 2026-09-05

This release makes the client answer a server's `ping` with the empty result the specification requires.
Earlier clients replied with Method not found over Streamable HTTP and stayed silent over stdio,
so a server that checks liveness dropped their long-lived sessions. On the OAuth side,
the embedding application can refuse an authorization request through `authorization_request_validator`,
and stored tokens are refreshed only against the authorization server that issued them:
when the server named for a session differs, the client reauthorizes instead of refreshing,
and the validator sees the newly named server. Tokens stored by earlier releases carry no issuer and keep refreshing.

### Added

- Add `authorization_request_validator` to let the embedding application refuse an authorization request (#539)

### Fixed

- Answer server-to-client pings in the client (#541)

## [1.4.0] - 2026-08-28

This release repairs the `subscriptions/listen` stream. A host that buffers its responses,
the documented Rails controller pattern among them, can decline the method with
`serve_subscriptions_listen: false` instead of answering a modern client with a streaming body
it cannot render, and the stream's ordering guarantees are enforced: no notification reaches
a client before the acknowledgement, and none follows the graceful closing result.

### Added

- Add `serve_subscriptions_listen:` for hosts that cannot hold an SSE stream open (#533)

### Fixed

- Deliver `subscriptions/listen` notifications only after the acknowledgement (#532)
- Serialize `subscriptions/listen` writes so the graceful result is the final message (#535)

## [1.3.0] - 2026-08-22

User-facing documentation now lives on the documentation site at https://ruby.sdk.modelcontextprotocol.io,
and README.md keeps the quick start. Two entries under "Changed" reject traffic that earlier releases accepted
and ship in a minor release under the exceptions described in [VERSIONING.md](VERSIONING.md).

### Added

- Add a `resources_list_handler` for context-dependent resource lists (#509)
- Pass a handler-returned `_meta` through the subscribe result (#510)

### Changed

- Bound OAuth response bodies in the client (#520)
- Reject duplicate in-flight JSON-RPC request ids (#521)
- Move the documentation from README.md to the documentation site (#523)

## [1.2.0] - 2026-08-15

This release completes the SEP-2575 stateless lifecycle of the 2026-07-28 specification, together with
the SEP-2322, SEP-2549, and SEP-2243 features that revision builds on. Several entries under "Changed"
are incompatible with 1.1.0 and ship in a minor release under the spec-conformance and security exceptions
described in [VERSIONING.md](VERSIONING.md).

### Added

- Handle the SEP-2575 modern request envelope in the server core (#475)
- Serve both lifecycle eras over stdio with an era lock per SEP-2575 (#478)
- Serve the sessionless modern path over Streamable HTTP per SEP-2575 (#479)
- Finalize `server/discover` and add client modern lifecycle support per SEP-2575 (#480)
- Let handlers return multi round-trip `input_required` results per SEP-2322 (#481)
- Add `MCP::Elicitation::EnumSchema` builders per SEP-1330 (#482)
- Stamp the required `resultType` on modern results per SEP-2322 (#487)
- Enforce the modern lifecycle admission rules per SEP-2575 (#489)
- Stream modern request notifications and honor the envelope `logLevel` per SEP-2575 (#490)
- Expose the user-defined `server_context` in instrumentation data (#493)
- Serve the `subscriptions/listen` notification stream per SEP-2575 (#495)
- Add opt-in `requestState` sealing via `MCP::Server::RequestStateSecurity` (#496)
- Mirror `x-mcp-header` tool parameters into `Mcp-Param-*` headers per SEP-2243 (#498)
- Stamp the required cache hints on modern cacheable results per SEP-2549 (#499)
- Drive multi round-trip `input_required` results on the client per SEP-2322 (#500)
- Fulfill `input_required` results on the legacy wire per SEP-2322 (#501)

### Changed

- Align modern envelope validation with the finalized specification (#491)
- Require the `Mcp-Method` header on the modern path (#492)
- Bound server-to-client requests with a timeout (#502)
- Refuse server-to-client requests in the modern lifecycle per SEP-2575 (#503)
- Bound the total wait across SSE reconnection attempts (#504)
- Bound automatic pagination in the MCP client (#505)
- Reject modern-removed methods before the connection era locks (#511)
- Stop negotiating modern protocol versions through the `initialize` handshake (#516)

### Deprecated

- Warn on modern client connects that declare the Roots or Sampling capabilities deprecated per SEP-2577 (#406, #516)

### Fixed

- Stop leaking exception messages to clients via JSON-RPC error data (#486)
- Return Invalid Params for unknown prompts and missing prompt arguments (#517)
- Restrict OAuth discovery to same-origin metadata URLs and refuse private-network destinations

## [1.1.0] - 2026-08-01

### Added

- Support 2026-07-28 as the Latest Protocol Version (#476)
- Expose server tool annotations on MCP::Client::Tool (#445)

### Fixed

- Preserve explicit tool response content (#469)

## [1.0.0] - 2026-07-24

First stable release. The public API is now stable: breaking changes ship only in major releases,
apart from the narrow exceptions documented in [VERSIONING.md](VERSIONING.md).

### Added

- Add `ROADMAP.md` outlining the path toward SEP-1730 (#465)
- Add `VERSIONING.md` documenting the versioning and breaking-change policy (#466)

## [0.25.0] - 2026-07-18

### Added

- Support SEP-990 Cross-App Access via ID-JAG and the `jwt-bearer` grant (#454)
- Support client-side sampling via `MCP::Client#on_sampling` (#458)

### Fixed

- Reject notifications carrying an unknown or expired session (#455)
- Handle an `initialize` request sent without an ID (#456)
- Bound client-side message buffering in the HTTP transport (#459)
- Lowercase response header names in `StreamableHTTPTransport` (#460)

## [0.24.0] - 2026-07-12

### Added

- Support SSE reconnection per SEP-1699 in the HTTP client transport (#426)
- Validate the RFC 9207 `iss` authorization response parameter per SEP-2468 (#431)
- Support `private_key_jwt` client authentication for the `client_credentials` grant (#432)
- Recognize multi round-trip `input_required` results per SEP-2322 (#433)
- Add opt-in `ttlMs` / `cacheScope` cache hints to List and Read results per SEP-2549 (#436)
- Add `server/discover` and stateless lifecycle error codes per SEP-2575 (#438)
- Associate server-to-client requests with the originating client request per SEP-2260 (#440)
- Add server-side MCP Apps helpers per SEP-1865 (#441)
- Support client-side elicitation with SEP-1034 schema defaults (#443)
- Support class-based Resource and ResourceTemplate definitions (#447)

### Changed

- Bind stored client credentials to the authorization server issuer per SEP-2352 (#439)

### Fixed

- Handle non-object JSON-RPC messages without raising (#448)
- Perform SSE stream writes outside the session mutex (#449)
- Validate required params for `initialize` and `resources/subscribe` (#451)

## [0.23.0] - 2026-07-07

### Added

- Add a session-ownership hook to `StreamableHTTPTransport`

### Changed

- Require calling `MCP::Client#connect` before sending requests on stdio transport (#427)

### Deprecated

- Annotate Roots, Sampling, and Logging APIs as deprecated per SEP-2577 (#429)

### Fixed

- Fix an incorrect `result: null` response to an id-bearing notification message (#435)
- Validate `Host` and `Origin` headers to prevent DNS rebinding per MCP 2025-11-25
- Bound stateful session retention to prevent an initialize-flood DoS
- Bound stdio frame reads with `max_line_bytes`
- Bound request body and frame reads to prevent memory-exhaustion DoS

## [0.22.0] - 2026-06-27

### Added

- Add `audience` role validation for `MCP::Annotations` per MCP specification (#422)
- Send SEP-2243 `Mcp-Method` and `Mcp-Name` headers per MCP specification (#423)
- Support client-side `notifications/cancelled` per MCP specification (#425)

### Changed

- Conform Tool Schemas to JSON Schema 2020-12 per SEP-2106 (#417)

### Fixed

- Fix a `SyntaxError` on Ruby 2.7.0 caused by arguments forwarding syntax (#419)

## [0.21.0] - 2026-06-20

### Added

- Support capability extensions per SEP-2133 (#405)
- Add range validation for `MCP::Annotations#priority` per MCP specification (#410)
- Isolate stateless requests in ephemeral sessions per SEP-2567 (#415)

### Changed

- Set OIDC `application_type` on Dynamic Client Registration per SEP-837 (#408)
- Fall back to legacy 2025-03-26 OAuth discovery for servers without PRM (#414)

## [0.20.0] - 2026-06-14

### Added

- Support W3C Trace Context Propagation via `_meta` per SEP-414 (#397)
- Support OAuth `client_credentials` grant in OAuth client (#399)
- Add `annotations` field to `MCP::Resource` and `MCP::ResourceTemplate` per MCP specification (#403)

### Changed

- Re-run OAuth flow on 403 `insufficient_scope` (step-up) (#368)
- Speed up `Tool::Schema` validation by 5x to 100x (#369)
- Use JSON-RPC error envelope for `StreamableHTTPTransport` errors (#371)
- Pin RFC 8414 default well-known suffix per SEP-2351 (#395)
- Default missing `MCP-Protocol-Version` to `2025-03-26` in `StreamableHTTPTransport` (#392)

### Fixed

- Preserve the request ID in invalid request error responses (#400)
- Standardize Resource Not Found errors on -32602 with URI data per SEP-2164 (#402)

## [0.19.0] - 2026-06-13

### Added

- Support Client ID Metadata Documents in OAuth client (#361)
- Request `offline_access` scope when supported (#365)
- Add `size` field to `MCP::Resource` per MCP specification (#393)

## [0.18.0] - 2026-05-30

### Added

- Support server-to-client `ping` per MCP specification (#358)

### Changed

- Warn on implicit stdio initialization (#338)
- Cache `Tool::Schema` validation to avoid re-validating identical schemas (#363)

### Fixed

- Fix case-sensitive `Accept` header comparison (#359)

## [0.17.0] - 2026-05-19

### Added

- Add OAuth 2.1 client support for MCP authorization flow (#353)

### Fixed

- Validate `MCP-Protocol-Version` header in `StreamableHTTPTransport` (#347)
- Reject duplicate `initialize` requests (#350)
- Reject non-Hash JSON-RPC bodies in `StreamableHTTPTransport` (#354)

## [0.16.0] - 2026-05-14

### Added

- Add opt-in tool output validation (#344)

### Changed

- Advertise JSON Schema 2020-12 dialect on emitted tool schemas (#342)

### Fixed

- Preserve client tool output schemas (#343)
- Fix missing `output_schema` argument in `define_tool` API (#301)

## [0.15.0] - 2026-05-05

### Added

- Support `notifications/cancelled` per MCP specification (#332)
- Add client-level `connect` for initialize handshake (#327)
- Add client-level `connect` handshake to stdio transport (#336)

### Changed

- Return tool argument validation failures as tool execution errors (#333)

### Removed

- Remove obsolete `MCP::Transports` module (#331)

## [0.14.0] - 2026-04-24

### Added

- Support pagination per MCP specification (#320)
- Support resource subscriptions per MCP specification (#313)
- Add `roots/list` and `notifications/roots/list_changed` support (#315)
- Support JSON response mode for `StreamableHTTPTransport` (#328)
- Add HTTP client close for explicit session termination (#326)
- Track `Mcp-Session-Id` and protocol version in HTTP client (#325)
- Support `ping` client API per MCP specification (#324)

### Fixed

- Handle 202 Accepted response in HTTP client (#323)

### Changed

- Parse SSE responses in HTTP client via `event_stream_parser` (#322)

## [0.13.0] - 2026-04-16

### Added

- Make `StreamableHTTPTransport` a Rack application (#263)
- Support `elicitation/create` per MCP specification (#312)
- Add `around_request` hook for request instrumentation (#309)
- Add `_meta` field to resource, content, and result classes (#310)

### Removed

- Remove `Server#create_sampling_message` direct call (#311)

## [0.12.0] - 2026-04-11

### Added

- Support customizing the Faraday client in `MCP::Client::HTTP` (#306)

### Changed

- Auto-set `server.transport` in `Transport#initialize` (#305)

### Fixed

- Validate Content-Type on POST requests (#304)

## [0.11.0] - 2026-04-06

### Added

- Support `sampling/createMessage` per MCP specification (#282)
- Support `completion/complete` per MCP specification (#289)

### Fixed

- Support POST response SSE streams for server-to-client messages (#294)
- Return protocol errors for invalid arguments and server errors (#285)
- Fix client methods silently swallowing JSON-RPC error responses (#281)
- Close streams outside mutex in session cleanup (#291)

## [0.10.0] - 2026-03-30

### Added

- Session expiry controls for `StreamableHTTPTransport` via `session_idle_timeout:` option (#268)

### Changed

- `ServerSession` for per-connection state (#275)

### Removed

- Remove `Server#notify_progress` broadcast API (#276)
- Remove undocumented handler override methods (#270)

### Fixed

- Reject POST requests without session ID in stateful mode (#274)

## [0.9.2] - 2026-03-27

### Fixed

- Use accessor method in `server_context_with_meta` instead of ivar (#273)
- Reject duplicate SSE connections with 409 to prevent stream hijacking

## [0.9.1] - 2026-03-23

### Added

- Allow `Client#call_tool` to accept a tool name (#266)

### Fixed

- Return 404 for invalid session ID in `handle_delete` (#261)

## [0.9.0] - 2026-03-20

### Added

- `MCP::Client::Stdio` transport (#262)
- Progress notifications per MCP specification (#254)
- Automatic `_meta` parameter extraction support (#172)
- CORS and Accept wildcard support for browser-based MCP clients (#253)

### Changed

- Use `autoload` to defer loading of unused subsystems (#255)
- Reduce release package size (#239)

### Fixed

- Return 404 for invalid session ID in `handle_regular_request` (#257)
- Use mutex-protected `session_exists?` in `handle_regular_request` (#258)

## [0.8.0] - 2026-03-03

### Added

- `Content::EmbeddedResource` class for embedded resource content type (#244)
- `Content::Audio` class for audio content type (#243)
- `$ref` support in `Tool::Schema` for protocol version 2025-11-25 (#242)
- MCP conformance test suite (#248)

### Fixed

- Handle `Errno::ECONNRESET` in SSE stream operations (#249)
- Fix default handler return values to comply with MCP spec (#247)
- Fix `Prompt#validate_arguments!` crash when arguments are `nil` (#246)
- Return 202 Accepted for SSE responses per MCP spec (#245)
- Fix `Content::Image#to_h` to return `mimeType` (camelCase) per MCP spec (#241)

## [0.7.1] - 2026-02-21

### Fixed

- Fix `Resource::Contents#to_h` to use correct property names per MCP spec (#235)
- Return JSON-RPC protocol errors for unknown tool calls (#231)
- Fix `logging/setLevel` to return empty hash per MCP specification (#230)

## [0.7.0] - 2026-02-14

### Added

- `logging` support (#103)
- Protocol version negotiation to server initialization (#223)
- Tool arguments to instrumentation data (#218)
- Client info to instrumentation callback (#221)
- `resource_templates` to `MCP::Client` (#225)

### Changed

- Extract `MCP::Annotations` into a dedicated file (#224)

### Fixed

- `Resource::Embedded` not setting `@resource` in `initialize` (#220)

## [0.6.0] - 2026-01-16

### Changed

- Update licensing to Apache 2.0 for new contributions (#213)

### Fixed

- Omit `icons` from responses when empty or nil to reduce context window usage (#212)

## [0.5.0] - 2026-01-11

### Added

- Protocol specification version "2025-11-25" support (#184)
- `icons` parameter support (#205)
- `websiteUrl` parameter in `serverInfo` (#188)
- `description` parameter in `serverInfo` (#201)
- `additionalProperties` support for schema validation (#198)
- "Draft" protocol version to supported versions (#179)
- `stateless` mode for high availability (#101)
- Exception messages for tool call errors (#194)
- Elicitation skeleton (#178)
- `prompts/list` and `prompts/get` support to client (#163)
- Accept header validation for HTTP client transport (#207)
- Ruby 2.7 - Ruby 3.1 support (#206)

### Changed

- Make tool names stricter (#204)

### Fixed

- Symlink path comparison in schema validation (#193)
- Duplicate tool names across namespaces now raise an error (#199)
- Tool error handling to follow MCP spec (#165)
- XSS vulnerability in json_rpc_handler (#175)

## [0.4.0] - 2025-10-15

### Added

- Client resources support with `resources/list` and `resources/read` methods (#160)
- `_meta` field support for Tool schema (#124)
- `_meta` field support for Prompt
- `title` field support for prompt arguments
- `call_tool_raw` method to client for accessing full tool responses (#149)
- Structured content support in tool responses (#147)
- AGENTS.md development guidance documentation (#134)
- Dependabot configuration for automated dependency updates (#138)

### Changed

- Set default `content` to empty array instead of `nil` (#150)
- Improved prompt spec compliance (#153)
- Allow output schema to be array of objects (#144)
- Return 202 response code for accepted JSON-RPC notifications (#114)
- Added validation to `MCP::Configuration` setters (#145)
- Updated metaschema URI format for cross-OS compatibility

### Fixed

- Client tools functionality and test coverage (#166)
- Client resources test for empty responses (#162)
- Documentation typos and incorrect examples (#157, #146)
- Removed redundant transport requires (#154)
- Cleaned up unused block parameters and magic comments

## [0.3.0] - 2025-09-14

### Added

- Tool output schema support with comprehensive validation (#122)
- HTTP client transport layer for MCP clients (#28)
- Tool annotations validation for protocol compatibility (#122)
- Server instructions support (#87)
- Title support in server info (#119)
- Default values for tool annotation hints (#118)
- Notifications/initialized method implementation (#84)

### Changed

- Make default protocol version the latest specification version (#83)
- Protocol version validation to ensure valid values (#80)
- Improved tool handling for tools with no arguments (#85, #86)
- Better error handling and response API (#109)

### Fixed

- JSON-RPC notification format in Streamable HTTP transport (#91)
- Errors when title is not specified (#126)
- Tools with missing arguments handling (#86)
- Namespacing issues in README examples (#89)

## [0.2.0] - 2025-07-15

### Added

- Custom methods support via `define_custom_method` (#75)
- Streamable HTTP transport implementation (#33)
- Tool argument validation against schemas (#43)

### Changed

- Server context is now optional for Tools and Prompts (#54)
- Improved capability handling and removed automatic capability determination (#61, #63)
- Refactored architecture in preparation for client support (#27)

### Fixed

- Input schema validation for schemas without required fields (#73)
- Error handling when sending notifications (#70)

## [0.1.0] - 2025-05-30

Initial release in collaboration with Shopify
