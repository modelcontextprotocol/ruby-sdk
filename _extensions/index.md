---
layout: default
title: Overview
nav_order: 1
permalink: /extensions/
---

# Extensions

Extensions add optional functionality on top of the core MCP protocol.
Support for an extension is negotiated per connection:
clients and servers declare the extensions they speak under the `extensions` member of their capabilities,
as described on [Capability Extensions](/extensions/capability-extensions/).

The extensions this SDK ships support for:

- [MCP Apps](/extensions/mcp-apps/) (SEP-1865) - interactive HTML user interfaces rendered by the host for tool results
- [Server Cards](/extensions/server-cards/) (SEP-2127) - a public document that tells a client where to connect, served before any connection
- [Skills](/extensions/skills/) (SEP-2640) - Agent Skills served over MCP resources, with digest-verified reads on the client
- [Tasks](/extensions/tasks/) (SEP-2663) - long-running tool calls answered with a task that the client polls
- [Events](/extensions/events/) (SEP-3415) - subscriptions to upstream events, served by polling (experimental)
