---
layout: default
title: Events
nav_order: 7
---

# Events

Events (SEP-3415) is an extension (negotiated via [Capability Extensions](/extensions/capability-extensions/)) that lets a client
subscribe to things that happen in an upstream system, such as a new incident or a push to a repository, and resume from
a cursor after a disconnect. A server describes its event types in `events/list`, each with a schema for the subscription's
arguments and one for the event's payload. See the [Events specification](https://github.com/modelcontextprotocol/ext-events/blob/main/specification/beta/events/events.mdx),
published at the Beta stage of the extension lifecycle.

{: .important }
> Experimental. The extension is at the Beta stage and parts of it are still being settled, so the API on this page
> may change in a minor release, as the [versioning policy](https://github.com/modelcontextprotocol/ruby-sdk/blob/main/VERSIONING.md) describes.

The extension defines three delivery modes, none of them mandatory. The SDK implements the poll mode (`events/poll`),
on the server and on the client: the client asks for new events at the interval the server suggests, and the server keeps
no state per client.
The push mode (`events/stream`) and the webhook mode (`events/subscribe`) are not implemented.

{: .important }
> The extension requires the [stateless lifecycle](/server/discover/#the-stateless-modern-lifecycle) of MCP 2026-07-28.
> A client that connects with `initialize` is not offered it, and its methods answer `-32601` there.

## Serving Events

An event type is a subclass of `MCP::EventType`. Its `check` returns the events after a cursor:

```ruby
class IncidentCreated < MCP::EventType
  event_name "incident.created"
  title "Incident created" # optional, for display
  description "A new incident was opened"
  input_schema(properties: { service: { type: "string" } }, required: ["service"])
  payload_schema(properties: { id: { type: "string" }, severity: { type: "string" } })

  def self.authorize(arguments, server_context:)
    subject = server_context.auth_info&.subject
    !subject.nil? && Team.member?(subject, arguments[:service])
  end

  def self.check(arguments, cursor, max_events:, server_context:)
    return MCP::Events::Batch.new(cursor: Incident.latest_position(arguments[:service])) if cursor.nil?

    page = Incident.after(cursor, service: arguments[:service], limit: max_events)
    events = page.items.map do |incident|
      MCP::Events::Occurrence.new(event_id: incident.id, data: { id: incident.id, severity: incident.severity }, timestamp: incident.created_at)
    end

    MCP::Events::Batch.new(events: events, cursor: page.cursor, has_more: page.more?)
  end
end

server = MCP::Server.new(name: "incidents", events: [IncidentCreated])
```

Passing `events:` advertises `io.modelcontextprotocol/events` under `capabilities.extensions` in `server/discover`.
An empty Array serves an empty list; `nil` (the default) serves no events, and `events/list` then answers `-32601`.
An event type needs a name, a description, a `check` and an `authorize`; one without them is refused when it is registered.

`server.define_event` defines an event type without a class, its block being the `check`. Its `authorize:` is called
with the arguments and `server_context:`, so a lambda given for it declares that keyword:

```ruby
server.define_event(
  name: "incident.created",
  description: "A new incident was opened",
  input_schema: { properties: { service: { type: "string" } }, required: ["service"] },
  authorize: proc do |arguments, server_context:|
    subject = server_context.auth_info&.subject
    !subject.nil? && Team.member?(subject, arguments[:service])
  end,
) do |arguments, cursor, max_events:|
  next MCP::Events::Batch.new(cursor: Incident.latest_position(arguments[:service])) if cursor.nil?

  page = Incident.after(cursor, service: arguments[:service], limit: max_events)
  events = page.items.map { |incident| MCP::Events::Occurrence.new(event_id: incident.id, data: { id: incident.id }) }

  MCP::Events::Batch.new(events: events, cursor: page.cursor, has_more: page.more?)
end
```

The poll mode is served on the Streamable HTTP transport and on the stdio transport.

### What `check` Has to Do

`check(arguments, cursor)` is called for every `events/poll`. The server has already validated `arguments` against
`input_schema`, within the [limit on elements](/server/tools/#limits-on-tool-arguments) that the arguments of a tool have,
and it passes `max_events:` and, to an implementation that declares them, `max_age_ms:` and `server_context:`.
`max_events:` has to be taken (as a keyword, or with `**options`), since a client may ask for fewer events than are waiting
and only the event type can then say where the rest begins; an event type whose `check` does not take it is refused when it is registered.
It returns an `MCP::Events::Batch`:

- A `nil` cursor means "from now": the batch holds no events, only the `cursor` to resume from
  (an event type without a position to resume from is the exception, below).
- Otherwise the batch holds the events after the cursor, at most `max_events` of them, with `has_more: true` when more are
  already waiting, and the `cursor` after the last event it returns.
- A cursor the upstream can no longer serve from is answered from the oldest position it has, with `truncated: true`,
  so the client knows that events may have been skipped. It is never an error.
- `max_age_ms`, when the client sent it, moves the start to the later of the cursor and that long ago. An implementation
  that does not declare the keyword need not do anything: the server leaves out the events older than that and marks
  the batch `truncated`. Declaring it lets the upstream skip them instead of reading them.
- An event type whose upstream has no position to resume from returns `cursor: nil` in every batch, together with
  the events it still holds, for instance those of the last minutes. A client then polls with a `nil` cursor every time
  and drops the events it has already seen by their `event_id`, so events that happen while nobody polls are lost.
  A buffer that the event type keeps and addresses by cursor avoids that. For such a batch the server applies
  no `max_age_ms` and reports no `truncated`: there is no position that either could refer to.

An `MCP::Events::Occurrence` carries the `event_id`, which a client deduplicates on and which is best taken from
the upstream system's own stable identifier, the `data` that `payload_schema` describes, and a `timestamp`.
A batch that holds events for a `nil` cursor and names a cursor to resume from, or more than `max_events`, is a defect
of the event type and is answered as an internal error. An event that cannot be written as JSON is left out and reported,
and a batch that names a cursor then says `truncated`.

`next_poll_ms` (5,000 by default) is the interval the client is asked to wait, and `max_events` (100 by default)
the most one poll returns; a client's `maxEvents` can lower that limit and never raises it. Both can be set on the event type.

### Authorization

Every event type defines `authorize`, and the server refuses to register one that does not, so that who may read
an event is never left to a default.
`events/poll` has no subscribe step, so each poll is where the caller's permission is checked. `authorize` is called
before `check`, with the arguments and the request's [server context](/server/server-context/); a falsy answer refuses
the poll with `Forbidden` (`-32024`):

```ruby
class IncidentCreated < MCP::EventType
  def self.authorize(arguments, server_context:)
    subject = server_context.auth_info&.subject
    !subject.nil? && Team.member?(subject, arguments[:service])
  end
end
```

A request without a token has no `auth_info`, and a token may carry no subject (one issued to a client, for instance),
so `authorize` itself refuses a caller it cannot name, as above, and does not leave that to the lookup.

An event type can also raise `MCP::Events::Error.forbidden(message)`, `.resource_exhausted(message, limit:, max:)` or
`.unsupported(message, feature:)` from `check`. The message and the data reach the client, so they should hold nothing
internal; any other exception is reported and answered as an internal error without its message.

{: .important }
> An event type that is meant for every caller says so with an `authorize` that returns `true`
> (`authorize: proc { true }` with `define_event`). On a server that authenticates its callers, such an event type
> permits every one of them.

{: .important }
> Event payloads are delivered to an agent that may act on them, and they originate in systems the server does not control.
> Keep them to what identifies the event (an id, a subject, a severity) and let the client fetch the rest with a tool,
> which goes through the tool's own authorization.

### Streamable HTTP

On the [Streamable HTTP transport](/server/transports/), `events/poll` carries the event type's name in the `Mcp-Name`
header, and a property of `input_schema` annotated with `x-mcp-header` is mirrored in an `Mcp-Param-*` header,
as for [tools](/server/tools/). The transport refuses a request whose headers disagree with its body with HTTP 400 and `-32020`.

Polling works across several server processes as long as `check` reads from a store they share, since a cursor is all a poll needs.

## Subscribing from a Client

`MCP::Client` lists and polls event types once it is connected on the 2026-07-28 lifecycle to a server that advertised
the extension; otherwise every call below raises `MCP::Client::EventsNotAdvertisedError` without sending anything,
and `client.events_capability` is `nil`. A [custom transport](/client/transports/#custom-transports) says that it is
on that lifecycle by answering `modern?` with true.

```ruby
client = MCP::Client.new(transport: MCP::Client::HTTP.new(url: "https://example.com/mcp"))
client.connect(capabilities: { extensions: MCP::Events.capability })

client.list_events.events.each { |event| puts event["name"] } # one page; `next_cursor` names the next

client.watch_events(name: "incident.created", arguments: { service: "api" }, cursor: saved_cursor) do |batch|
  reload_incidents if batch.truncated
  batch.events.each { |event| handle(event["eventId"], event["data"]) }
  save_cursor(batch.cursor) if batch.cursor
end
```

The client works on the HTTP transport and on the stdio transport.

### Watching a Subscription

`watch_events` polls until its block breaks out or the `cancellation:` it was given is cancelled,
and yields each batch that holds events, moves the cursor or reports a gap:

- Between polls it waits for the interval the server asks for, never less than `poll_interval_floor:` seconds
  (1 by default, and more than 0) nor more than `max_poll_interval:` seconds (an hour by default).
  Both are finite numbers, and the maximum is not below the floor.
- While the server reports more events waiting it polls again at once, up to 100 times in a row.
  A server that keeps reporting more events
  without delivering any or moving the cursor is polled at the floor, not in a loop.
- An event whose `eventId` it already yielded is dropped (it remembers the last 1,000).
- A poll that fails for the connection or for the server, an internal error (`-32603`) included,
  is sent again after a wait of 1 to 5 seconds that doubles up to a minute, whatever the two intervals above are,
  for as long as it takes: the watch says nothing meanwhile.
  A stdio server that has ended or closed its output is not waited for,
  nor is one that closed its input once a write to it has failed (a request it read before is still waited for):
  the failure is raised, and closing the transport and connecting again starts the server anew.
  Neither is a failure that left the transport closed, such as a frame of a stdio server over `max_line_bytes:`.
- An event type the server does not know, or whose schema it says has changed, is looked for in `events/list` once more
  and polled again while it is still offered. A second such answer is raised.

A `break` in the block ends the watch. An `MCP::Cancellation` ends it from another thread, and ends the wait
between two polls as well:

```ruby
cancellation = MCP::Cancellation.new
watcher = Thread.new do
  client.watch_events(name: "incident.created", arguments: { service: "api" }, cursor: saved_cursor, cancellation: cancellation) do |batch|
    batch.events.each { |event| handle(event["eventId"], event["data"]) }
    save_cursor(batch.cursor) if batch.cursor
  end
end

# On shutdown:
cancellation.cancel(reason: "shutting down")
watcher.join
```

### Polling Once

`poll_events` is a single read, for an application that schedules its own polls. Its result holds `events`, `cursor`,
`truncated`, `has_more` (more events are already waiting) and `next_poll_ms` (the interval the server asks for,
`nil` when it names none):

```ruby
batch = client.poll_events(name: "incident.created", arguments: { service: "api" }, cursor: saved_cursor, max_events: 50)

reload_incidents if batch.truncated
batch.events.each { |event| handle(event["eventId"], event["data"]) }
save_cursor(batch.cursor) if batch.cursor

interval = batch.next_poll_ms.is_a?(Numeric) ? batch.next_poll_ms / 1000.0 : 5
schedule_next_poll(batch.has_more ? 1 : interval.clamp(1, 3_600))
```

`has_more` and `next_poll_ms` are the server's word: bound the wait from both sides, as above, so that a server
can make the application neither poll without a pause nor stop polling.

Unlike `watch_events`, it does not drop an event it has returned before, and it raises a poll that failed
where the watch would wait and poll again.

### Errors

`poll_events` raises the errors below, and `watch_events` raises those it does not recover from:

- `MCP::Client::EventsNotAdvertisedError`: the server has not advertised the extension, or the connection is not
  on the 2026-07-28 lifecycle. Nothing was sent. A client that is not connected gets it as well, with a message
  that says so: a watch whose transport is closed between two polls ends this way.
  Closing the transport does not end the wait the watch is in, so the error is raised at the next poll:
  a cancellation is what ends a wait.
- `MCP::Client::ServerError`: the server answered with a JSON-RPC error, whose `code` and `data` the error carries.
  The codes of the extension are the constants of `MCP::Events::ErrorCodes` (`NOT_FOUND`, `FORBIDDEN`,
  `RESOURCE_EXHAUSTED`, `UNSUPPORTED`); arguments that do not match `inputSchema` are answered with `-32602`.
- `MCP::Client::RequestHandlerError`: the request failed below JSON-RPC, such as an HTTP refusal (`401`, `403`, `404`)
  or an answer over the limit on a message's size. The `error_type` of a refusal says which it was
  (`:unauthorized`, `:forbidden`, `:not_found`).
- `MCP::Client::EventsResultError`: the server answered with something that is not a result of the method.
- `MCP::CancelledError`: the `cancellation:` given to `poll_events` or `list_events` was cancelled. `watch_events` returns
  when its own cancellation is cancelled, and does not raise.

```ruby
begin
  client.watch_events(name: "incident.created", arguments: { service: "api" }, cursor: saved_cursor) { |batch| handle_batch(batch) }
rescue MCP::Client::ServerError => e
  raise unless e.code == MCP::Events::ErrorCodes::FORBIDDEN

  forget_subscription("incident.created", service: "api")
end
```

Compare a code with its constant, not with a number: the allocation of the extension's error codes is not final.

### Cursors

The cursor belongs to the application:

- Persist `batch.cursor` once the batch is handled, and pass it as `cursor:` to resume after a restart.
- A `nil` cursor asks for events from now on, and is never something to store.
- `batch.truncated` means that events may have been skipped before this batch; re-read the state that matters with a tool.
- `max_age_ms:` bounds how far back a stale cursor may replay, for a client that was offline for long.
  `watch_events` sends it until the backlog that its first poll found is read.

### Routing Headers

On the HTTP transport the client sets `Mcp-Name`, and it mirrors `x-mcp-header` arguments into `Mcp-Param-*` headers
for the event types it has listed, so an argument the server annotated that way is also visible to intermediaries.
A poll the server refuses for its headers makes the client list the event types again and send the poll once more.

{: .important }
> Treat an event's `data` as untrusted input, as a tool result is: it describes something that happened in a system
> neither the client nor the server controls, and it may reach a model.
