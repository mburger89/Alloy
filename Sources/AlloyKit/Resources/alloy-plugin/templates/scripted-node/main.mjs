#!/usr/bin/env node
// A scripted Alloy plugin with no dependencies. Alloy speaks Content-Length framed JSON-RPC 2.0 on stdin/stdout.
// stdout carries only frames; anything for the log goes to stderr. Files, if any, go under process.env.TMPDIR.

let buffer = Buffer.alloc(0)
let clicks = 0

function send(message) {
  const body = Buffer.from(JSON.stringify({ jsonrpc: '2.0', ...message }))
  process.stdout.write(`Content-Length: ${body.length}\r\n\r\n`)
  process.stdout.write(body)
}

const reply = (id, result) => send({ id, result })
const fail = (id, code, message) => send({ id, error: { code, message } })

function renderPanel() {
  send({
    method: 'panel/render',
    params: {
      panelId: 'main',
      tree: {
        type: 'vstack', key: 'root', children: [
          { type: 'text', key: 'title', text: `Clicked ${clicks} times` },
          { type: 'button', key: 'click', title: 'Click me' },
        ],
      },
    },
  })
}

function handle(message) {
  const { id, method, params } = message
  switch (method) {
    case 'initialize':
      return reply(id, { apiVersion: 1 })
    case 'commands/execute':
      send({ method: 'window/showMessage', params: { type: 'info', message: 'Hello from the plugin' } })
      return reply(id, {})
    case 'panel/opened':
      return renderPanel()
    case 'panel/event':
      if (params.key === 'click') { clicks += 1; renderPanel() }
      return
    case 'mcp/call':
      return reply(id, { text: String(params.arguments?.text ?? '') })
    default:
      // Notifications (initialized, workspace/opened, ...) need no answer; unknown requests do.
      if (id !== undefined) fail(id, -32601, `method not found: ${method}`)
  }
}

process.stdin.on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk])
  for (;;) {
    const end = buffer.indexOf('\r\n\r\n')
    if (end < 0) return
    const length = Number(/Content-Length: *(\d+)/i.exec(buffer.subarray(0, end).toString())?.[1])
    if (!Number.isFinite(length) || buffer.length < end + 4 + length) return
    const body = buffer.subarray(end + 4, end + 4 + length).toString()
    buffer = buffer.subarray(end + 4 + length)
    handle(JSON.parse(body))
  }
})

// Alloy closes stdin to stop the plugin.
process.stdin.on('end', () => process.exit(0))
