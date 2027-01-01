---
layout: default
title: Authorization
nav_order: 8
---

# Authorization

Authorization is handled by the transport layer. This page covers authenticating the HTTP transport,
from custom headers such as bearer tokens to the OAuth 2.1 flows the SDK implements
(PKCE with dynamic client registration, the client credentials grant, and cross-app access).

## HTTP Authorization

By default, the HTTP transport layer provides no authentication to the server, but you can provide custom headers if you need authentication. For example, to use Bearer token authentication:

```ruby
http_transport = MCP::Client::HTTP.new(
  url: "https://api.example.com/mcp",
  headers: {
    "Authorization" => "Bearer my_token"
  }
)

client = MCP::Client.new(transport: http_transport)
client.connect
client.tools # will make the call using Bearer auth
```

You can add any custom headers needed for your authentication scheme, or for any other purpose. The client will include these headers on every request.

## OAuth 2.1 Authorization

When an MCP server enforces the [MCP Authorization spec](https://modelcontextprotocol.io/specification/latest/basic/authorization),
pass an `MCP::Client::OAuth::Provider` to the transport instead of a static `Authorization` header. The transport will:

- Send `Authorization: Bearer <access_token>` on every request when a token is available.
- On a `401 Unauthorized`, parse the `WWW-Authenticate` header, discover the authorization server (Protected Resource Metadata + RFC 8414 Authorization Server Metadata),
  perform Dynamic Client Registration if needed, run the OAuth 2.1 Authorization Code flow with PKCE (S256), and retry the failed request with the acquired token.
- Fall back to the legacy 2025-03-26 discovery when the server publishes no Protected Resource Metadata, matching the TypeScript and Python SDKs: the MCP server's origin acts
  as the authorization base URL, its metadata is fetched from `<origin>/.well-known/oauth-authorization-server` and must name that origin as its `issuer` (RFC 8414 Section 3.3),
  and when even that is absent the spec's default endpoints `/authorize`, `/token`, and `/register` at the origin are used with PKCE S256 assumed.
  When no candidate of the Protected Resource Metadata, or of the origin's authorization server metadata, serves a JSON object, a request that could not reach the server,
  or that returned a `5xx` or `429`, raises `Flow::MetadataUnreachableError` instead of triggering a fallback, and a body over the response cap is refused outright.
- Refuse Protected Resource Metadata without the `resource` that RFC 9728 requires with `Flow::AuthorizationError`, instead of falling back.
- On subsequent 401s with a saved `refresh_token`, exchange it at the token endpoint before falling back to the full interactive flow (RFC 6749 Section 6).
  `ClientCredentialsProvider` and `CrossAppAccessProvider` refresh the same way and fall back to their own grant instead;
  their refresh also requires the `issuer` the SDK records on the tokens, so tokens stored without it run the grant again.
- On a `403 Forbidden` whose `WWW-Authenticate` header carries `error="insufficient_scope"` (OAuth 2.0 step-up, RFC 6750 Section 3.1 and the MCP scope-selection-strategy),
  run a fresh authorization request for the union of the currently granted scope and the scope named in the challenge, then retry the failed request once.
  The refresh path is bypassed because refreshing would re-issue the same scope set the server just rejected. A `403` without that challenge is surfaced unchanged.
- Retry only the message that the server refused. When a token expires while a request is running, and the answer to a server request or
  the reconnection of the stream is refused, that message is sent again, and the request itself is not.
  A request renews the token at most once, whatever it sends, and asks for more scopes at most once.
- Send a message refused with a `401` again with the stored token, once and without renewing, when that token is no longer the one
  the message was sent with: another request, another client that shares the provider or its storage, or another process has renewed it meanwhile.
  This does not count as the renewal of the request, so a stored token the server refuses too is still renewed:
  a message is sent three times at most for `401`s alone, and four times when a step-up follows.
  A refresh answered `invalid_grant` clears the stored tokens, except when another refresh token and an access token for this server
  have been stored since the refresh token was read: those are kept, and the message is sent again with them.
- Request `offline_access` when the client declares the `refresh_token` grant and the authorization server advertises it in
  `scopes_supported` (SEP-2207). The PRM scope selector below runs before this augmentation and cannot disable it.
  Unsupported `offline_access` is stripped from resolved challenge, PRM, and provider scopes.

```ruby
require "mcp"

provider = MCP::Client::OAuth::Provider.new(
  client_metadata: {
    client_name: "My MCP App",
    redirect_uris: ["http://localhost:3030/callback"],
    grant_types: ["authorization_code", "refresh_token"],
    response_types: ["code"],
    token_endpoint_auth_method: "none",
  },
  redirect_uri: "http://localhost:3030/callback",
  redirect_handler: ->(authorization_url) {
    # Send the user to the authorization URL - typically `Launchy.open(authorization_url)`
    # or a manual `puts authorization_url` in CLI tools.
  },
  callback_handler: -> {
    # Capture the redirect (for example, by running a small HTTP listener on
    # `redirect_uri`) and return [code, state, iss] from the query string,
    # with nil for `iss` when the redirect carries none.
  },
)

transport = MCP::Client::HTTP.new(
  url: "https://api.example.com/mcp",
  oauth: provider,
)
client = MCP::Client.new(transport: transport)
client.connect # the lifecycle is established here; if the server replies 401 the OAuth flow runs and the request is retried with the acquired token
client.tools
```

Required keyword arguments to `Provider.new`:

- `client_metadata`: Hash sent to the authorization server's Dynamic Client Registration endpoint. Must include `redirect_uris`, `grant_types`, `response_types`,
  `token_endpoint_auth_method`. `redirect_uri` (below) must appear in this list, otherwise the constructor raises `Provider::UnregisteredRedirectURIError`.
  When `application_type` is omitted, the SDK infers `"native"` or `"web"` from `redirect_uris` per SEP-837 before registering (loopback or custom-scheme URIs are native);
  an explicit value always wins.
- `redirect_uri`: String. Must use HTTPS or be a loopback URL (`localhost`, `127.0.0.0/8`, `::1`); other values raise `Provider::InsecureRedirectURIError`.
- `redirect_handler`: Callable invoked with the fully-built authorization `URI`. Typically opens the user's browser.

Optional keyword arguments:

- `callback_handler`: Callable that returns `[code, state, iss]` after the user is redirected back to `redirect_uri`,
  with `iss` set to the RFC 9207 `iss` parameter from the redirect, or `nil` when the redirect carries none. A present `iss` must match
  the authorization server's issuer (SEP-2468), and a missing one is accepted only as described in
  [Authorization responses without `iss`](#authorization-responses-without-iss). A result of two elements, `[code, state]`, is refused with `Flow::AuthorizationError`.
  Omit it when the redirect arrives in a later request, as it does in a web application; see [Authorization in Web Applications](#authorization-in-web-applications).
- `pending_authorization_max_age`: Integer seconds a pending authorization stays redeemable, counted from the moment `run!` saves it, when `callback_handler`
  is omitted. Defaults to 600.
- `issuer`: The issuer identifier of the one authorization server this provider is for, spelled as its metadata states it:
  an `https` URL (`http` only on a loopback address) without query or fragment; any other value raises `ArgumentError`.
  A different authorization server raises `Flow::AuthorizationError` on a new authorization, on a refresh, and in `finish!`:
  before registration, the redirect and any token request, and, when the protected resource metadata lists the authorization servers,
  before the metadata of any of them is fetched. A single trailing slash difference is accepted.
  When the protected resource metadata lists several authorization servers, the one naming `issuer:` is used.
  Omitting it is a normal choice here, although it is deprecated on the two other providers: an application that connects to MCP servers it does not know
  has no authorization server to name, and there is no warning. See [Authorization responses without `iss`](#authorization-responses-without-iss).
- `scope`: Space-separated fallback scopes when neither a challenge nor PRM advertises scopes.
- `scope_selector`: Optional callable for narrowing Protected Resource Metadata (PRM) defaults in the authorization-code flow.
  It is invoked only when no nonempty challenged scope was supplied and PRM supplies the default `scopes_supported` list,
  before `offline_access` augmentation, request validation, and client registration. It receives a read-only array of PRM tokens.
  Malformed PRM tokens raise `Flow::AuthorizationError` before the callback. It must return an array containing a subset;
  custom scopes and `nil` results raise `ArgumentError`. Return `[]` to request
  none of those PRM defaults. Challenged scopes, including the step-up union, and provider fallback bypass the selector;
  use `authorization_request_validator` to accept or refuse challenged scopes. With no selector, default behavior is unchanged.
  This hook does not control `offline_access` augmentation or alter authorization-endpoint query parameters. Returning `[]`
  does not guarantee an omitted `scope` parameter: refresh policy can add `offline_access`, and a prefilled endpoint scope
  survives when the flow has no scope of its own and is included in the validator's scope list. Repeated endpoint `scope`
  parameters that would survive are rejected before registration. The authorization server can also apply defaults or reject
  the request ([RFC 6749 Section 3.3](https://www.rfc-editor.org/rfc/rfc6749#section-3.3)); inspect the granted scopes.
  For example, with PRM defaults `mcp:read mcp:write`, `scope_selector: ->(scopes) { scopes & ["mcp:read"] }` narrows the
  default request to `mcp:read`; `scope_selector: ->(_scopes) { [] }` requests no PRM defaults. If the authorization server supports
  `offline_access` and the client declares `refresh_token`, either request still includes `offline_access` afterward.
- `authorization_request_validator`: Callable invoked with an `MCP::Client::OAuth::AuthorizationRequest` before any authorization request is built.
  Returning a falsy value abandons the flow with `Flow::AuthorizationRefusedError`. See [Reviewing the authorization request](#reviewing-the-authorization-request).
- `http_client_customizer`: Callable invoked with the Faraday connection the SDK builds for the OAuth flow's own requests, after its defaults and before its origin guard.
  See [Customizing the OAuth HTTP Client](#customizing-the-oauth-http-client).
- `storage`: Object responding to `tokens`, `save_tokens(t)`, `client_information`, `save_client_information(info)`. Defaults to `MCP::Client::OAuth::InMemoryStorage`,
  which keeps credentials in process memory only. Persisted `client_information` is stamped with an `"issuer"` member binding it to the authorization server that
  issued it (SEP-2352): when the server's authorization server changes, the SDK discards the stale registration and its tokens and re-registers automatically
  (portable CIMD `client_id`s are kept). Saved `tokens` carry an `"issuer"` member of their own, recording the authorization server that minted them, which is what
  lets a later refresh refuse a server the MCP server has since renamed, a `"requested_resource"` member, recording the `resource` they were requested for,
  and a `"server_url"` member, recording the MCP server they were obtained for: a provider of the SDK sends tokens it stores as a Hash to that server only.
  When a token response has no `scope`, the requested one is saved in its place, or on a refresh the one stored before.
  Treat both hashes as opaque and persist them as-is, members added by later versions included; a storage that writes out selected members instead
  drops these bindings with no error, and one that raises on an unknown member loses the tokens it was given.
  Give each MCP server a storage of its own: servers that share one take turns replacing each other's tokens, at the cost of an authorization each time.
  Without `callback_handler`, it must also hold pending authorizations; see [Authorization in Web Applications](#authorization-in-web-applications).
- `client_id_metadata_document_url`: URL where you publish a Client ID Metadata Document
  (`draft-ietf-oauth-client-id-metadata-document` and the MCP authorization specification).
  When the authorization server advertises `client_id_metadata_document_supported: true`,
  the SDK uses this URL as the OAuth `client_id` and skips Dynamic Client Registration.
  Spec-required: the URL MUST be `https://` with a non-root path and MUST NOT include a fragment,
  userinfo, or `.`/`..` segments. The SDK additionally rejects query strings (the draft only marks
  them SHOULD NOT include, but the SDK refuses to send any) for `client_id` stability.
  Any of these failures raise `Provider::InvalidClientIDMetadataDocumentURLError`. The CIMD document
  served at the URL is a separate JSON artifact from the `client_metadata` keyword above:
  the DCR `client_metadata` MUST NOT include `client_id`, while the CIMD document MUST include
  `client_id` set to the document URL, `client_name`, and `redirect_uris` covering `redirect_uri`.
- `token_request_params`: Hash of String keys and values added to every token request the provider makes,
  for parameters the authorization server requires beyond the grant itself, such as Auth0's `audience`.
  Defaults to `nil`, which adds nothing. The authorization request is not affected.
  A key the SDK sets itself (listed in `Flow::RESERVED_TOKEN_REQUEST_PARAMS`), a Hash that compares keys by identity,
  or a value that is not a Hash of Strings is refused with `Flow::InvalidTokenRequestParamsError`, a subclass of `ArgumentError`,
  when the provider is built, and the accepted Hash is copied and frozen.
  Any provider that defines a `token_request_params` method gets the same treatment on every token request it makes;
  the flow checks the returned value by the same rules and raises the same error before the token request is sent.

{: .warning }
> The OAuth 2.0 Dynamic Client Registration Protocol (RFC 7591) is deprecated as a client registration mechanism as of MCP 2026-07-28 in favor of Client ID Metadata Documents,
> while remaining available for authorization servers that do not support them. Publish a CIMD document and set `client_id_metadata_document_url`; the SDK then prefers it
> automatically wherever the authorization server advertises support.

To persist credentials across restarts, supply your own storage:

```ruby
class FileTokenStorage
  def initialize(path)
    @path = path
  end

  def tokens
    read["tokens"]
  end

  def save_tokens(value)
    write("tokens" => value)
  end

  def client_information
    read["client"]
  end

  def save_client_information(value)
    write("client" => value)
  end

  private

  def read
    File.exist?(@path) ? JSON.parse(File.read(@path)) : {}
  end

  def write(updates)
    File.write(@path, JSON.dump(read.merge(updates)))
  end
end

provider = MCP::Client::OAuth::Provider.new(
  # ... required keywords ...
  storage: FileTokenStorage.new(File.expand_path("~/.config/my-app/oauth.json")),
)
```

### Authorization in Web Applications

`callback_handler` keeps the flow open until the code comes back, so the process that sent the user to the authorization server stays blocked for as long as
the user takes to sign in and consent. That suits CLI and desktop clients. In a web application the redirect arrives as a separate HTTP request, often served
by a different process, and relaying the code to a request held open for that long is impractical. Omit `callback_handler` and the authorization spans the two requests:

1. When the transport meets a `401`, or a `403` step-up challenge, the flow runs discovery and registration as usual, saves a pending authorization in `storage`
   keyed by the `state` it generated, hands the authorization URL to `redirect_handler`, and raises `MCP::Client::OAuth::Flow::AuthorizationPendingError`
   instead of retrying. The error's `authorization_url` reader returns the same URL, so the application can send the user there from wherever is convenient.
2. The request that receives the redirect calls `MCP::Client::OAuth::Flow#finish!` with the redirect's whole query. Pass the query as it arrived: an `iss`
   the caller drops reads as absent, and a callback without `iss` is refused unless the provider names its authorization server with `issuer:`.
   Requests made afterwards use the stored tokens.

```ruby
def mcp_oauth_provider(user)
  MCP::Client::OAuth::Provider.new(
    client_metadata: {
      client_name: "My MCP App",
      redirect_uris: ["https://app.example.com/oauth/mcp/callback"],
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      token_endpoint_auth_method: "none",
    },
    redirect_uri: "https://app.example.com/oauth/mcp/callback",
    redirect_handler: ->(_authorization_url) {},
    storage: McpCredentialStorage.new(user), # per-user storage, including pending authorizations
  )
end

# In a request that talks to the MCP server:
transport = MCP::Client::HTTP.new(url: server_url, oauth: mcp_oauth_provider(current_user))
begin
  client = MCP::Client.new(transport: transport)
  client.connect
  tools = client.tools
rescue MCP::Client::OAuth::Flow::AuthorizationPendingError => e
  redirect_to(e.authorization_url.to_s, allow_other_host: true)
end

# In the action serving `redirect_uri`:
MCP::Client::OAuth::Flow.new(provider: mcp_oauth_provider(current_user)).finish!(
  server_url: server_url,
  callback_params: request.query_parameters,
)
```

`run!` can also start an authorization without a request to the MCP server: `MCP::Client::OAuth::Flow.new(provider: provider).run!(server_url: server_url)` returns `:redirect`,
and the flow's `authorization_url` reader returns the URL it handed to `redirect_handler`.

The storage must also respond to `save_pending_authorization(state, pending)`, `pending_authorization(state)`, and `delete_pending_authorization(state)`;
`Provider.new` raises `Provider::PendingAuthorizationStorageError` when it does not. A pending authorization is a Hash of JSON-compatible values that includes
the PKCE verifier, so keep it where you keep credentials, persist it as-is, and share it between the processes that can receive the redirect.
`delete_pending_authorization` must remove the entry and return it in one atomic step, such as `GETDEL` in Redis or `DELETE ... RETURNING` in SQL,
and return `nil` when there was none. `finish!` touches only the entry its callback's `state` names, and an authorization the user never finishes gets no callback,
so the storage should expire entries older than `pending_authorization_max_age`, with a TTL in Redis or a periodic delete in SQL.
`InMemoryStorage` implements the methods for a single process and drops such entries the next time a pending authorization is saved.

`finish!` redeems the code the way the authorization began, and refuses anything else with `Flow::AuthorizationError`:

- The pending authorization is looked up by `state` before any request is made. An unknown, already used, or malformed one is refused,
  and one older than `pending_authorization_max_age`, counted from when `run!` saved it, is discarded and refused.
- `server_url` must name the MCP server the authorization began with.
- The RFC 9207 `iss` parameter is validated against the recorded issuer before the pending authorization is consumed, so a callback from another authorization
  server, as in a mix-up attack, is refused without consuming the entry the legitimate callback needs. The check establishes only that a present `iss`
  matches the recorded issuer, not who sent the callback. A callback without `iss` is held to the same rule as in `run!`: it is refused when
  the authorization server advertises `authorization_response_iss_parameter_supported`, and otherwise passes only when the provider's `issuer:`
  names the recorded authorization server; see [Authorization responses without `iss`](#authorization-responses-without-iss).
  A key `iss` that is missing or `nil` is an absent `iss`; an empty or repeated one is refused as malformed. Each of these refusals leaves
  the pending authorization in place. Whoever holds the `state`, passes that check, and reaches
  the consume first takes the entry, with an `error` or an unusable code as well as with the code itself, and the legitimate callback then finds nothing.
- The pending authorization is then consumed through `delete_pending_authorization`, and only a callback that gets the entry back proceeds, so of two callbacks
  racing on the same `state`, such as a retried redirect, at most one redeems the code. An `error` response is raised with its `error` and `error_description`,
  bounded as [token endpoint errors](#token-endpoint-errors) are; it is read only after the `iss` check, since in a mix-up those parameters are another server's.
- The code is redeemed at the recorded token endpoint, with the client registration, `resource`, and `redirect_uri` used when the authorization began,
  without running discovery again (SEP-2352). A registration whose `client_id` or issuer changed in the meantime is refused; its other members may change.

{: .important }
> `state` proves that this SDK started the authorization, not which user did. Binding the callback to the user who started it is the application's responsibility:
> scope `storage` to that user, as in the example, so that a callback delivered to another user's session finds no pending authorization.

### Token Endpoint Errors

When the token endpoint answers a token exchange or refresh with a non-2xx response within the body cap,
`MCP::Client::OAuth::Flow::AuthorizationError` includes the HTTP status and the authorization server's `error`
and `error_description` from [RFC 6749 Section 5.2](https://www.rfc-editor.org/rfc/rfc6749#section-5.2).
For example:

```text
Token endpoint returned status 400. invalid_request: Client must not use multiple authentication methods
```

The exception exposes `http_status`, `error`, and `error_description` readers for structured diagnostics. Missing or non-string
diagnostic fields are `nil`, as are blank ones; non-JSON responses retain the status-only message.
When the authorization server returns an error to the authorization callback ([RFC 6749 Section 4.1.2.1](https://www.rfc-editor.org/rfc/rfc6749#section-4.1.2.1)),
`error` and `error_description` are set the same way, with `http_status` left `nil`; other authorization failures have `nil` readers.
A token endpoint response whose raw `error` is exactly `invalid_grant` still raises `Flow::InvalidGrantError`, a subclass of
`Flow::AuthorizationError`, so refresh-token recovery behavior is unchanged. The class follows the raw value
while the `error` reader holds the sanitized one, so `error == "invalid_grant"` alone does not imply that class.

Diagnostic fields are limited to 128 characters for `error` and 512 for `error_description`, including a trailing `...` when
truncated. Characters outside the RFC's printable ASCII set are replaced with spaces, and surrounding whitespace is removed.
The SDK excludes all other response fields, including `error_uri`, and does not include the raw response body in these errors.
Descriptions are provider-controlled text, not guaranteed to be free of sensitive information; apply your application's logging
and redaction policy before persisting them or displaying them to users.

### Client Credentials Grant

For a confidential machine-to-machine client (no user, no browser redirect), use `MCP::Client::OAuth::ClientCredentialsProvider` instead of `Provider`.
The transport discovers the authorization server the same way, then exchanges the OAuth 2.1 `client_credentials` grant (RFC 6749 Section 4.4) at
the token endpoint. There is no authorization request, PKCE, or `offline_access`, because the grant is not expected to issue a refresh token (RFC 6749 Section 4.4.3);
a refresh token the authorization server issues anyway is used on the next `401`.

```ruby
provider = MCP::Client::OAuth::ClientCredentialsProvider.new(
  client_id: "my-service",
  client_secret: ENV.fetch("MCP_CLIENT_SECRET"),
  # token_endpoint_auth_method: "client_secret_basic" (default), "client_secret_post", or "private_key_jwt"
  issuer: "https://auth.example.com",
  # scope: "mcp:read mcp:write" (optional; used when the server does not advertise scopes)
  # token_request_params: { "audience" => "https://api.example.com" } (optional; parameters the authorization server requires)
)

transport = MCP::Client::HTTP.new(url: "https://api.example.com/mcp", oauth: provider)
```

Keyword arguments:

- `client_id`: Required. `client_secret`: Required with the secret-based methods; the grant is
  for confidential clients, so a credential is mandatory.
- `token_endpoint_auth_method`: `"client_secret_basic"` (default), `"client_secret_post"`,
  or `"private_key_jwt"` (RFC 7523 JWT client assertion per SEP-1046). `"none"` is rejected
  with `ClientCredentialsProvider::InvalidCredentialsError`.
- `private_key`, `signing_algorithm`: Required with `private_key_jwt` - the key (a PEM string
  or `OpenSSL::PKey::PKey`, never written to `storage`) signs the client assertion with `"ES256"`
  or `"RS256"`; `client_secret` must not be set, because the private key is the credential.
- `issuer`: Optional. The issuer identifier of the authorization server the credentials belong to, spelled as its metadata states it:
  an `https` URL (`http` only on a loopback address) without query or fragment. A different authorization server raises `Flow::AuthorizationError`.
  A single trailing slash difference is accepted, as in the TypeScript SDK. When the protected resource metadata lists several authorization servers,
  the one naming `issuer:` is used. Omitting `issuer:` is deprecated and emits a warning at construction.
  Without it, credentials go to whichever authorization server the MCP server names, as before. To use credentials for another authorization server,
  construct a provider with that server's `issuer:` and credentials.
- `scope`, `storage`, `authorization_request_validator`, `token_request_params`, `http_client_customizer`: Optional, same meaning as on `Provider`.
  Use `token_request_params` for a parameter the authorization server requires on the `client_credentials` grant, such as Auth0's `audience`.

### Cross-App Access (JWT Bearer) Grant

For enterprise MCP deployments where an identity provider (IdP) governs authorization (SEP-990), use `MCP::Client::OAuth::CrossAppAccessProvider` instead of `Provider`.
The client exchanges an IdP-issued ID token for an Identity Assertion Authorization Grant (ID-JAG) at the IdP via RFC 8693 token exchange, then presents the ID-JAG
to the MCP authorization server with the RFC 7523 `jwt-bearer` grant, authenticating with `client_secret_basic`. There is no authorization request, PKCE, DCR, or `offline_access`.
A refresh token the authorization server issues is exchanged on the next `401` with the stored client secret, without calling `assertion_provider` again.
Mirrors `CrossAppAccessProvider` and `requestJwtAuthorizationGrant` in the TypeScript SDK.

`MCP::Client::OAuth::IDJAGTokenExchange.request` performs the RFC 8693 exchange at the IdP token endpoint. Wrap it in a callable so the same provider can plug into
an enterprise secret store or a test double without changing the transport wiring.
As with the SDK's other OAuth endpoints, the token endpoint must use `https`, or `http` on a loopback address; any other URL raises `IDJAGTokenExchange::ExchangeError` before the ID token is sent.

```ruby
provider = MCP::Client::OAuth::CrossAppAccessProvider.new(
  client_id: "my-mcp-client",
  client_secret: ENV.fetch("MCP_CLIENT_SECRET"),
  issuer: "https://auth.example.com",
  assertion_provider: ->(audience:, resource:) {
    MCP::Client::OAuth::IDJAGTokenExchange.request(
      token_endpoint: "https://idp.example.com/token",
      id_token: ENV.fetch("IDP_ID_TOKEN"),
      client_id: "my-idp-client",
      audience: audience,
      resource: resource,
    )
  },
  # scope: "mcp:read mcp:write" (optional; used when neither WWW-Authenticate nor PRM specify one)
)

transport = MCP::Client::HTTP.new(url: "https://api.example.com/mcp", oauth: provider)
```

Keyword arguments:

- `client_id`, `client_secret`: Required. The `jwt-bearer` grant authenticates with `client_secret_basic` at the MCP authorization server.
- `assertion_provider`: Required. Callable invoked as `call(audience:, resource:)` and returning the ID-JAG assertion.
  `audience` is the MCP authorization server's validated issuer identifier; `resource` is the RFC 8707 resource identifier of the MCP server,
  as published in its Protected Resource Metadata.
  Passing both through to `IDJAGTokenExchange.request` covers the common case.
- `issuer`: Optional, same meaning and binding as on `ClientCredentialsProvider`. A mismatch is refused before `assertion_provider` is called,
  so the identity provider is never asked for an ID-JAG addressed to that authorization server.
- `scope`, `storage`, `authorization_request_validator`, `token_request_params`, `http_client_customizer`: Optional, same meaning as on `Provider`.

### Customizing the OAuth HTTP Client

The requests the OAuth flow makes (Protected Resource Metadata discovery on the MCP server's origin, authorization server metadata discovery,
dynamic client registration, and every token request the flow sends, whether the first exchange, a refresh, or a step-up) go over a Faraday connection of their own,
not over the transport's connection: the transport's is bound to the MCP server URL and carries the `headers:` and the customizer block meant for that server.
To add middleware to the OAuth flow's connection, or to swap its adapter, pass `http_client_customizer:` to the provider:

```ruby
provider = MCP::Client::OAuth::ClientCredentialsProvider.new(
  client_id: "my-service",
  client_secret: ENV.fetch("MCP_CLIENT_SECRET"),
  issuer: "https://auth.example.com",
  http_client_customizer: ->(faraday) { faraday.use MyApp::Middleware::HttpRecorder },
)
```

The callable receives the `Faraday::Connection` after the SDK has applied its defaults and registered the middleware that records the requested URL,
and before the SDK registers its origin guard, the same position the transport's customizer block has on the MCP server connection.
It may be invoked more than once, and from more than one thread at a time, so keep it free of side effects and safe to run concurrently;
today it runs once per authorization attempt, but that is not a promise.
A few constraints follow from the checks described below:

- Do not add redirect-following middleware. Every destination check runs against the URL as written, so a request that middleware added by the customizer would send
  to a different origin after the SDK has recorded the requested URL, whether by following a `3xx` or by rewriting the URL, is refused with `Flow::DestinationMismatchError`
  before it reaches the adapter, as is a request that reaches the guard without that record. Middleware inserted ahead of the record with `builder.insert(0, ...)`
  that rewrites the URL first or rebuilds the environment is outside the guard, as is following done inside an adapter, so leave both off.
- Leave `Accept-Encoding` unset. The response cap below is measured on decoded bytes, and claiming the header turns Net::HTTP's decoding off.
- Do not add Faraday's `raise_error` middleware. The flow reads statuses itself, both to tell an absent metadata document from a failed request
  and to turn a token endpoint error into `Flow::InvalidGrantError`.
- With an adapter that does not stream through `on_data`, the response cap is applied once the body has been buffered rather than as it arrives.
- A middleware that records requests sees the client credentials on token requests (`Authorization: Basic`, `client_secret`, `client_assertion`), refresh tokens,
  and the access tokens in token responses; redact them before they reach a log.

### Communication Security

When `oauth:` is set, the MCP transport URL and every OAuth-facing URL (PRM, Authorization Server metadata, `authorization_endpoint`, `token_endpoint`, `registration_endpoint`,
`redirect_uri`) must use HTTPS or a loopback host. Non-loopback `http://` URLs are rejected at the SDK boundary so a bearer token is never sent over plain HTTP to a remote host.

The transport also snapshots the canonicalized origin, path, and query string of the MCP URL at `initialize` time and re-checks them on every outgoing request through
a Faraday middleware that runs after any user-supplied customizer. That means any URL swap raises `MCP::Client::HTTP::InsecureURLError` before the request reaches the adapter,
whether the swap was triggered by
`instance_variable_set(:@url, ...)`, by a Faraday customizer rewriting `url_prefix`, or by a custom middleware rewriting `env.url` (including just `env.url.query`) at request time,
and whether the new URL is `http://` *or* `https://` to a different host or tenant.

### Discovery URL Destinations

The scheme rules above say how a URL is contacted, not where it points. Discovery URLs arrive from the network, so the SDK also constrains their destinations.
Both checks run before the request is sent, and neither is configurable.

- The `resource_metadata` URL in a `WWW-Authenticate` challenge must be on the MCP server's own origin. Protected Resource Metadata describes that server,
  so a real deployment publishes it there; requiring it means a `401` cannot aim the first request of the flow at an unrelated host. This is stricter than RFC 9728,
  which does not require it.
- The PRM `authorization_servers` entry and the `authorization_endpoint`, `token_endpoint`, and `registration_endpoint` from Authorization Server metadata must not be
  IP literals in a private, loopback, link-local, or unique-local range, per the SSRF precaution in [RFC 9728 Section 7.7](https://www.rfc-editor.org/rfc/rfc9728#section-7.7).
  The blocked ranges are `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10`, `127.0.0.0/8`, `169.254.0.0/16`, `172.16.0.0/12`, `192.168.0.0/16`, `::/96`, `fc00::/7`,
  and `fe80::/10`, along with the IPv4-mapped IPv6 spellings of each, and `localhost` and `localhost.localdomain` with every name under them (such as `app.localhost`).
  Also blocked are special-purpose ranges where no authorization server is expected to be published: `192.0.0.0/24`, `198.18.0.0/15`, `224.0.0.0/4`, `240.0.0.0/4`,
  `2001::/23` (Teredo among them), `fec0::/10`, `ff00::/8`, and the IPv6 ranges that carry an IPv4 address, whatever address they carry: `::ffff:0:0:0/96` (IPv4-translated),
  `64:ff9b::/96` and `64:ff9b:1::/48` (NAT64), and `2002::/16` (6to4).
- That range check is skipped when the MCP server URL you configured has one of these names or is itself on a private address, but not when it is in one of the special-purpose ranges.
  Pointing the client at a private network is a deliberate act,
  and the authorization server for it usually lives on the same network, so `http://localhost` development and deployments that never leave a corporate network keep working.

The range check compares IP literals and does not resolve hostnames, so it cannot recognize an internal service that is named rather than addressed,
such as `https://vault.corp.internal/`. Resolving names here would not close that gap either, because the address the SDK looked up need not be the one
the HTTP client connects to a moment later. The same-origin rule is what protects the `resource_metadata` URL, which is the only one of these a server supplies directly.

On the connection the SDK builds, a middleware that would send a request to a different origin, by following a `3xx` or by rewriting the URL, is refused before the request
goes out (see [Customizing the OAuth HTTP Client](#customizing-the-oauth-http-client)). A connection supplied through `MCP::Client::OAuth::Flow.new(http_client_factory:)`
replaces that one, the provider's `http_client_customizer` and the guard included, so do not add redirect-following middleware to it: every check above runs against
the URL as written, and a connection that follows a `3xx` on its own would reach hosts these rules just refused.
A factory that wants to keep them can return `MCP::Client::OAuth::Flow.build_http_client(customizer)`, the connection the SDK builds for itself.

The SDK also bounds what those endpoints may return. A discovery, dynamic client registration, token, or token exchange response is refused once it passes 4 MiB,
measured as the body arrives rather than after it has been buffered, so a compressed body that expands past the limit is refused partway through the expansion.
Unlike the transport's `max_message_bytes:`, this limit is not configurable: these documents run to kilobytes in normal operation, and a connection supplied through
`http_client_factory:` is bounded as well, so there is no way to opt out of it.

### Reviewing the authorization request

The checks above constrain where the SDK will send a request. What they cannot decide is whether the authorization server an MCP server names is one you want
your users signing in to. That choice belongs to the MCP server: it publishes `authorization_servers` in its Protected Resource Metadata and states the scopes
it wants in `scopes_supported` or in the `WWW-Authenticate` challenge. An authorization server is legitimately a different origin from the resource it protects,
so no origin rule can settle the question, and validating that a token was issued for the intended audience is a responsibility the specification places on
MCP servers rather than on clients.

`authorization_request_validator` is where an application that *does* know which providers its users deal with can say so:

```ruby
ALLOWED_ISSUERS = ["https://login.example.com", "https://accounts.google.com"]

provider = MCP::Client::OAuth::Provider.new(
  # client_metadata:, redirect_uri:, redirect_handler:, and callback_handler: as in the first example.
  authorization_request_validator: ->(request) {
    ALLOWED_ISSUERS.include?(request.authorization_server)
  },
)
```

The argument is an `MCP::Client::OAuth::AuthorizationRequest` carrying `authorization_server` (the selected issuer), `scopes` (an Array of explicit requested scope tokens),
`server_url`, and `resource`. It is one object rather than keyword arguments so that later revisions of the specification
can add to it without changing the shape you wrote. Only the named readers are the contract. The positional access a `Struct` also happens to provide
(`request[0]`, `to_a`, `each`) is not, and can break when the representation changes.

`server_url` is the URL the transport was configured with, canonicalized (fragment and userinfo dropped, scheme and host lowercased,
a default port and a root `/` removed); an application that drives `Flow` itself sees the URL it passed, as it is.
`resource` is the value actually sent as the RFC 8707 `resource`, which is the canonicalized URL or, when the Protected Resource Metadata advertises one,
the value from there exactly as published. A published value that differs from its canonical form in more than the case of the scheme or host,
a default port, or a root `/` is refused with an `AuthorizationError`. That advertised value may name a parent path, so a server at `https://api.example.com/mcp` can legitimately produce
a `resource` of `https://api.example.com`. Match on `server_url` when you mean the server you configured.

By default, then, the MCP server chooses the `resource` its token is requested for, up to its whole origin. When others run servers on that origin,
name the `resource` you expect, spelled as the server publishes it. Do not compare `resource` with `server_url`: the two can spell the same URL differently.

```ruby
provider = MCP::Client::OAuth::Provider.new(
  # client_metadata:, redirect_uri:, redirect_handler:, and callback_handler: as in the first example.
  authorization_request_validator: ->(request) {
    ALLOWED_ISSUERS.include?(request.authorization_server) && request.resource == "https://api.example.com/mcp"
  },
)
```

Compare the issuer as a whole string, the way the SDK compares it everywhere else, rather than picking its host out: multi-tenant providers tell tenants apart by path,
and a legacy authorization server whose metadata never named an issuer arrives as `nil`, which an exact comparison refuses instead of raising.

The provider is only half of the decision. The MCP server chose the scopes too, so a request naming a provider you allow can still ask for more than that server has
any business asking for. `scopes` rides on the request so that a host with a policy per server can apply it. On the authorization-code flow,
this includes any single prefilled endpoint scope that survives when the flow has no scope of its own, including after a selector returns `[]`.
The query names are decoded the same way as the URL builder; repeated `scope` parameters that would survive are rejected before registration.
The following policy therefore checks the explicit scopes that the authorization URL will send:

```ruby
ALLOWED_SCOPES = { "https://api.example.com/mcp" => ["mcp:read", "mcp:write"] }

provider = MCP::Client::OAuth::Provider.new(
  # client_metadata:, redirect_uri:, redirect_handler:, and callback_handler: as in the first example.
  authorization_request_validator: ->(request) {
    ALLOWED_ISSUERS.include?(request.authorization_server) && request.scopes.all? { |scope| ALLOWED_SCOPES.fetch(request.server_url, []).include?(scope) }
  },
)
```

In this example, an empty `request.scopes` approves a request with no explicit scope tokens. This is not a ceiling on what the authorization server may grant:
it can still apply defaults, so inspect the granted token scopes before treating a connection as unscoped.

A host with a user to ask can put the decision to them instead. The request carries what such a prompt has to name: the provider, the scopes, and the server that asked for them.

It runs on all three grants, after that server's metadata has been fetched (which is where the validated issuer comes from) and before any registration, credential,
or user reaches it: on the authorization-code grant before dynamic client registration and before any browser is opened,
and on the JWT bearer grant before `assertion_provider` is invoked, since obtaining an ID-JAG tells your identity provider which authorization server
the assertion is for. Refusing therefore leaves nothing registered at, and no assertion minted for, the authorization server you rejected.
Returning a falsy value raises `Flow::AuthorizationRefusedError`. It subclasses `Flow::AuthorizationError`, so a rescue written for that still catches it,
while rescuing the narrower class tells a refusal by your own policy apart from a network or metadata failure.

The hook decides whether to proceed, not what to ask for: the scopes are passed to the authorization server unchanged either way, because the specification
requires a client to treat the scopes in the challenge as authoritative for the operation. Leaving it unset authorizes whatever the server asked for,
which is what every MCP SDK does today.

It is asked when a new grant is requested, not on every token refresh, which happens unattended and against an authorization server you already answered for.
An authorization server that changes between authorization and refresh is caught instead: the SDK records which one issued the tokens, and `refresh!` refuses to
present a refresh token to a different one, even when the client identity is portable across authorization servers as a Client ID Metadata Document URL is.
The `resource` is bound the same way: `refresh!` refuses any `resource` other than the one the tokens were requested for, a narrower one or another spelling included.
The transport answers either refusal by running a full authorization, which brings the new authorization server or `resource` back here for you to accept or refuse.
Tokens stored before these bindings shipped carry no such record and keep refreshing, for whatever the server names at that refresh; the bindings apply from then on.
While processes with an earlier version of the SDK share the storage, a refresh by one of them removes the `resource` record again.

### Authorization responses without `iss`

The MCP server names the authorization server, and the `iss` parameter of the authorization response (RFC 9207) is what tells
which authorization server issued a code. The specification (revision 2026-07-28, Authorization Response Validation) says to proceed
without `iss` when the authorization server metadata does not announce `authorization_response_iss_parameter_supported`.
This SDK does not: an authorization response without `iss` is refused with `Flow::AuthorizationError` before the code is exchanged,
unless the application has named the authorization server with `issuer:` on the provider, in which case it proceeds as the specification says.

- For an authorization server you know, pass its issuer as `issuer:`. The provider is then for that authorization server only,
  and an authorization response without `iss` is accepted from it
  when its metadata does not announce `authorization_response_iss_parameter_supported`.
- For authorization servers you do not know in advance, omit `issuer:`. They have to send `iss`, and the application has to pass it on:
  as third element of the `callback_handler` result, or by giving `finish!` the whole query of the redirect.

```ruby
provider = MCP::Client::OAuth::Provider.new(
  # client_metadata:, redirect_uri:, redirect_handler:, and callback_handler: as in the first example.
  issuer: "https://login.example.com",
)
```

The rule is the same for every `client_id`. With or without `issuer:`, a present `iss` must equal the issuer in the metadata exactly,
a missing one is refused when the metadata announces `authorization_response_iss_parameter_supported`,
and an `iss` that is empty or repeated is refused instead of being read as absent.
`authorization_request_validator` is an independent check: a request it accepts is still held to all of this.

## Server Side

Protecting a server as an OAuth 2.1 resource server, verifying bearer tokens and serving the Protected Resource Metadata that this client discovers,
is documented on the server [Authorization](/server/authorization/) page.
