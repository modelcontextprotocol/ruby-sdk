---
layout: default
title: Cancellation
nav_order: 5
---

# Cancellation

`MCP::Client` lets the caller cancel a request it has already issued,
per the [MCP `notifications/cancelled` utility](https://modelcontextprotocol.io/specification/latest/basic/patterns/cancellation).
The recommended pattern is to pass
an `MCP::Cancellation` token into the request method, run the request on a worker thread, and call
`cancellation.cancel(reason:)` from another thread. The server is told, with `notifications/cancelled` or,
on the [modern lifecycle over HTTP](#modern-lifecycle-over-http), by closing the connection of the request,
and the calling thread is woken up with `MCP::CancelledError`:

```ruby
client = MCP::Client.new(transport: transport)
cancellation = MCP::Cancellation.new

Thread.new do
  client.call_tool(name: "slow_tool", arguments: {}, cancellation: cancellation)
rescue MCP::CancelledError
  # cleanup
end

# Later, from another thread:
cancellation.cancel(reason: "user pressed cancel")
```

All request methods (`tools`, `list_tools`, `resources`, `list_resources`, `resource_templates`, `list_resource_templates`,
`prompts`, `list_prompts`, `call_tool`, `read_resource`, `get_prompt`, `complete`, `discover`, `ping`) accept the `cancellation:` keyword.
Request ids are managed internally, so the token is the only thing a caller needs to cancel a request.

{: .note }
> Except on the modern lifecycle over HTTP, described below, the SDK's worker thread that is blocked on the underlying I/O
> is *not* force-killed when a cancel wins the race;
> it stays blocked until the transport actually returns (or the user closes the transport). This matches the server-side
> `StreamableHTTPTransport#send_request` trade-off. For `Client::HTTP`
> the leak resolves as soon as the server sends any response; for `Client::Stdio` you may need to call `client.transport.close`
> to free the thread if the server stops responding entirely. Later requests on the same `Client::Stdio` connection
> still get their own responses while that thread waits. The cancel-dispatch thread waits for the worker's send-boundary signal
> (`&on_sent` from `send_request`) before it tells the server, so the cancel is held until the worker has at
> least committed to writing the request; while the worker is wedged the cancel is deferred along with it.

## Modern lifecycle over HTTP

On a [modern](/client/lifecycle/) connection over Streamable HTTP, closing the response stream of a request is
the cancellation signal (MCP 2026-07-28, [cancellation](https://modelcontextprotocol.io/specification/latest/basic/patterns/cancellation)):
a server treats the disconnect as cancellation, and no `notifications/cancelled` is expected. `Client::HTTP` therefore
sends none. It interrupts the SDK's worker thread while that thread is in the HTTP adapter for the request, which closes
the connection and ends the thread. The calling thread raises `MCP::CancelledError` as on the legacy lifecycle.

The worker thread is interrupted only while the adapter sends the request or reads the response. A cancel that arrives
at any other moment (in a Faraday middleware of the application, while a token is read or renewed, or while a handler
registered with `on_server_request` runs and its answer is sent) takes effect when the adapter is next entered, or when
the handler has returned: the request is then not sent, or not sent again, and its connection is closed.

A server notices the close only at its next write to the response stream (the server of this SDK writes a keepalive
every 15 seconds by default), and a request answered with a single buffered response runs to completion on the server.

The cancellation relies on the Faraday connection that the block given to `Client::HTTP.new` configures:

- A middleware must keep the `context` of the request options (it may add to it). When the context is replaced,
  a cancel that arrives once the middleware stack has been entered does not stop the request: it is sent if it was not yet,
  the caller still raises `MCP::CancelledError` and no notification is sent, but the worker thread ends only when the server answers.
- The adapter must be called on the thread that called `send_request`. When a middleware calls it on another thread,
  the request is likewise not interrupted and ends cancelled when the server answers.
- The adapter must discard a connection on which an exception was raised in the middle of an exchange, as the default `net_http` adapter does.
  Only that adapter is tested.
- A middleware sees `MCP::CancelledError` pass through it when the request is cancelled. One that rescues it and retries is refused at the next attempt;
  one that wraps it into another error changes what a direct caller of `send_request` receives.

## Wire-order guarantees

`Client::Stdio` serializes the request write and any subsequent `notifications/cancelled` write through a single `@write_mutex`,
so the server is guaranteed to read the request line before the cancel line.

On the legacy lifecycle, `Client::HTTP` cannot offer the same wire-arrival guarantee. Faraday's synchronous `post` does not expose a post-write / pre-response hook,
so the SDK yields just before the request POST is dispatched. After the yield, the cancel-dispatch thread issues a separate `notifications/cancelled` POST
on its own connection, and the two POSTs may overlap on the network. The spec is satisfied either way: the sender has already issued the request and
still believes it to be in-progress when issuing the cancel ([MCP cancellation spec](https://modelcontextprotocol.io/specification/latest/basic/patterns/cancellation)),
and on the receiver side, "receivers MAY ignore a cancellation notification whose `requestId` is unknown" covers the case where the cancel POST
happens to arrive first. The calling thread raises `MCP::CancelledError` regardless of network ordering.

## Custom transports

Custom transports that want to support `cancellation:` must implement `send_notification(notification:)` so `notifications/cancelled` can be delivered.
They should also accept the optional block passed to `send_request(request:, &on_sent)` and call it once the request bytes have been handed off to the wire
(under a write-side mutex for stdio-style transports, immediately before the synchronous round-trip for HTTP-style transports).
The cancel-dispatch thread waits on this signal before sending `notifications/cancelled`. Transports that do not invoke the block fall back to waiting for
the worker thread to terminate, which preserves wire-order at the cost of delaying the cancel notification until the request has fully completed.

## Server Side

How servers observe cancellation in their handlers is documented on the server [Cancellation](/server/cancellation/) page.
