---
layout: default
title: MCP Apps
nav_order: 3
---

# MCP Apps

MCP Apps (SEP-1865) is a Final extension (negotiated via [Capability Extensions](/extensions/capability-extensions/)) that lets a server ship interactive
HTML user interfaces which the host renders for tool results. On the server side the extension is a thin convention,
and `MCP::Apps` provides the vocabulary and helpers:

```ruby
capabilities = MCP::Server::Capabilities.new
capabilities.support_tools
capabilities.support_resources
capabilities.support_extensions(MCP::Apps.capability) # { "io.modelcontextprotocol/ui" => { mimeTypes: [...] } }

server = MCP::Server.new(
  name: "weather_server",
  capabilities: capabilities,
  # A UI template is a resource with a `ui://` URI and the `text/html;profile=mcp-app` MIME type.
  resources: [
    MCP::Apps.html_resource(
      uri: "ui://weather-server/dashboard",
      name: "weather_dashboard",
      html: File.read("dashboard.html"),
    ),
  ],
)

# Link the tool to its template via `_meta.ui.resourceUri` (pass `legacy: true` to also
# emit the older flat `"ui/resourceUri"` alias for hosts that predate the Final spec).
server.define_tool(
  name: "get_weather",
  meta: MCP::Apps.tool_meta(resource_uri: "ui://weather-server/dashboard"),
) do |server_context:|
  # The extension is optional: always return a meaningful text result, and use
  # `MCP::Apps.client_supports?` when UI-capable clients should get richer structured content.
  MCP::Apps.client_supports?(server_context.client_capabilities) # => true when the host declared the extension
  MCP::Tool::Response.new([{ type: "text", text: "Sunny, 22 degrees Celsius" }])
end
```

`MCP::Apps.tool_meta` also accepts `visibility:` (an array of `"model"` / `"app"`) to restrict who sees the tool,
and merges non-destructively into caller-supplied `meta:`.

Everything else the extension defines (the sandboxed iframe, the `ui/*` `postMessage` bridge, consent for UI-initiated actions)
is the HOST's responsibility; a server only ever receives ordinary `resources/read` and `tools/call` requests.

## Serving UI Templates

`MCP::Apps.html_resource` builds a [class-based resource](/server/resources/), so the server lists the template and
answers `resources/read` for it without a `resources_read_handler`. The document is given as `html:`, or as a block
that is evaluated on every read. A block may declare [`server_context:`](/server/server-context/).

```ruby
dashboard = MCP::Apps.html_resource(
  uri: "ui://weather-server/dashboard",
  name: "weather_dashboard",
  title: "Weather Dashboard",
  description: "Interactive weather dashboard",
) do
  File.read("dashboard.html")
end
```

{: .important }
> A template given as `html:`, or by a block that does not take `server_context:`, is treated as the same document
> for every caller: on a server configured with `cache_scope: "public"`, its `resources/read` result is marked for shared caches.
> A block that depends on the caller in any other way (`Current` attributes, a thread-local, a closure over request state)
> has to take `server_context:`, which keeps its result `"private"`. See [List Result Caching](/server/pagination/#list-result-caching).

A host fetches the template with `resources/read` and renders it in a sandboxed iframe, so the content must be
a complete HTML5 document.

`MCP::Apps.ui_resource` remains available for a template that is only listed, with a `resources_read_handler`
serving its content. `MCP::Apps.html_contents` builds the content item for such a handler:

```ruby
server.resources_read_handler do |params|
  [MCP::Apps.html_contents(uri: params[:uri], html: render_template(params[:uri]))]
end
```

{: .note }
> A `resources_read_handler` replaces the default `resources/read` routing, including the routing to
> resources built with `MCP::Apps.html_resource`. Use one or the other for a server's UI templates.

## Security and Rendering Metadata

A host sandboxes every UI with a restrictive Content Security Policy: no network requests and no external scripts,
styles, images, or frames. A template declares what it needs under `_meta.ui`, and the host builds the policy from
that declaration. `MCP::Apps.html_resource` takes these as keywords:

```ruby
MCP::Apps.html_resource(
  uri: "ui://weather-server/dashboard",
  name: "weather_dashboard",
  html: File.read("dashboard.html"),
  csp: {
    connect_domains: ["https://api.example.com"],  # fetch, XHR, WebSocket (`connect-src`)
    resource_domains: ["https://cdn.example.com"], # scripts, styles, images, fonts, media
    frame_domains: ["https://player.example.com"], # nested iframes (`frame-src`)
    base_uri_domains: ["https://cdn.example.com"], # `base-uri`
  },
  permissions: [:camera, :microphone, :geolocation, :clipboard_write],
  domain: "a904794854a047f6.sandbox.example.com",
  prefers_border: true,
)
```

| Keyword | `_meta.ui` member | Meaning |
|---|---|---|
| `csp:` | `csp` | Origins the UI may reach. An omitted or empty list keeps the restrictive default. |
| `permissions:` | `permissions` | Browser capabilities the UI requests. A host MAY grant them, so the UI should feature-detect. |
| `domain:` | `domain` | A dedicated sandbox origin, for OAuth callbacks or CORS allowlists. Each host defines its format. |
| `prefers_border:` | `prefersBorder` | Whether the host should draw a border and background around the UI. |

The metadata is written to the `resources/list` entry, where a host can review it at connection time, and to
the `resources/read` content item. The 2026-01-26 specification does not say which of the two a host reads
when it finds both; its [draft](https://github.com/modelcontextprotocol/ext-apps/blob/main/specification/draft/apps.mdx),
as of December 2026, gives the content item precedence. `MCP::Apps.html_resource` writes the same metadata to both,
so the answer is the same either way.

`MCP::Apps.resource_meta` takes the same keywords and returns the `_meta` Hash, for `MCP::Apps.ui_resource(meta:)`
and `MCP::Apps.html_contents(meta:)`. `csp:` also accepts the camelCase member names of the specification, and `permissions:`
its Hash form (`{ camera: {} }`). An unknown `csp` key or permission raises `ArgumentError`.

A host joins the declared origins into its policy, so each `csp` entry has to be exactly one origin:
a scheme (`http`, `https`, `ws` or `wss`), a host that may start with `*.`, and an optional port, with no path after it.
It is written in ASCII, an internationalized name in its `xn--` form.
Any other value raises `ArgumentError`, including `"*"`, a CSP keyword such as `'self'`, and a value holding a space or a `;`.
This is stricter than the specification requires of a server: a template that needs a value these keywords refuse
writes its `_meta.ui` itself and passes it as `meta:`, without any of the four keywords, which would replace it.

The format of `domain:` is defined by each host, so follow the documentation of the host.
The helper only requires a non-empty ASCII String without spaces or control characters.

{: .important }
> A host MUST NOT allow an origin the template did not declare. A UI that loads a script from a CDN or calls an API
> without the matching `csp` entry is blocked by a conforming host.

See the [MCP Apps specification](https://github.com/modelcontextprotocol/ext-apps/blob/main/specification/2026-01-26/apps.mdx).
