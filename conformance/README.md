# MCP Conformance Tests

Validates the Ruby SDK's conformance to the MCP specification using [`@modelcontextprotocol/conformance`](https://github.com/modelcontextprotocol/conformance).

## Prerequisites

- Node.js (for `npx`)
- `bundle install` completed

## Running the Tests

### Run all scenarios

```bash
bundle exec rake conformance:test
```

Runs both server and client conformance tests in sequence. Server conformance starts the conformance server and tests it.
Client conformance spawns test servers for each scenario and invokes `conformance/client.rb` against them.
By default both legs select every scenario the referee ships (`--suite all`), the extension-tagged ones included,
so the Skills server and client implementations are checked; `SCENARIO` and `REQUIREMENTS` below replace that selection.
Scenarios listed in `expected_failures.yml`, which cover the areas the SDK does not implement,
are allowed to fail without affecting the exit code; the referee flags an entry as stale once its scenario passes.

### Environment variables

| Variable       | Description                                                                  | Default |
|----------------|------------------------------------------------------------------------------|---------|
| `PORT`         | Server port (server conformance only)                                        | `9292`  |
| `SCENARIO`     | Run a single scenario by name                                                | (all)   |
| `SPEC_VERSION` | Filter scenarios by spec version                                             | (all)   |
| `REQUIREMENTS` | Run a spec revision's frozen requirement set at that revision's wire version | (off)   |
| `VERBOSE`      | Show raw JSON output when set                                                | (off)   |

`REQUIREMENTS` runs exactly the scenarios a spec revision required when it shipped, which is
what SEP-1730 tier scoring measures. It cannot be combined with `SCENARIO` or `SPEC_VERSION`:
a requirement set already fixes which scenarios run.

```bash
# Run a single server scenario
bundle exec rake conformance:test SCENARIO=ping

# Run the frozen 2026-07-28 requirement set
bundle exec rake conformance:test REQUIREMENTS=2026-07-28

# Use a different port with verbose output
bundle exec rake conformance:test PORT=3000 VERBOSE=1

# Start the server on a specific port
bundle exec rake conformance:server PORT=3000
```

### Start the server and test separately

```bash
# Terminal 1: start the server
bundle exec rake conformance:server

# Terminal 2: run all scenarios
npx @modelcontextprotocol/conformance@alpha server --url http://localhost:9292/mcp --suite all

# Terminal 2: run a single scenario
npx @modelcontextprotocol/conformance@alpha server --url http://localhost:9292/mcp --scenario ping
```

Keeps the server alive between test runs, which avoids the startup overhead when iterating
on a single scenario. Stop the server with Ctrl+C when done.

### List available scenarios

```bash
bundle exec rake conformance:list
```

Prints all scenario names that can be passed to `SCENARIO`.

### Server Card (SEP-2127)

The Server Card CI job uses the referee from
[conformance PR #605](https://github.com/modelcontextprotocol/conformance/pull/605)
at commit `057e2a560ca3a0086e458983bef9be5f013a3d04` until the scenario ships.
Check out that revision of the conformance repository, run `npm ci` there, then
run this from the Ruby SDK:

```bash
CONFORMANCE_CLI=/path/to/conformance/dist/index.js bundle exec rake conformance:server_card
```

The task requires all 17 Server Card checks to pass; warnings and skips do not count.

## SDK Tier Report

The [MCP SDK Tier system](https://modelcontextprotocol.io/community/sdk-tiers) requires SDK
maintainers to self-assess and report results to the SDK Working Group via
[modelcontextprotocol/modelcontextprotocol issues](https://github.com/modelcontextprotocol/modelcontextprotocol/issues).

To generate a full tier assessment report, use the `/mcp-sdk-tier-audit` slash command from
the [modelcontextprotocol/conformance](https://github.com/modelcontextprotocol/conformance)
repository with the conformance server running:

```bash
# Terminal 1 (this repository): start the conformance server
bundle exec rake conformance:server

# Terminal 2 (conformance repository): run the tier audit skill as a slash command in Claude Code
/mcp-sdk-tier-audit /path/to/modelcontextprotocol/ruby-sdk http://localhost:9292/mcp
```

The skill evaluates conformance pass rate, issue label taxonomy, triage metrics, documentation
coverage, and policy compliance, then produces a markdown report suitable for tier advancement
submissions.

## File Structure

```
conformance/
  server.rb              # Conformance server (Rack + Puma, default port 9292)
  server_runner.rb       # Starts the server, runs npx conformance server, exits with result code
  client.rb              # Conformance client (invoked by npx conformance client)
  client_runner.rb       # Runs npx conformance client, exits with result code
  expected_failures.yml  # Baseline of known-failing scenarios (server and client)
  README.md              # This file
```

## Known Limitations

Known-failing scenarios are registered in `conformance/expected_failures.yml`. They are allowed to
fail without affecting the exit code and are tracked to catch regressions.
These are shown in the output of `bundle exec rake conformance:test`.
