---
layout: default
title: Tasks
nav_order: 6
---

# Tasks

The SDK implements the [MCP Tasks extension](https://github.com/modelcontextprotocol/ext-tasks) (`io.modelcontextprotocol/tasks`, SEP-2663),
which lets a server answer a `tools/call` request with a task handle instead of a final result.
The client then polls the task until it ends.
The [Tasks overview](https://modelcontextprotocol.io/extensions/tasks/overview) of the specification describes the protocol.

{: .important }
> The extension is Beta and may change with its specification, and so may this API.
> It exists on the 2026-07-28 lifecycle only, and it replaces the experimental tasks of the 2025-11-25 specification,
> which were removed from the core protocol and are not wire-compatible.

A client opts in by declaring the extension in the capabilities of each request.
The server then decides per request whether to answer with a `CreateTaskResult` (`resultType: "task"`);
there is no `task` request parameter and no negotiation per tool.

With the SDK's client, `call_tool` returns the task, `get_task` reads its status and its result once it has ended,
`update_task` answers a task that waits for input, and `cancel_task` stops it. `wait_task` does the polling and the answering.

## Serving tasks

Enable the extension by passing `task_augmentation:`, a callable that decides whether a `tools/call` becomes a task:

```ruby
server = MCP::Server.new(
  name: "my_server",
  tools: [SlowTool],
  # A truthy value creates a task. `:required` also refuses, with error -32021,
  # a client that did not declare the extension.
  task_augmentation: ->(request) { request[:name] == "slow_tool" },
)
```

This registers `tasks/get`, `tasks/update` and `tasks/cancel`, and declares the extension in the server's capabilities.
A request from a client that did not declare the extension runs synchronously, unless the callable answered `:required`.

These options tune the feature:

- `task_store:` keeps a record of each task where the other processes of the server can read it. Without one, a task is known only to the process that created it. See [Running several processes](#running-several-processes).
- `task_executor:` runs the work. The default, `MCP::Server::TaskExecutor::Thread`, uses at most 16 threads (`max_threads:`) and makes further work wait its turn; a tool that never returns keeps its thread. `MCP::Server::TaskExecutor::Synchronous` runs the work inline, for tests.
- `task_ttl_ms:` is how long a task is kept, counted from its creation (5 minutes by default). After that it can no longer be read, and if it is still running it is asked to stop the next time a task is looked up or created. `nil` keeps every task until the process ends, so set `max_tasks:` to `nil` as well or the store fills up for good.
- `task_poll_interval_ms:` is the polling interval suggested to clients (5 seconds by default).
- `max_tasks:` bounds the tasks kept at once in this process, finished ones included, and the work that is scheduled and has not ended (1000 by default; `nil` for no bound). It is one bound for all clients. While it is reached, a request runs synchronously instead, and one that requires a task is refused.

A tool reaches its task through `server_context.task`, to publish a status message, and sees a cancellation through `server_context.cancelled?`:

```ruby
class SlowTool < MCP::Tool
  def self.call(server_context:)
    server_context.task&.update_status_message("crunching")
    return MCP::Tool::Response.new([{ type: "text", text: "stopped" }]) if server_context.cancelled?

    MCP::Tool::Response.new([{ type: "text", text: "done" }])
  end
end
```

Cancellation is cooperative: `tasks/cancel` marks a task that has not ended `cancelled` at once, the tool is not interrupted,
and whatever it returns afterwards is discarded.
Progress and log notifications are not delivered from a tool that runs as a task.

A tool result with `isError: true` is a `completed` task.
A task is `failed` when the tool raises, and its `error` is the JSON-RPC error a synchronous call would have answered:
that of an `MCP::Server::RequestHandlerError` the tool raised,
and an internal error that names the tool and nothing else for any other exception, which goes to the exception reporter.

## Running several processes

A task lives in the process that created it, which is also the one that runs its tool.
A server that runs as several processes, such as Puma with workers or several instances behind a load balancer,
answers "Task not found" from every other process unless the processes share a task store:

```ruby
class RedisTaskStore
  def initialize(redis)
    @redis = redis
  end

  def write(task_id, record, expires_in:)
    @redis.set("mcp:task:#{task_id}", record, px: (expires_in * 1000).ceil)
  end

  def read(task_id)
    @redis.get("mcp:task:#{task_id}")
  end

  def delete(task_id)
    @redis.del("mcp:task:#{task_id}")
  end
end

server = MCP::Server.new(
  name: "my_server",
  tools: [SlowTool],
  task_augmentation: ->(_request) { true },
  task_store: RedisTaskStore.new(Redis.new),
)
```

The server writes a record of each task to the store before it answers the request that created the task, and again after each change.
A record is a String whose format belongs to the SDK, and `expires_in` is the number of seconds the task has left.
The store decides nothing: the server checks the owner and the retention of a task on the record it reads.
No store is bundled.

With a task store, any process answers `tasks/get`. The work itself does not move, so what a client sends for a task has to reach the process that runs it.
A transport that was given a [subscription bus](/server/subscriptions/#scaling-past-one-process) that reaches the other processes carries it there:

- `tasks/cancel` and `tasks/update` that reach another process are handed to the process that runs the task, which checks the owner again before it acts. For a task that has not ended, a `tasks/update` is acknowledged once the bus has taken its answers and refused with an error otherwise, and a `tasks/cancel` is acknowledged whether or not the bus took it. Both are lost when no process runs the task any more.
- `notifications/tasks` reach the `subscriptions/listen` streams of every process, for the tasks each stream may follow.

Passing a bus says that the other processes are behind it: with one that stays in its process, a `tasks/update` for a task of another process is acknowledged and goes nowhere.

Without a bus:

- `tasks/cancel` stops a task only in the process that runs it. Any other process acknowledges the request and changes nothing, which the specification allows: a cancellation is a request.
- `tasks/update` has to reach the process that runs the task. Any other process refuses it with an error while the task has not ended, so a tool that asks for input should not become a task on such a server.
- `notifications/tasks` are sent by the process that runs the task, to the streams that process holds.

Either way, the record of a task whose process has stopped keeps its last status until the retention of the task ends, so a task store needs a `task_ttl_ms:`.

{: .important }
> A task store holds the results of the tools and the input requests of every client, and needs the same protection as the server itself:
> whoever can write to it can change what any client reads.
> The same goes for a subscription bus that carries task events, which also sees the answers of clients and can cancel or answer any task.

## Who may access a task

A task belongs to the principal that created it:
the issuer, subject and client of the token that authenticated the `tools/call`, as `server_context.auth_info` reports them.
`tasks/get`, `tasks/update` and `tasks/cancel` answer "Task not found" to anyone else, the same answer as for an id that does not exist.

A token that names neither a subject nor a client, or names them as empty strings, gets no task,
since its tasks could not be told apart from those of any other such token:
its requests run synchronously, and one that requires a task is refused.
A custom token verifier makes tasks available by setting `subject:` or `client_id:` on the `MCP::Server::OAuth::AccessToken` it returns.

{: .important }
> A server that verifies no token has no principal to bind a task to.
> There the task id, a random UUID, is all a caller needs, so it must be kept as secret as the result it leads to.
> The id travels in the `Mcp-Name` header of the task methods, where intermediaries can read it.

The tool runs with the authorization of the request that created the task, each time it runs. A run that would start after that token has expired fails the task instead.
Access is decided by the principal alone: the scopes a tool requires are checked when the tool runs, not on the task methods.

## Task input

A tool that runs as a task can ask the client for input by returning an `MCP::Server::InputRequiredResult`,
as it would for a [multi round-trip request](/server/mrtr/).
The task then waits in the `input_required` status: `tasks/get` shows the outstanding `inputRequests`,
and the client answers them with `tasks/update`.
Answers may arrive a few at a time, and answers for keys that are not outstanding are ignored.
Once every request is answered, the tool runs again with the answers in `server_context.input_responses`,
together with those of the original request and the `requestState` it returned.

```ruby
class GreetingTool < MCP::Tool
  def self.call(server_context:)
    answer = server_context.input_response("who")
    unless answer
      return MCP::Server::InputRequiredResult.new(
        input_requests: {
          "who" => { method: "elicitation/create", params: { message: "Who should I greet?" } },
        },
      )
    end

    MCP::Tool::Response.new([{ type: "text", text: "Hello, #{answer.dig(:content, :name)}!" }])
  end
end
```

Each key of `inputRequests` may be used once over the lifetime of a task.

The requests are the ones a multi round-trip request embeds, `elicitation/create`, `sampling/createMessage` and `roots/list`,
so the client answers them with the handlers it registers for [multi round-trip requests](/client/mrtr/).
`wait_task`, and with it `call_tool(wait_for_task: true)`, calls the handler of each request once and sends the answers with `tasks/update`:

```ruby
client.connect(mode: :modern, capabilities: MCP::Tasks.capability.merge(elicitation: { form: {} }))
client.on_elicitation do |params|
  { action: "accept", content: { name: "Ruby" } }
end

response = client.call_tool(name: "greeting_tool", wait_for_task: true)
```

Without a handler, read the requests from the task and send the answers with `update_task`:

```ruby
task = client.get_task(task_id: task_id)
task["status"] # => "input_required"
task["inputRequests"] # => { "who" => { "method" => "elicitation/create", "params" => { "message" => "Who should I greet?" } } }

client.update_task(task_id: task_id, input_responses: { "who" => { action: "accept", content: { name: "Ruby" } } })
```

## Status notifications

Besides polling, a client can be told of status changes with `notifications/tasks`, which carries the same state as `tasks/get`.
The server sends one after a status change, with the state the task has by then, so the last one a task sends reports its latest status
and two changes close together may both report the later one. Like any notification it may not arrive, so `tasks/get` stays the authority.
It asks for them per task with the `taskIds` member of a `subscriptions/listen` filter; the acknowledgement lists the ids that were honored.
Only tasks of the principal that listens are honored, and `taskIds` without the extension declared is refused with error `-32021`.
The notification is never sent on other streams, and a transport without `subscriptions/listen`, such as stdio, sends none,
so polling always works.

## Routing header

Over Streamable HTTP, `tasks/get`, `tasks/update` and `tasks/cancel` carry the task id in the `Mcp-Name` header,
so an intermediary can route them to the instance that holds the task.
`MCP::Client::HTTP` sets it, and the server refuses a request whose header is missing or differs from `params.taskId`.

## Using tasks from the client

Declare the extension when connecting, then either let `call_tool` wait for the task or drive it yourself:

```ruby
client.connect(mode: :modern, capabilities: MCP::Tasks.capability)

# Polls `tasks/get` until the task ends and returns the tool result.
response = client.call_tool(name: "slow_tool", wait_for_task: true)

# Or take the `CreateTaskResult` and drive the task.
response = client.call_tool(name: "slow_tool")
task_id = response.dig("result", "taskId")
task = client.wait_task(task_id: task_id, timeout: 60)
task.dig("result", "content")
```

`get_task`, `update_task` and `cancel_task` send the three task methods.
`wait_task` waits between polls for the interval the server suggests, for at least 0.1 seconds and at most a day, unless `timeout:` ends sooner.
It raises `MCP::Client::TaskFailedError`, `MCP::Client::TaskCancelledError`,
or `MCP::Client::TaskTimeoutError` once `timeout:` seconds have passed, which it checks between polls.
It answers `input_required` tasks with the handlers registered through `on_elicitation`, `on_sampling` and `on_roots`,
polling again at once after an answer,
and raises `MCP::Client::TaskInputRequiredError` when no handler matches, leaving `update_task` to the caller.
It raises the same error when a task asks for input after `input_required_max_rounds` rounds of answers,
the cap that `MCP::Client.new` takes for [multi round-trip requests](/client/mrtr/).
