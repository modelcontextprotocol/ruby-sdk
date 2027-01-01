---
layout: default
title: Multi Round-Trip Requests
nav_order: 11
redirect_from:
  - /server/multi-round-trip-results/
---

# Multi Round-Trip Requests

The [modern lifecycle](/server/discover/#the-stateless-modern-lifecycle) (MCP 2026-07-28) forbids server-initiated requests. Instead, per SEP-2322, a `tools/call`, `prompts/get`, or `resources/read` handler that
opts in to [`server_context:`](/server/server-context/) may return `MCP::Server::InputRequiredResult.new(input_requests:, request_state:)` to ask the client for
additional input (`elicitation/create`, `sampling/createMessage`, or `roots/list` shapes):

```ruby
class GreetingTool < MCP::Tool
  description "Greets the user by name"

  def self.call(server_context:, **_args)
    response = server_context.input_response("user_name")

    unless response
      return MCP::Server::InputRequiredResult.new(
        input_requests: {
          user_name: {
            method: "elicitation/create",
            params: {
              message: "What is your name?",
              requestedSchema: {
                type: "object",
                properties: { name: { type: "string" } },
                required: ["name"],
              },
            },
          },
        },
      )
    end

    MCP::Tool::Response.new([{ type: "text", text: "Hello, #{response.dig(:content, :name)}!" }])
  end
end
```

## Deterministic Replay

On the retried request the handler re-runs from the start and reads the answers via
`server_context.input_responses` / `server_context.input_response(key)` and the echoed opaque `server_context.request_state`
(deterministic replay; the server holds no memory between rounds). The server returns `-32021`
when an embedded request needs a client capability the request did not declare.

## Securing `requestState`

The echoed `requestState` arrives as client-controlled input: pass `MCP::Server::RequestStateSecurity.new(key:)` (a 32-byte key) via
`Server.new(request_state_security:)` to have it sealed with AES-256-GCM and bound to a TTL plus the originating method, target, and arguments,
all transparently to handlers. Multi-process deployments must share the key across workers; without `request_state_security:` the state crosses
the wire exactly as the handler wrote it and protecting it is the handler author's responsibility.

```ruby
server = MCP::Server.new(
  name: "my_server",
  tools: [GreetingTool],
  request_state_security: MCP::Server::RequestStateSecurity.new(key: ENV.fetch("MCP_REQUEST_STATE_KEY")),
)
```

### Binding the state to the caller

A sealed state is also bound to the principal it was issued to, which the specification asks for so that a state cannot be presented by
another caller. By default the principal is the client, issuer and subject of the verified access token (`server_context.auth_info`,
see [Authorization](/server/authorization/)), the same members that own a [task](/extensions/tasks/). A request without an access token binds
no principal. An access token that names neither a client nor a subject still binds one, shared by every such token of the same issuer:
pass `bind_principal:` when those callers have to be told apart. An `auth_info` that has none of the three readers, a Hash for instance,
is refused until `bind_principal:` names its caller, since the default cannot see who it is.

A state sealed for one principal is rejected with "Invalid or expired requestState" when another principal, or a caller without one,
presents it, and a state sealed without a principal is rejected when a caller with one presents it.

{: .important }
> Tokens sealed by a release without this binding carry no principal. On a server that verifies access tokens, a process running this release
> rejects them, so during a rolling deploy a round sealed by an old process and retried on a new one fails with "Invalid or expired requestState"
> for as long as old and new processes run side by side, and for up to one `ttl:` (300 seconds by default) after the last old process stops.
> The client has to start the call again each time. Processes that bind and processes that do not (`bind_principal: nil`) reject each other's
> tokens too, so turning the binding on in a second deploy has the same window. To keep the window to one `ttl:`, replace all processes at once,
> or deploy everywhere a `bind_principal:` that returns `nil` until a fixed time after the deploy completes and the principal from then on,
> so every process starts binding at the same moment.
> A process running a release without the binding ignores the principal of a token sealed by this release,
> so until the last such process stops, a state can still be resumed there by another caller.

A server that authenticates its callers some other way (an API key checked in Rack middleware, a tenant resolved per request) passes
`bind_principal:`, a callable that receives `auth_info:` and `server_context:` (the context the server was built with) and returns a String
that names the caller, or `nil` for a caller without one:

```ruby
security = MCP::Server::RequestStateSecurity.new(
  key: ENV.fetch("MCP_REQUEST_STATE_KEY"),
  bind_principal: ->(server_context:, **) { server_context[:user_id]&.to_s },
)

server = MCP::Server.new(name: "my_server", server_context: { user_id: current_user.id }, request_state_security: security)
```

The server above is built for each request. On a server that several callers share, `server_context` is the same for all of them
and tells none of them apart.
`bind_principal` receives the Hash the server was built with, not a copy: read it, do not write to it.

The principal is stored as a salted digest, never as the String itself. A callable that raises, or returns anything other than a String or
`nil`, fails the request closed and is passed to the exception reporter. `bind_principal: nil` turns the binding off.

{: .important }
> The binding narrows who can resume a call; it does not make a state single-use. A handler that must act at most once on a state
> (a one-time redemption, say) has to enforce that itself, as the specification requires.

## `resultType` Stamping

SEP-2322 also makes `resultType` a required member of every result a 2026-07-28 server returns. The server stamps `resultType: "complete"`
on all results of requests carrying the modern `_meta` envelope (and on `server/discover` results), while results that already carry
a discriminator (`"input_required"`, the tasks extension's `"task"`) keep it. Legacy results stay unstamped, and clients treat an absent
`resultType` as `"complete"` per the spec.

## Legacy Clients

Handlers written in the 2026 style serve pre-2026 clients too: when a `tools/call`, `prompts/get`, or `resources/read` handler returns
an `InputRequiredResult` on the legacy wire, the server fulfills it in place of the client's driver. Each `inputRequests` entry is sent
as the equivalent real server-to-client request (`elicitation/create`, `sampling/createMessage`, `roots/list`), associated with
the originating request per SEP-2260; the answers are collected under the same keys, and the handler re-runs with
`server_context.input_responses` populated and the raw `requestState` echoed, the same deterministic replay contract
the modern client driver follows. The shim is on by default (matching the TypeScript SDK) and capped at 8 rounds;
`MCP::Server.new(input_required_legacy_shim: false)` restores the strict rejection of `input_required` results on legacy requests.

## Client Side

`call_tool`, `get_prompt`, and `read_resource` drive `input_required` results automatically once the matching handlers are registered;
see the client [Multi Round-Trip Requests](/client/mrtr/) page.
