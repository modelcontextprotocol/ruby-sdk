---
layout: default
title: Server Cards
parent: Extensions
nav_order: 5
permalink: /extensions/server-cards/
---

# Server Cards

[Server Cards (SEP-2127)](https://github.com/modelcontextprotocol/ext-server-card)
describe how to connect to a remote MCP server. They do not list tools, prompts,
or resources, and do not describe stdio servers.

The `MCP::Experimental::ServerCard` API is opt-in and may change without notice.
{: .warning }

## Publishing

```ruby
require "mcp"

server_cards = MCP::Experimental::ServerCard
endpoint = "https://example.com/mcp"
name = "com.example/weather"
description = "Reports weather"
version = "1.2.3"

server = MCP::Server.new(name: name, description: description, version: version)
card = server_cards.build(
  name: name,
  description: description,
  version: version,
  remotes: [{ type: "streamable-http", url: endpoint }],
)
publisher = server_cards::Publisher.new(
  card: card,
  endpoint: endpoint,
  identifier: "urn:air:example.com:mcp:weather",
)
transport = MCP::Server::Transports::StreamableHTTPTransport.new(
  server, server_card: publisher, allowed_hosts: ["example.com"],
)

# In a Rack config.ru file:
map("/mcp") { run transport }
map("/.well-known/ai-catalog.json") { run transport }
```

The transport serves the public AI Catalog at `/.well-known/ai-catalog.json`
and the card at `/mcp/server-card`, separate from the MCP endpoint. If your router
only matches `/mcp` exactly, also route `/mcp/server-card` to the transport.
The discovery endpoints support browser CORS and conditional GETs using `ETag`
and `If-None-Match`. They do not require MCP credentials or a session.
Use HTTPS in production; `allow_insecure_localhost: true` allows loopback HTTP
for development only. Never put secrets in either document.

## Discovering

```ruby
discovery = MCP::Experimental::ServerCard::Discovery.new
cards = discovery.discover("https://example.com")
```

Discovery reads the well-known catalog and resolves hosted and inline card
entries. It does not open a live MCP connection or forward MCP credentials.
Only enable discovery for destinations your application's network policy permits:
catalogs and redirects can point to other HTTPS origins.

`fetch_card(url, server_url:)` keeps per-remote `extensionsInfo` only when the
card is fetched over HTTPS from the origin of `server_url` (the MCP server you
are connecting to) without a cross-origin redirect, and only for remotes on that
origin. Inline and cross-origin cards are advisory only.

`fetch_catalog(url)` and `fetch_card(url, server_url:)` return a result with `document`,
`url`, `etag`, and `cache_control`. Reuse a cached response while it is fresh.
When it is stale, pass its `etag` to the fetch method for the same URL. On a
`not_modified` result, keep the cached document. Validators are not forwarded
on redirects.

Per-remote `extensionsInfo` is discarded unless the hosted card was retrieved
from the remote's HTTPS origin without a cross-origin redirect. It is also
discarded for templated remote URLs whose origin has not been resolved. Card
contents are advisory: prefer the live connection if its claims differ, and
negotiate extension capabilities at runtime.
