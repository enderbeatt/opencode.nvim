# Context breakdown (OpenCode V2)

Requires the separate `opencode-context-breakdown` server plugin. Enable the
Neovim integration with:

```lua
require('opencode').setup({
  context_breakdown = { enabled = true },
})
```

Build/install the server plugin and add its directory/package to `plugins` in
OpenCode's configuration. It must export the `context-breakdown` RPC contract
version 1. Without that plugin, the inspector reports unavailable; ordinary chat
is unaffected. V1 does not support this feature.

Run `:Opencode context_breakdown` (or
`require('opencode.api').context_breakdown()`). No default global keymap is added.

## Inspector

- Select a parent/descendant session with `Enter`. Each session has independent
  input totals; child internals are not added to parent context-window usage.
- Expand categories and open captured source previews with `Enter`.
- `r`: refetch the latest snapshot; this never sends a prompt.
- `g`: jump to an already loaded source in the currently displayed session.
- `q` / `Esc`: close the current preview/inspector.

System prompts, instructions, skill catalogs, and tool definitions appear in the
inspector even when they have no visible chat block. Preview contents are from
the capture, not today's files/tool catalog. Preview requests crossed by snapshot
replacement are discarded. Hidden textual previews are persisted by the server
plugin: treat its local storage as sensitive session data.

## Counts

The snapshot is the latest **assembled agent-loop input**, not a live estimate of
the next request or a guarantee of the final provider payload. Later hooks and
provider/media transformations may change what gets sent. The header shows the
capture time, model, known-content estimate, and a freshness notice when the
session changed since capture.

Text uses OpenCode's `Math.max(0, Math.round(text.length / 4))` heuristic. All models
use the same estimate. Percentages are shares of the known-content subtotal,
not complete context-window occupancy. Images/encrypted state stay unknown.
The existing usage/cost counter remains separate and unchanged.

Inline annotations are virtual text, not model-visible/copied transcript text:

- `~N tok`: this block's estimated contribution to the captured input.
- `tokens unknown` / `~N tok + unknown`: included opaque content.
- `not in captured request`: a known source excluded from that input.
- No annotation: no captured contribution yet (including the latest answer),
  no capture, or no provable block/source association. Missing
  attribution never becomes a guessed zero.

The plugin does not reconstruct old inputs or add probes. Sessions without a
snapshot remain `not captured` until their next normal agent request.
