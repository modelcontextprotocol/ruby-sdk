---
layout: default
title: Server Context
nav_order: 21
---

# Server Context

The `server_context` is a user-defined hash that is passed into the server instance and made available to [tool](/server/tools/) and [prompt](/server/prompts/) calls.
It can be used to provide what the handlers need to do their work, such as a database connection or the tenant the server serves.

**Type:**

```ruby
server_context: { [String, Symbol] => Any }
```

**Example:**

```ruby
server = MCP::Server.new(
  name: "my_server",
  server_context: { user_id: current_user.id, request_id: request.uuid }
)
```

{: .note }
> The hash belongs to the server, not to a request: every caller of a server is served with the same values.
> Data of one caller, such as the user ID above, is safe in it only when the server is built for each request,
> as in the [Rails controller pattern](/server/transports/#rails-controller).
> On a server that several callers share, take the caller from `server_context.auth_info` (see below), and refuse a call without one.
> `_meta` does not identify a caller, since the client chooses it.

This hash is then passed as the `server_context` keyword argument to tool and prompt calls.
Each call of a handler receives a shallow copy, so a key that a handler sets is not seen by any other call,
not even by another handler of the same request.
The values themselves are shared: a handler that changes a nested hash or an object changes it for every caller.
A `server_context` that is not a `Hash` is passed as it is and is shared as a whole.

Note that the exception reporter does not receive this user-defined hash, and instrumentation
callbacks omit it unless you opt in with `instrument_server_context`.
See the [Configuration](/server/configuration/) page for the arguments they receive.

## Authenticated Identity

When the Streamable HTTP transport verifies bearer tokens (see [Authorization](/server/authorization/)), the verified
`MCP::Server::OAuth::AccessToken` is available to handlers as `server_context.auth_info` (`server_context[:auth_info]` when the context
is a plain Hash), and `server_context.require_scopes!("some:scope")` rejects the current operation with a JSON-RPC error when the token
lacks a scope. Without bearer authentication `auth_info` is `nil` and `require_scopes!` fails closed;
see [Accessing the Token in Handlers](/server/authorization/#accessing-the-token-in-handlers),
also for passing in the identity when something in front of the transport authenticates the caller.

## Request-specific `_meta` Parameter

The MCP protocol supports a special [`_meta` parameter](https://modelcontextprotocol.io/specification/latest/basic#general-fields) in requests that allows clients to pass request-specific metadata. The server automatically extracts this parameter and makes it available to tools and prompts as a nested field within the `server_context`.

{: .note }
> `_meta` is only merged when `server_context` is a `Hash`. When none is configured, handlers receive an empty `Hash`,
> with `_meta` merged in when the request carries one.
> If you assign a non-`Hash` value to `server_context`, `_meta` is not merged and tools will not see it
> under `server_context[:_meta]`. Keep `server_context` as a `Hash` if your tools need access to `_meta`.

**Access Pattern:**

When a client includes `_meta` in the request params, it becomes available as `server_context[:_meta]`:

```ruby
class MyTool < MCP::Tool
  def self.call(message:, server_context:)
    # Access provider-specific metadata
    session_id = server_context.dig(:_meta, :session_id)
    request_id = server_context.dig(:_meta, :request_id)

    # Access server's original context
    user_id = server_context.dig(:user_id)

    MCP::Tool::Response.new([{
      type: "text",
      text: "Processing for user #{user_id} in session #{session_id}"
    }])
  end
end
```

A `_meta` that is not an object is refused with `-32602` before any handler runs, on both lifecycles,
and a `null` `_meta` reads as absent, so `server_context[:_meta]`, when present, is always a `Hash`.

**Client Request Example:**

A `tools/call` request carrying `_meta`, as read by the tool above:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "tools/call",
  "params": {
    "name": "my_tool",
    "arguments": { "message": "Hello" },
    "_meta": {
      "session_id": "abc123",
      "request_id": "req_456"
    }
  }
}
```

### Distributed Tracing

Per SEP-414, the keys `traceparent`, `tracestate`, and `baggage` are reserved un-prefixed `_meta` keys for propagating
[W3C Trace Context](https://www.w3.org/TR/trace-context/) across MCP requests. The SDK guarantees these keys pass through
incoming request `_meta` untouched, and exposes their names as constants on `MCP::TraceContext` (`TRACEPARENT_META_KEY`,
`TRACESTATE_META_KEY`, `BAGGAGE_META_KEY`, and `META_KEYS`). The SDK does not depend on OpenTelemetry; bridge the values
to your tracing system yourself:

```ruby
class TracedTool < MCP::Tool
  def self.call(message:, server_context:)
    traceparent = server_context.dig(:_meta, :traceparent)
    # Hand traceparent/tracestate/baggage to your tracing library
    # (e.g. the opentelemetry-ruby gems) to continue the caller's trace.

    MCP::Tool::Response.new([{ type: "text", text: "ok" }])
  end
end
```

On the client side, every request method (`call_tool`, `read_resource`, `get_prompt`, `complete`, `ping`, and the `list_*` methods)
accepts a `meta:` keyword to inject these keys into the outgoing request, so trace context can flow on every request:

```ruby
meta = { MCP::TraceContext::TRACEPARENT_META_KEY => "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01" }

client.call_tool(tool: tool, arguments: { message: "Hello" }, meta: meta)
client.read_resource(uri: "file:///report.txt", meta: meta)
```
