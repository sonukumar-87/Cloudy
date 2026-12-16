# Cloudy window tools

## Source and licenses

[OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive/tree/9c7f01324526db1e90101a2d7f0b9504829da1be) is an independent project. Cloudy uses its [MIT license](OpenSkydive-LICENSE) at that pinned revision. The shipped [notices](CloudyWindowNotices.txt) include the original copyright and dependency licenses.

* [lanes.js](lanes.js) adapts the [upstream scheduler](https://github.com/Mars-CRM-Agent/OpenSkydive/blob/9c7f01324526db1e90101a2d7f0b9504829da1be/src/lanes.js). Each app alias is an exclusive lane in a single SDK server. Cloudy limits each app to 16 outstanding requests, including the active one. A waiting request is removed on cancellation. An action already delivered to an app can still take effect. Only one request per app can reach its adapter at a time.
* [server.mjs](server.mjs) adapts the upstream [MCP server registration](https://github.com/Mars-CRM-Agent/OpenSkydive/blob/9c7f01324526db1e90101a2d7f0b9504829da1be/src/tools.js#L148-L158) to Cloudy’s own per-window sessions. It uses the [official TypeScript SDK](https://github.com/modelcontextprotocol/typescript-sdk) on both sides. The release includes a deterministic bundle, the exact npm lockfile in source and the required notices. No separate public service or upstream desktop runtime is launched.
* [WindowScreenText.swift](../../App/WindowScreenText.swift) adapts the thin-tree and [pane grouping algorithm](https://github.com/Mars-CRM-Agent/OpenSkydive/blob/9c7f01324526db1e90101a2d7f0b9504829da1be/src/screentext.js#L10-L67) to normalized coordinates from Apple Vision. Reading order is approximate. A pane needs at least three lines on the left, ending by 45% of width, and an unobstructed 24-pixel gap. Read-only words receive no index or input command.

## Runtime

The single-window [Python adapter](../cloudy-mcp) speaks MCP over standard I/O. [AgentHub](../../App/AgentHub.swift) copies an exact command per share. [AgentBridge](../../App/AgentBridge.swift) binds a per-session local Unix socket. The Python adapter checks the peer and forwards only allowed operations. The [Swift planner](../../App/WindowPlan.swift) validates the current observation and the numbered controls.

For two to four explicitly shared windows, a combined configuration offers one SDK server with an **app** selector. Private session IDs stay in process configuration, outside tool arguments. The scheduler runs different windows concurrently. Each lane uses a separate instance of the original Python adapter, sharing its schema and validation. Only one operation on a window may be in flight, including when unrelated clients refer to the same app. A client must observe again after an uncertain result. A fresh configuration is needed when the selected sessions change. Configurations expire when the user stops each share. Never post a configuration publicly.

Runtime prerequisites are Python 3.9+ and, for the combined SDK process, Node 20+ in a supported location. Cloudy checks the Node version, skipping missing or older runtimes. If none qualifies, the combined configuration lists individual Python commands instead. The shipped app needs no npm install. The source project includes the SDK output and its hash manifest. The independent fallback preserves the existing one-window workflow.

## Request cancellation

A cancelled request must never leave its place in the queue occupied. Otherwise a busy app can prevent a second app from observing its own window. The bundled [SDK build](bundle.mjs) corrects one check in version 1.32.2 that treated a JSON-RPC request ID of zero as missing. Only the generated package changes. The original installed dependency stays untouched. The build will stop if the expected code changes in an SDK update.

The [group test](../test_window_group.py) holds a request open, fills that window’s queue, checks the limit, reads another window, cancels all 15 waiting operations including ID 0, and verifies that the next command to reach the first window is the new observation. A separate test holds four adapters open at once.

## Build and verification

Run the following from the Cloudy project root. Only the first command needs npm. It is required only to update the SDK bundle after a source change. Installation scripts are disabled. Dependencies and intermediate outputs stay under the project’s ignored `.build` directory.

```sh
tools/build-window-mcp
python3 -I tools/verify_project.py
python3 -IB tools/test_cloudy_mcp.py
python3 -IB tools/test_window_group.py
python3 -IB tools/test_window_group.py --bundle
```

The last command needs the signed app in Build. Neither Python test opens a real window. The Swift integration suite exercises both adapters against the real Cloudy socket with isolated in-memory test surfaces. The signed debug fixture tests real controls in newly launched, separate test processes. It does not require a model, key or speech.
