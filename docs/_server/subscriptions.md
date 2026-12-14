---
layout: default
title: Subscriptions
nav_order: 13
redirect_from:
  - /server/notification-subscriptions/
---

# Subscriptions

`subscriptions/listen` is the long-lived notification subscription stream of MCP 2026-07-28 (SEP-2575),
replacing the legacy HTTP GET listening stream.

## Subscribing

The client opts in via the `notifications` filter (`toolsListChanged` / `promptsListChanged` / `resourcesListChanged` / `resourceSubscriptions`),
the server acknowledges the honored subset with `notifications/subscriptions/acknowledged` as the first stream message,
and every delivered notification carries the correlating `io.modelcontextprotocol/subscriptionId` in `_meta`.
The honored subset follows the capabilities the server declares (`listChanged` and `subscribe` flags).

`subscriptions/listen` takes the place of `resources/subscribe` in this lifecycle, so the URIs in `resourceSubscriptions`
are passed to `Server#resources_subscribe_handler` one at a time, each as `{ uri: }`,
with the listen request's `_meta` added when it carries one, and, when the handler declares it, a `server_context` holding the request's `auth_info`.
A URI the handler raises for is left out of the acknowledgement, and the stream receives no `notifications/resources/updated` for it.
Only whether the handler raised counts: its return value, including `false`, `nil`, or a `{ _meta: ... }` Hash, is discarded and accepts the URI.
Unlike a `resources/subscribe` request, the `server_context` has no session, related request id, or cancellation,
so session-scoped helpers such as `notify_resources_updated` do nothing there.

The handler is consulted once, when the stream opens, and its decision is not re-evaluated while the stream stays open,
so a later change in its answer takes effect only on a new stream.
An authenticated stream ends under the stream expiry rules in [Authorization](/server/authorization/),
and any stream ends when either side closes the connection or the transport closes.

Each URI the handler raises for is reported to the exception reporter, one report per denied URI as for a denied `resources/subscribe` request,
so a listen request naming many denied URIs produces as many reports.

Whatever the handler records, such as a watcher or a counter, gets no paired cleanup.
`resources_unsubscribe_handler` is not called when the stream ends, since the subscription lasts as long as the stream,
and the handler may have run for a request that then opens no stream,
such as one refused when two listen requests race for the last slot under `max_listen_subscriptions:`.

```ruby
server.resources_subscribe_handler do |params, server_context:|
  unless readable?(server_context.auth_info, params[:uri])
    raise MCP::Server::RequestHandlerError.new("Forbidden", params, error_type: :invalid_params)
  end
end
```

The client opens the stream with a `subscriptions/listen` request:

```json
{
  "jsonrpc": "2.0",
  "id": "listen-1",
  "method": "subscriptions/listen",
  "params": {
    "notifications": { "toolsListChanged": true, "resourceSubscriptions": ["file:///a.txt"] },
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientInfo": { "name": "my_client", "version": "1.0.0" },
      "io.modelcontextprotocol/clientCapabilities": {}
    }
  }
}
```

The first SSE event on the stream is the acknowledgement:

```json
{
  "jsonrpc": "2.0",
  "method": "notifications/subscriptions/acknowledged",
  "params": {
    "notifications": { "toolsListChanged": true, "resourceSubscriptions": ["file:///a.txt"] },
    "_meta": { "io.modelcontextprotocol/subscriptionId": "listen-1" }
  }
}
```

## Delivery Semantics

A stream delivers only the changes that happen after its acknowledgement; it is not a replay log.
Nothing is queued while no stream is connected, and a dropped stream is gone together with anything it missed.
Clients fetch the current state after subscribing and treat each notification as a cue to refetch,
rather than as a payload.

## Transport Support

The stream is served on the Streamable HTTP modern path; stdio answers `-32601`.
A host that cannot hold an SSE response open (such as the [Rails controller pattern](/server/transports/#rails-controller),
which buffers the body) declines the method with `serve_subscriptions_listen: false`, answering `-32601` and dropping
the `listChanged`/`subscribe` flags from discovery.

## Limits and Keepalives

Concurrent streams are capped by `max_listen_subscriptions:` (default 1000; pass `nil` to remove the cap), and each stream receives an SSE keepalive
comment frame every `listen_keepalive_interval:` seconds (default 15) so a dropped connection frees its slot; pass `listen_keepalive_interval: nil`
when an upstream proxy already keeps the stream alive.

A notification is written to one stream after another, so a client that stops reading its stream must not hold the others up.
A notification, an acknowledgement or a keepalive that has not been written within `stream_write_timeout:` seconds (default 10) ends that stream,
as a failed write does, and delivery moves on; pass `stream_write_timeout: nil` to wait without limit. The same bound applies to
the notifications and server-to-client requests written to the streams of a session.
The bound is per stream: each stalled stream still holds a notification back for that long once, before it is dropped,
and for up to twice that long when closing it blocks as well, so the waits of several stalled streams add up.
A reader too slow to take a frame in that time is dropped like one that stopped.

The resource URIs one request names in `resourceSubscriptions` are held for the life of the stream, so the total byte length
of the distinct URIs is bounded by `max_resource_subscription_bytes:` (default 64 KiB, about a thousand ordinary URIs;
pass `nil` to remove the bound). The number of distinct URIs is bounded as well, at 1024, and that bound always applies,
since each retained URI carries a fixed cost however short it is. Duplicates are dropped before either bound is measured,
and the acknowledgement echoes the deduplicated list. A request over either bound is rejected with HTTP 400 and JSON-RPC `-32602`,
as is one whose `resourceSubscriptions` is not an array of strings.
Together with `max_listen_subscriptions`, these bound both the bytes and the number of URIs the listen streams can retain.

```ruby
transport = MCP::Server::Transports::StreamableHTTPTransport.new(
  server,
  max_listen_subscriptions: 500,
  max_resource_subscription_bytes: 16 * 1024,
  listen_keepalive_interval: 30,
)
```

A stream stays open until the client closes the connection; on graceful shutdown via `transport.close`,
each open stream receives its `subscriptions/listen` response before closing.
`close` waits at most 5 seconds in all for those responses to be written: a stream whose client stopped reading
is closed without one when that time is up, and the client re-sends its `subscriptions/listen` request.

## Scaling Past One Process

Changes travel from the notifying code to the open streams over a subscription bus.
The default bus is in-process and belongs to one transport: it delivers to the streams that transport holds, which is the right answer for
a single-process server (two transports in one process share a bus only when handed the same instance).
In a multi-process deployment (Puma clustered mode, or several instances behind a load balancer), each worker holds only
the streams it accepted, so a change published in one worker reaches the others only through an external pub/sub system.

Pass a custom bus via `subscription_bus:`. A bus implements two methods: `publish(event)` delivers the event to the listeners registered in every process,
including the publishing one, and `subscribe { |event| ... }` registers a listener and returns a callable that unregisters it.
The bus carries typed events (`MCP::Subscriptions::ToolsListChanged`, `PromptsListChanged`, `ResourcesListChanged`, and `ResourceUpdated` with its `uri`),
never JSON-RPC: acknowledgements, per-stream filtering, and `subscriptionId` stamping stay in the transport, so a bus implementation
can only move events between processes.

A server that serves [tasks](/extensions/tasks/#running-several-processes) puts three more events on a bus it was given:
`MCP::Subscriptions::TaskStatusChanged` with its `task` (what `tasks/get` answers, the result of the tool included),
`TaskCancelRequested` with its `task_id` and `owner`, and `TaskInputSupplied` with its `task_id`, `owner` and `input_responses` (the answers of a client).
A bus has to carry them like the others, and the broker then sees results and answers.
A listener that receives a request for a task may itself publish, and write to the task store, on the thread that delivers the event:
a cancellation that was handed over is announced from there. A bus therefore holds no lock while it delivers,
and does not publish on the connection its reader subscribes with.

The contract a custom bus honors is small. The unregistering callable is idempotent, since the transport calls it on `close`
and a second call must be harmless. Listeners run outside the bus's own locks, on whichever thread receives the event
(the broker reader's, typically), and a listener already selected for delivery may still run after the callable returns;
the transport tolerates that, because every stream write checks the stream's closed flag under the stream's own mutex.
The callable has to remove the listener as well: a closed transport ignores the events a listener left on the bus still receives,
but the bus keeps that transport in memory for as long as it keeps the listener.

The transport writes to every matching stream before its listener returns, so a stalled stream delays the listeners after it.
With the default bus that happens on the thread that emitted the change, which waits for it as well.
With an external bus the streams are typically written on the thread that receives the event, within `stream_write_timeout:` per write,
and `publish` still runs on the thread that emitted the change, so a broker round trip belongs behind a timeout rather than an unbounded wait.
A `publish` that raises is reported through the exception reporter without failing the code that emitted the change.
Nothing then delivers the change to the `subscriptions/listen` streams in place of the bus, those of the publishing worker included,
while that worker's other deliveries of the notification still run.
Whatever can publish to the broker can put change events in front of every matching stream in every worker,
so the broker needs the same trust as the server processes themselves.

A Redis-backed sketch (the SDK bundles no broker adapter; `encode` and `decode` are the implementation's own,
for example JSON with an event-kind field mapped back to the typed classes):

```ruby
class RedisSubscriptionBus
  def initialize(redis_config)
    @mutex = Mutex.new
    @listeners = {}
    @redis = Redis.new(redis_config)

    # Each worker runs one reader: decode arriving messages and hand them to every listener.
    Thread.new do
      Redis.new(redis_config).subscribe("mcp-events") do |on|
        on.message do |_channel, message|
          event = decode(message)

          # Snapshot under the lock, deliver outside it: a listener may subscribe or
          # unsubscribe without deadlocking, and a slow listener does not hold the lock.
          listeners = @mutex.synchronize { @listeners.values }

          listeners.each do |listener|
            listener.call(event)
          rescue => e
            # A raising listener must not kill the reader thread, which would silently stop cross-worker
            # delivery for this worker, nor cost the remaining listeners their delivery, as in the default bus.
            MCP.configuration.exception_reporter.call(e, { error: "subscription bus listener failed" })
          end
        rescue => e
          # A message this worker cannot decode is reported and skipped; the reader keeps running.
          MCP.configuration.exception_reporter.call(e, { error: "subscription bus message rejected" })
        end
      end
    end
  end

  def publish(event)
    @redis.publish("mcp-events", encode(event))
  end

  def subscribe(&listener)
    token = Object.new

    @mutex.synchronize do
      @listeners[token] = listener
    end

    proc do
      @mutex.synchronize { @listeners.delete(token) }
    end
  end
end

transport = MCP::Server::Transports::StreamableHTTPTransport.new(
  server, subscription_bus: RedisSubscriptionBus.new(url: ENV["REDIS_URL"])
)
```

Note that `publish` does not call the local listeners itself: the publishing worker receives its own message back through Redis,
so every worker delivers a message it receives through the same arrival path, once. Nothing is queued for a worker
whose reader is not subscribed at that moment; the changes published meanwhile never reach its streams.

The sketch leaves out what a production adapter needs beyond it: wait for the subscription to be established
(`on.subscribe` in redis-rb) before the worker serves traffic, or the changes published in the meantime miss its streams;
supervise the reader, since a lost connection ends the `subscribe` call and the rescue in the sketch covers one message only;
stop the reader when the transport closes; and build the bus after the process forks,
so each Puma worker opens its own connection and reader instead of sharing one across the fork.

See [Notifications](/server/notifications/) for the notification types themselves and their session scoping.
