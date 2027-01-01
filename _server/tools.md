---
layout: default
title: Tools
nav_order: 4
---

# Tools

MCP spec includes [Tools](https://modelcontextprotocol.io/specification/latest/server/tools) which provide functionality to LLM apps.

## Defining Tools

This gem provides a `MCP::Tool` class that can be used to create tools in three ways.

### 1. As a class definition

Subclass `MCP::Tool` and declare the metadata with class-level helpers; `call` implements the tool:

```ruby
class MyTool < MCP::Tool
  title "My Tool"
  description "This tool performs specific functionality..."
  input_schema(
    properties: {
      message: { type: "string" },
    },
    required: ["message"]
  )
  output_schema(
    properties: {
      result: { type: "string" },
      success: { type: "boolean" },
      timestamp: { type: "string", format: "date-time" }
    },
    required: ["result", "success", "timestamp"]
  )
  annotations(
    read_only_hint: true,
    destructive_hint: false,
    idempotent_hint: true,
    open_world_hint: false,
    title: "My Tool"
  )

  def self.call(message:, server_context:)
    MCP::Tool::Response.new([{ type: "text", text: "OK" }])
  end
end

tool = MyTool
```

### 2. Using the `MCP::Tool.define` method

`MCP::Tool.define` builds a tool from keyword arguments, with the block as its implementation:

```ruby
tool = MCP::Tool.define(
  name: "my_tool",
  title: "My Tool",
  description: "This tool performs specific functionality...",
  annotations: {
    read_only_hint: true,
    title: "My Tool"
  }
) do |server_context:|
  MCP::Tool::Response.new([{ type: "text", text: "OK" }])
end
```

### 3. Using the `MCP::Server#define_tool` method

`MCP::Server#define_tool` registers the tool directly on a server instance:

```ruby
server = MCP::Server.new
server.define_tool(
  name: "my_tool",
  description: "This tool performs specific functionality...",
  annotations: {
    title: "My Tool",
    read_only_hint: true
  }
) do |server_context:|
  MCP::Tool::Response.new([{ type: "text", text: "OK" }])
end
```

The [`server_context`](/server/server-context/) parameter gives access to the `server_context` passed into the server.
Its values are the same for every caller, so take the caller from `server_context.auth_info` unless the server is built for each request.

To replace the tools after the server is built, assign an Array to `MCP::Server#tools=`. It indexes them by name and runs the same
checks as the constructor, duplicate names included, leaving the previous tools in place when one fails.

To make the visible *tools* depend on the request, register a `tools_list_handler`. The block returns the tool collection for the request,
so the visible tools can vary by the authenticated principal or the granted scope. The framework paginates the returned array
and stamps the same cache hints it applies to the registered tools, so the block returns only the array.
Since that list can depend on the caller, it is never marked `cacheScope: "public"`:
where the `cache_scope` of the server would make it so, the result says `"private"` (see [List Result Caching](/server/pagination/#list-result-caching)).
A block that declares `server_context:` receives it:

```ruby
server.tools_list_handler do |params, server_context:|
  server_context.auth_info&.scope?("admin") ? all_tools : public_tools
end
```

The returned collection is both what `tools/list` advertises and what `tools/call` resolves against: a tool the block leaves out
is refused as not found, and a tool it returns is callable whether or not it is registered on the server.
The block is invoked once per `tools/list` page and once per `tools/call`, with that request's params, so it should be cheap
and must return a stable ordering across the pages of one query; the cursor is a positional offset into the returned collection.
When no handler is set, the registered tools are used unchanged.

The [custom header](#custom-headers-from-tool-parameters) check uses the tool that same invocation resolved:
a `tools/call` is checked against the schema the block returns for its tool, and a tool the block leaves out is not found,
whatever headers the request carries.

Icons for tools are documented on the [Icons](/server/icons/) page.

## Tool argument keys

Tool arguments are delivered as a `Hash` whose keys are Ruby symbols at every nesting level, including nested objects
and objects inside arrays. The transports parse incoming JSON with `JSON.parse(..., symbolize_names: true)`,
so by the time a tool runs, a wire payload such as `{"payload": {"subject": "greet"}}` arrives as `{ payload: { subject: "greet" } }`.

This means top-level values are bound through keyword arguments (`def call(message:, payload: nil, server_context:)`),
and nested objects must be read with symbol keys:

```ruby
class ExampleTool < MCP::Tool
  description "Echoes a nested argument"
  input_schema(
    properties: {
      message: { type: "string" },
      payload: {
        type: "object",
        properties: {
          subject: { type: "string" },
        }
      }
    },
    required: ["message"]
  )

  def self.call(message:, payload: nil, server_context:)
    subject = payload && payload[:subject] # symbol key, not payload["subject"]
    MCP::Tool::Response.new([{
      type: "text",
      text: "Message: #{message}; subject: #{subject}"
    }])
  end
end
```

Reading a nested value with a string key (`payload["subject"]`) returns `nil`. This is a Ruby-specific contract:
Top-level keyword arguments require symbol keys, and parsing JSON with `symbolize_names: true` symbolizes nested objects too.

Calling a tool directly in a test with `MyTool.call(payload: { "subject" => "greet" }, server_context: nil)` passes string keys
that a transport never delivers, so string-key access can pass tests yet fail against a real client.
Exercise a tool under the delivered shape by round-tripping the arguments through JSON the same way a transport does:

```ruby
delivered = JSON.parse(JSON.generate(arguments), symbolize_names: true)
MyTool.call(**delivered, server_context: nil)
```

## Limits on Tool Arguments

The `arguments` of one `tools/call` may contain up to 25,000 elements: array elements and object members, combined and at every depth.
A call over the limit is answered with a tool execution error that names it, and the tool does not run.
Validating arguments takes memory for every element that the schema describes, on the order of a kilobyte each,
and that again for each alternative of an `anyOf` or `oneOf` that is tried, so a schema with many alternatives needs a lower limit.
Set the limit just above the largest arguments your tools need, or to `nil` for no limit:

```ruby
configuration = MCP::Configuration.new(max_tool_call_argument_elements: 10_000)
server = MCP::Server.new(name: "example_server", tools: [MyTool], configuration: configuration)
```

The size of the whole request is limited separately; see [Request Size Limits](/server/transports/#request-size-limits).

When arguments do not match the input schema, the answer names the missing required arguments,
or describes at most ten errors, each cut at 1,000 characters, and says so when further ones were omitted.

A string is not decoded for `contentEncoding`, `contentMediaType` or `contentSchema`, which JSON Schema 2020-12 defines as annotations,
so what the string holds is neither validated nor counted.

On Ruby 3.2 and later, one match of a `pattern`, a `patternProperties` key or a `propertyNames` pattern may take one second,
and arguments with a value that takes longer are refused. To change the limit, set `Regexp.timeout` before the tools are defined.
Ruby 3.1 and earlier have no such limit, so an expression with nested quantifiers, such as `^(a+)+$`, can take very long there.

The structured content that a tool returns is not counted, also when the tool builds it from what the client sent,
and `validate_tool_call_results`, when it is enabled, validates all of what a successful call returns.

## Tool Annotations

Tools can include annotations that provide additional metadata about their behavior. The following annotations are supported:

- `destructive_hint`: Indicates if the tool performs destructive operations. Defaults to true
- `idempotent_hint`: Indicates if the tool's operations are idempotent. Defaults to false
- `open_world_hint`: Indicates if the tool operates in an open world context. Defaults to true
- `read_only_hint`: Indicates if the tool only reads data (doesn't modify state). Defaults to false
- `title`: A human-readable title for the tool

Annotations can be set either through the class definition using the `annotations` class method or when defining a tool using the `define` method.

{: .note }
> This **Tool Annotations** feature is supported starting from `protocol_version: '2025-03-26'`.

## Custom Headers from Tool Parameters

On the [modern lifecycle](/server/discover/#the-stateless-modern-lifecycle) (MCP 2026-07-28, SEP-2243), a tool can designate parameters
whose values the client mirrors into `Mcp-Param-{Name}` request headers, so intermediaries can route or apply policy on them
without parsing bodies. Declare the header name with an `x-mcp-header` annotation on the parameter's property:

```ruby
class RegionalTool < MCP::Tool
  description "Runs in the region the request names"
  input_schema(
    properties: {
      region: { type: "string", "x-mcp-header": "Region" },
    },
    required: ["region"]
  )

  class << self
    def call(region:, server_context:)
      MCP::Tool::Response.new([{ type: "text", text: "Running in #{region}" }])
    end
  end
end
```

The annotation must be a non-empty HTTP token, unique among the tool's annotations regardless of case,
and sit on a `string`, `integer`, or `boolean` property reachable from the schema root through `properties` keys only
(a `number` property is accepted as well, for compatibility with the conformance referee's fixtures, although the specification does not permit it).
Prefer `-` to `_` inside the name: proxies such as nginx drop header fields whose names hold an underscore by default,
and the request is then refused for its missing header.
Conforming clients drop a tool whose annotations break these rules and send no headers for it, and the transport validates nothing for such a tool.

`StreamableHTTPTransport` enforces the server side before the tool runs: on a `tools/call` of the modern lifecycle,
the `Mcp-Param-{Name}` header of each declared parameter must be present exactly when the body carries a value the client mirrors for it
(a string, a boolean, a finite float, or an integer within the safe JavaScript range; a value with no header rendering, such as an object, is left to argument validation)
and must agree with that value once a `=?base64?...?=` sentinel is decoded. A missing or disagreeing header,
a header whose argument is absent or `null` in the body, a header holding a byte outside the field-value set (visible ASCII, space, and tab)
without the sentinel, and a sentinel whose payload is not canonical Base64 or not UTF-8
are refused with HTTP 400 and JSON-RPC error `-32020` (`HeaderMismatch`) naming the header and, except in the two encoding refusals, the argument, never their values.
Integer and number parameters compare numerically when the header is a canonical decimal of at most 64 bytes, so a header of `42.0` agrees with a body value of `42`;
the comparison reads plain decimals only, so a number another SDK's client mirrors in exponent form is refused unless it repeats this SDK's own rendering byte for byte.
Headers for parameters without an annotation are ignored, and the handshake lifecycle (2025-11-25 and earlier) has no such headers.

## Tool Output Schemas

Tools can optionally define an `output_schema` to specify the expected structure of their results. This works similarly to how `input_schema` is defined and can be used in three ways.

### 1. Class definition with `output_schema`

Declare the schema with the `output_schema` class helper, alongside `input_schema`:

```ruby
class WeatherTool < MCP::Tool
  tool_name "get_weather"
  description "Get current weather for a location"

  input_schema(
    properties: {
      location: { type: "string" },
      units: { type: "string", enum: ["celsius", "fahrenheit"] }
    },
    required: ["location"]
  )

  output_schema(
    properties: {
      temperature: { type: "number" },
      condition: { type: "string" },
      humidity: { type: "integer" }
    },
    required: ["temperature", "condition", "humidity"]
  )

  def self.call(location:, units: "celsius", server_context:)
    # Call weather API and structure the response
    api_response = WeatherAPI.fetch(location, units)
    weather_data = {
      temperature: api_response.temp,
      condition: api_response.description,
      humidity: api_response.humidity_percent
    }

    output_schema.validate_result(weather_data)

    MCP::Tool::Response.new([{
      type: "text",
      text: weather_data.to_json
    }])
  end
end
```

### 2. Using `Tool.define` with `output_schema`

Pass the schema as the `output_schema:` keyword argument:

```ruby
tool = MCP::Tool.define(
  name: "calculate_stats",
  description: "Calculate statistics for a dataset",
  input_schema: {
    properties: {
      numbers: { type: "array", items: { type: "number" } }
    },
    required: ["numbers"]
  },
  output_schema: {
    properties: {
      mean: { type: "number" },
      median: { type: "number" },
      count: { type: "integer" }
    },
    required: ["mean", "median", "count"]
  }
) do |numbers:, server_context:|
  # Calculate statistics and validate against schema
  MCP::Tool::Response.new([{ type: "text", text: "Statistics calculated" }])
end
```

### 3. Using `OutputSchema` objects

Construct an `MCP::Tool::OutputSchema` object explicitly:

```ruby
class DataTool < MCP::Tool
  output_schema MCP::Tool::OutputSchema.new(
    properties: {
      success: { type: "boolean" },
      data: { type: "object" }
    },
    required: ["success"]
  )
end
```

Output schema may also describe an array of objects:

```ruby
class WeatherTool < MCP::Tool
  output_schema(
    type: "array",
    items: {
      properties: {
        temperature: { type: "number" },
        condition: { type: "string" },
        humidity: { type: "integer" }
      },
      required: ["temperature", "condition", "humidity"]
    }
  )
end
```

Please note: in this case, you must provide `type: "array"`. The default type for output schemas is `object`,
applied only when the schema declares none of these root keywords:
`type`, `$ref`, `$dynamicRef`, `oneOf`, `anyOf`, `allOf`, `not`, `if`, `const`, `enum`.

Per SEP-2106, an output schema may be any valid JSON Schema 2020-12 document, including a primitive root
(`{ type: "string" }`) or a root-level composition:

```ruby
class FlexibleTool < MCP::Tool
  output_schema(
    oneOf: [
      { type: "string" },
      { type: "array", items: { type: "number" } }
    ]
  )
end
```

Input schemas keep `type: "object"` at the root but accept the full 2020-12 vocabulary below it
(`$defs`/`$ref`, `oneOf`/`anyOf`/`allOf`/`not`, `if`/`then`/`else`). Two resource bounds apply to
all tool schemas: only same-document `$ref` and `$dynamicRef` values (starting with `#`) are accepted, and documents are
capped at `MCP::Tool::Schema::MAX_SCHEMA_DEPTH` nesting levels and `MCP::Tool::Schema::MAX_SUBSCHEMA_COUNT` subschema objects;
violations raise `ArgumentError` at construction time.

Regular expressions in `pattern`, `patternProperties` and `propertyNames` are matched with their ECMA-262 meaning
where it differs from Ruby's, as JSON Schema 2020-12 specifies: `^` and `$` match only at the start and end of the value,
`.` does not match line terminators, `\s` and `\S` use the ECMA-262 whitespace set, which includes Unicode spaces,
and `\b` and `\B` consider only ASCII word characters.
A few constructs keep Ruby's meaning: a `$` inside a lookbehind, unless the lookbehind holds only that `$`
and is neither quantified nor nested in another lookbehind; `\xHH` escapes above `\x7F`;
backreferences to groups that have not matched; and syntax that ECMA-262 refuses with the `u` flag but the schema check accepts,
such as `[a[b]c]` or `a{,3}`.

MCP spec for the [Output Schema](https://modelcontextprotocol.io/specification/latest/server/tools#output-schema) specifies that:

- **Server Validation**: Servers MUST provide structured results that conform to the output schema
- **Client Validation**: Clients SHOULD validate structured results against the output schema
- **Better Integration**: Enables strict schema validation, type information, and improved developer experience
- **Backward Compatibility**: Tools returning structured content SHOULD also include serialized JSON in a TextContent block

The output schema follows standard JSON Schema format and helps ensure consistent data exchange between MCP servers and clients.

By default, server-side validation of tool results against `output_schema` is disabled for backwards compatibility.
To validate successful tool responses, enable `validate_tool_call_results` on the server [configuration](/server/configuration/):

```ruby
configuration = MCP::Configuration.new(validate_tool_call_results: true)
server = MCP::Server.new(
  name: "example_server",
  tools: [WeatherTool],
  configuration: configuration
)
```

When enabled, successful tool responses for tools with an `output_schema` must include `structured_content` that conforms to the schema.
Error responses are not validated against the output schema.

## Tool Responses with Structured Content

Tools can return structured data alongside text content using the `structured_content` parameter.

The structured content will be included in the JSON-RPC response as the `structuredContent` field.

Per SEP-2106, `structured_content` may be any JSON value, not only an object. When a tool returns a non-object value (e.g. an array)
without providing any content blocks, the server automatically mirrors it into `content` as serialized JSON text so older clients
that only read `content` still receive the data.

With protocol version 2026-07-28, pass `structured_content: nil` to return an explicit JSON `null`. Omit the keyword to leave the field out. On earlier protocol versions, the server omits a `nil` structured result.

```ruby
class WeatherTool < MCP::Tool
  description "Get current weather and return structured data"

  def self.call(location:, units: "celsius", server_context:)
    # Call weather API and structure the response
    api_response = WeatherAPI.fetch(location, units)
    weather_data = {
      temperature: api_response.temp,
      condition: api_response.description,
      humidity: api_response.humidity_percent
    }

    output_schema.validate_result(weather_data)

    MCP::Tool::Response.new(
      [{
        type: "text",
        text: weather_data.to_json
      }],
      structured_content: weather_data
    )
  end
end
```

## Tool Responses with Errors

Tools can return error information alongside text content using the `error` parameter.

The error will be included in the JSON-RPC response as the `isError` field.

```ruby
class WeatherTool < MCP::Tool
  description "Get current weather and return structured data"

  def self.call(server_context:)
    # Do something here
    content = {}

    MCP::Tool::Response.new(
      [{
        type: "text",
        text: content.to_json
      }],
      structured_content: content,
      error: true
    )
  end
end
```

## Tool Responses with Image, Audio, Resource Links, and Embedded Resources

Tool responses are not limited to text. The `MCP::Content` module provides `Image`, `Audio`, `ResourceLink`, and `EmbeddedResource`
content types, which serialize to the `image`, `audio`, `resource_link`, and `resource` content blocks defined by the MCP spec.
`MCP::Tool::Response` takes these objects as they are, or the hashes their `to_h` returns.
Image and audio data is passed as a base64-encoded string together with its MIME type:

```ruby
class ChartTool < MCP::Tool
  description "Render a chart as a PNG image"

  def self.call(server_context:)
    MCP::Tool::Response.new([
      MCP::Content::Text.new("Here is the rendered chart:").to_h,
      MCP::Content::Image.new(Base64.strict_encode64(render_chart_png), "image/png").to_h,
    ])
  end
end

class SpeechTool < MCP::Tool
  description "Synthesize speech audio"

  def self.call(server_context:)
    MCP::Tool::Response.new([
      MCP::Content::Audio.new(Base64.strict_encode64(synthesize_wav), "audio/wav").to_h,
    ])
  end
end
```

A resource link wraps an `MCP::Resource`, allowing a tool to point the client at a resource to read or subscribe to instead of returning
its contents:

```ruby
class EntryPointTool < MCP::Tool
  description "Locate the application entry point"

  def self.call(server_context:)
    resource = MCP::Resource.new(
      uri: "file:///project/src/main.rs",
      name: "main.rs",
      description: "Primary application entry point",
      mime_type: "text/x-rust",
    )

    MCP::Tool::Response.new([MCP::Content::ResourceLink.new(resource).to_h])
  end
end
```

The linked resource does not have to be one the server returns from `resources/list`. Returning a link does not make the resource
readable: a `resources/read` of its URI goes through the read handler like any other request, so the handler is where the read is
authorized. See the [resources page](/server/resources/) for serving reads.

An [embedded resource](/server/resources/) wraps `MCP::Resource::TextContents` or `MCP::Resource::BlobContents`, allowing a tool to return resource contents inline:

```ruby
class ReportTool < MCP::Tool
  description "Return a report as an embedded resource"

  def self.call(server_context:)
    contents = MCP::Resource::TextContents.new(
      uri: "report://monthly",
      mime_type: "application/json",
      text: { total: 42 }.to_json,
    )

    MCP::Tool::Response.new([MCP::Content::EmbeddedResource.new(contents).to_h])
  end
end
```
