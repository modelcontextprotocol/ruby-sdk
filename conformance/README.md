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
By default both legs run the referee's `--suite all`, the extension-tagged scenarios included,
so the Skills server and client implementations are checked. Without `--spec-version` the referee selects
only the scenarios of the latest spec release (2026-07-28), so the task then runs both legs again
at each older spec version listed in `Conformance::OLDER_SPEC_VERSIONS` (`conformance/referee.rb`),
which covers the scenarios that exist only for older lifecycles and checks the others at each of those versions.
The task stops at the first run that fails.
`SCENARIO`, `SPEC_VERSION` and `REQUIREMENTS` below replace that selection with a single run.
A `SCENARIO` alone runs at the latest spec release where the scenario applies there,
so reproducing a failure of an older run takes `SPEC_VERSION` as well.
Scenarios listed in `expected_failures.yml`, which cover the areas the SDK does not implement,
are allowed to fail without affecting the exit code; the referee flags an entry as stale once its scenario passes.

### Environment variables

| Variable       | Description                                                                  | Default |
|----------------|------------------------------------------------------------------------------|---------|
| `PORT`         | Server port (server conformance only)                                        | `9292`  |
| `SCENARIO`     | Run a single scenario by name                                                | (all)   |
| `SPEC_VERSION` | Run only the scenarios of one spec version (e.g. `2025-11-25`)               | (each)  |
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
npx @modelcontextprotocol/conformance@0.2.0 server --url http://localhost:9292/mcp --suite all

# Terminal 2: run a single scenario
npx @modelcontextprotocol/conformance@0.2.0 server --url http://localhost:9292/mcp --scenario ping
```

Keeps the server alive between test runs, which avoids the startup overhead when iterating
on a single scenario. Stop the server with Ctrl+C when done.
The version in these commands is the one `Conformance::REFEREE_PACKAGE` (`conformance/referee.rb`) gives the rake tasks.

### List available scenarios

```bash
bundle exec rake conformance:list
```

Prints all scenario names that can be passed to `SCENARIO`.

### Update the conformance suite

The version of the conformance package is `Conformance::REFEREE_PACKAGE` in `conformance/referee.rb`. When it changes:

- Check which spec release a suite run without `--spec-version` targets
  (`npx @modelcontextprotocol/conformance@<version> server --help`).
  A release that the default run no longer covers goes into `Conformance::OLDER_SPEC_VERSIONS`:
  the scenarios of a release that no run covers stop running, and nothing fails.
- Run `bundle exec rake conformance:test` and compare the scenarios each run lists with those of the version before.
- Read the release notes for checks that became stricter, and review `expected_failures.yml`.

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
  referee.rb             # Version of the conformance package and the spec versions a default run covers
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
