# Example Own Agent

A minimal ACP agent that ships inside the plugin. `bin/agent` is plain Node.js (CommonJS, so it runs on any Node version) with no dependencies: it speaks
newline-delimited JSON-RPC 2.0 over stdio by hand, handling `initialize`, `session/new`, `session/prompt` (streamed
`agent_message_chunk` updates, then `stopReason: "end_turn"`) and `session/cancel`. The comments in the file cover the
agent-to-client requests `fs/read_text_file`, `fs/write_text_file` and `session/request_permission`.

Alloy never installs or builds a plugin, so everything the agent needs must be in the folder you commit to the git tag.

A real agent can use the official SDK, `@agentclientprotocol/sdk` on npm. Bundle it with your code into one file
(for example `esbuild src/agent.ts --bundle --platform=node --format=cjs --outfile=bin/agent`, with a
`#!/usr/bin/env node` banner), commit that file and keep it executable (`chmod +x bin/agent`). Then the plugin needs no
install step.

Try it without Alloy:

    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}' | bin/agent
