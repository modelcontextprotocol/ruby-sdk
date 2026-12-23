---
layout: default
title: Server Cards
nav_order: 4
---

# Server Cards

Server Cards (SEP-2127) is a Beta extension: a server publishes a static, public JSON document that tells a client
what it is and where to connect, before any MCP connection exists.
A card carries the identity of the server and, for each HTTP endpoint, the transport, the URL,
the headers and variables a client has to supply, and the protocol versions served.
`MCP::ServerCard` builds the document and `MCP::ServerCard::Middleware` serves it:

```ruby
server = MCP::Server.new(
  name: "weather_server",
  version: "1.0.2",
  description: "Weather forecasts and alerts",
)
transport = MCP::Server::Transports::StreamableHTTPTransport.new(server)

card = MCP::ServerCard.from_server(
  server,
  name: "com.example/weather",
  url: "https://mcp.example.com/mcp",
)

use MCP::ServerCard::Middleware, card, path: "/mcp/server-card"
map("/mcp") { run(transport) }
```

A client that requests `https://mcp.example.com/mcp/server-card` receives `card.to_json`, with the keys in the camelCase of the schema:

```json
{
  "$schema": "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json",
  "name": "com.example/weather",
  "version": "1.0.2",
  "description": "Weather forecasts and alerts",
  "remotes": [
    {
      "type": "streamable-http",
      "url": "https://mcp.example.com/mcp",
      "supportedProtocolVersions": ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    }
  ]
}
```

A card lists no tools, resources, prompts, or capabilities, and it is not negotiated under `capabilities.extensions`:
what a server offers to a given client is still learned on the connection.

{: .important }
> A card is public and MUST NOT include credentials, private endpoints, or anything specific to a user or a session.
> What it says about the connection is advisory: it is read before the connection exists,
> so clients MUST NOT treat it as authoritative for a security decision that the live connection can answer.

## Building a Card

`MCP::ServerCard.from_server` reads `version`, `title`, `description`, `website_url`, and `icons` from the server
at the time of the call, so the card starts out agreeing with the `serverInfo` a client sees once connected. It takes:

| Keyword | Meaning |
|---|---|
| `url:` | The public URL of the Streamable HTTP endpoint. |
| `name:` | The name of the card in reverse-DNS form with exactly one slash, such as `"com.example/weather"`. Defaults to the `name` of the server, since the specification asks that the two do not contradict each other; pass it for a server whose name is not in that form. |
| `description:` | Replaces the description of the server. A card requires one, of at most 100 characters. |
| `supported_protocol_versions:` | The protocol versions the endpoint serves. Defaults to those `StreamableHTTPTransport` serves. |
| `headers:`, `variables:` | What a client has to supply to connect, described below. |
| `extensions_info:` | What an extension publishes ahead of a connection, keyed by its identifier. An entry does not say that the server supports the extension. |
| `repository:` | `url:` and `source:` (such as `"github"`) of the source code, optionally `subfolder:` and `id:`. |
| `meta:` | The `_meta` of the card, for namespaced vendor data. |

`MCP::ServerCard.new` builds a card from scratch, with `remotes:` as a list of `MCP::ServerCard::Remote` objects or Hashes,
for a server with several endpoints or one that is not an `MCP::Server`:

```ruby
card = MCP::ServerCard.new(
  name: "com.example/weather",
  version: "1.0.2",
  description: "Weather forecasts and alerts",
  remotes: [
    {
      type: "streamable-http",
      url: "https://{tenant}.example.com/mcp",
      variables: { tenant: { description: "Tenant subdomain.", is_required: true } },
      headers: [
        {
          name: "Authorization",
          is_required: true,
          is_secret: true,
          value: "Bearer {token}",
          variables: { token: { description: "API token.", is_required: true, is_secret: true } },
        },
      ],
      supported_protocol_versions: ["2025-11-25", "2026-07-28"],
    },
  ],
)
```

A remote takes `url:`, `type:` (`"streamable-http"`, the default, or `"sse"`), `headers:`, `variables:`,
`supported_protocol_versions:`, and `extensions_info:`.

### Headers and Variables

`variables:` describes what a client substitutes for each `{name}` in the `url`, as a Hash keyed by that name.
`headers:` lists the headers a client sends, each with a `name` that is an HTTP field name; a header whose `value` references `{name}`
describes those in its own `variables:`. Both are inputs, Hashes with these keys, all optional,
in snake_case or in the camelCase of the schema:

| Key | Meaning |
|---|---|
| `description` | What the input is for, shown to the user. |
| `is_required` | Whether the connection fails without it. |
| `is_secret` | Whether it is a secret such as a token, which a client handles accordingly. |
| `format` | `"string"`, `"number"`, `"boolean"`, or `"filepath"`. |
| `default` | The value used when the user gives none. |
| `placeholder` | An example of the expected form, shown while the user configures the connection. |
| `value` | A value the user does not configure. It may reference `{name}`. |
| `choices` | The values the user selects from, as an Array of Strings. |

Everything written here is published in the card. A `default`, a `value`, or `choices` is never the place for a credential:
describe the secret as an input the user supplies, and reference it as `{name}`.

Values are checked against the Server Card schema as the card is built, and `ArgumentError` is raised for
a name without a slash, a version range such as `"^1.2.3"`, a description over 100 characters, an unknown input key,
and the like. Icons are checked as `MCP::Icon` checks them, and `meta:` is not looked into.
Some checks are narrower than the schema on purpose: among them, `website_url` and the `url` of `repository:`
have to be `http` or `https` URLs, and a key given in both its snake_case and its camelCase spelling is refused.
Since a card is public, these slips that would publish a credential are refused as well:

- A remote `url`, a `website_url`, or a repository `url` that spells out userinfo, such as `https://user:password@mcp.example.com/mcp`.
- An input marked `is_secret` that carries a `default`, `choices`, or a `value` that references no `{variable}`.
- An `Authorization`, `Proxy-Authorization`, or `Cookie` header that does any of these, whether or not it is marked `is_secret`.
- A variable that fills such a header, or the userinfo of a remote `url`, and carries a `default`, `choices`, or a `value`,
  whether it is declared on the header or on the remote.

These checks catch slips only. A credential in the path or the query of a `url`, in a `description` or a `placeholder`,
or in a header or a variable that is not marked `is_secret` and fills none of the above, is published as written.

## Serving a Card

MCP reserves `<streamable-http-url>/server-card` as the recommended location of a card,
so for a transport mounted at `/mcp` the path is `/mcp/server-card`.
`MCP::ServerCard::Middleware` answers `GET`, `HEAD`, and the CORS preflight at that path, answers any other method there
with `405 Method Not Allowed`, and passes a request for any other path down the stack.
Use it above the mount, and above any bearer enforcement, since a card is what a client reads before it connects.
`path:` is compared with the path the middleware sees, so inside a `map` block it is relative to that mount.

The response has the `application/mcp-server-card+json` media type, `Access-Control-Allow-Origin: *`,
`Cache-Control: public, max-age=3600` (set `max_age:` to change it), and an `ETag` derived from the document.
A request whose `If-None-Match` names that `ETag` is answered `304 Not Modified`.

Give a block in place of the card to build it on every `GET` and `HEAD` for it, for a server whose version or description is assigned after it is built:

```ruby
use(MCP::ServerCard::Middleware, path: "/mcp/server-card") do
  MCP::ServerCard.from_server(server, name: "com.example/weather", url: "https://mcp.example.com/mcp")
end
```

In Rails, with the transport [mounted in the routes](/server/transports/#rails-mount), add the middleware to the stack.
It sees the whole path there (without the prefix of an application served under a sub-URI),
so `path:` is the mount point followed by `/server-card`:

```ruby
# config/initializers/mcp_server_card.rb
Rails.application.config.middleware.use(MCP::ServerCard::Middleware, card, path: "/mcp/server-card")
```

{: .note }
> A hosted card MUST be served over HTTPS in production, and the specification asks servers to rate-limit the endpoint.
> Both are left to the web server or the proxy in front of the application.

## Discovery

A client does not guess the location of a card. It learns it from an [AI Catalog](https://github.com/Agent-Card/ai-catalog),
a document a domain publishes, by convention at `/.well-known/ai-catalog.json`, with one entry per card:

```json
{
  "specVersion": "1.0",
  "entries": [
    {
      "identifier": "urn:air:example.com:mcp:weather",
      "type": "application/mcp-server-card+json",
      "url": "https://mcp.example.com/mcp/server-card"
    }
  ]
}
```

The SDK does not build or serve the catalog, and it does not yet fetch cards on the client side.

See the [Server Cards extension](https://github.com/modelcontextprotocol/ext-server-card) and
[SEP-2127](https://modelcontextprotocol.io/seps/2127-mcp-server-cards).
