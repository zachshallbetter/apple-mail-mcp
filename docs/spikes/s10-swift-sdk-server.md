# S10 — swift-sdk 0.12.1 server API over stdio

**Date:** 2026-11-16. **Work item:** `s10.swift-sdk-server`. **Result:** the SDK builds at the pinned revision and covers every item in the S10 brief except where marked. No mail access; synthetic data only.

- SDK: `modelcontextprotocol/swift-sdk` 0.12.1, `a0ae212ebf6eab5f754c3129608bc5557637e605` (`git log -1` in the checkout confirms the hash).
- Toolchain: Swift 6.4.2, Swift 6 language mode (`.swiftLanguageMode(.v6)`), macOS 27.2, arm64.
- Drivers: MCP Inspector CLI 2.15.0 (`npx -y @modelcontextprotocol/inspector@2.15.0 --cli <server> --method ...`) for one-shot methods, and a hand-written Python JSON-RPC script (below) for everything the CLI cannot do (it is one request per process: it cannot subscribe and wait, cancel, answer elicitation, or print notifications).
- Paths below are relative to `Sources/MCP/` in the SDK checkout at that commit.

## Feature table

| Feature | Status | Evidence |
|---|---|---|
| stdio server transport | supported | `StdioTransport` (`Base/Transports/StdioTransport.swift`). Inspector connected, listed and called tools. Process exited 0 when stdin closed (driver). |
| Tool annotations: `readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint` (+ `title`) | supported | `Tool.Annotations` (`Server/Tools.swift:35`). Inspector `tools/list` returned all four on `echo`, `false`/`true` preserved. Encoding drops the whole `annotations` object only if all five are nil (`isEmpty`), so an explicit `false` is emitted. |
| `outputSchema` | supported (not validated) | `Tool.outputSchema: Value?`. Inspector `tools/list` returned it. SDK never checks `structuredContent` against it (no reference in `Server/Server.swift`); validation is ours. |
| `structuredContent` | supported | `CallTool.Result(content:structuredContent:isError:_meta:)`, with a generic `Codable` overload. Inspector `tools/call echo` returned `structuredContent` and a text block. |
| Untrusted-content marker | supported via `_meta` and via a field inside `structuredContent`; no first-class field | `Tool.Content.text(text:annotations:_meta:)` carries `_meta` (`Server/Tools.swift:117`); `CallTool.Result._meta`, `Resource.Content._meta` also exist. Inspector showed `"_meta":{"untrusted_content":true}` on the text block and on `resources/read`. `Resource.Annotations` is fixed to `audience`/`priority`/`lastModified` (`Server/Resources.swift:220`), so annotations cannot carry the marker. Image/audio/resource_link content: `resourceLink` has no `_meta` parameter. |
| Resources: list, read | supported | Inspector `resources/list`, `resources/read mail://message/42`. |
| Resource templates | supported | `ListResourceTemplates`, `Resource.Template`. Inspector `resources/templates/list` returned `mail://message/{id}`. Matching a URI to a template is ours (the SDK has no template router). |
| `resources/subscribe`, `unsubscribe` | supported as wire types only | `ResourceSubscribe`/`ResourceUnsubscribe` exist, but `Server` declares `private var subscriptions` (`Server/Server.swift:183`) and never reads or writes it. We register handlers and keep our own set. Driver: subscribe returned `{}`. |
| `notifications/resources/updated` | supported | `ResourceUpdatedNotification`, sent with `server.notify`. Driver received `{"method":"notifications/resources/updated","params":{"uri":"mail://message/1"}}`. |
| `notifications/tools/list_changed` | supported | `ToolListChangedNotification`; capability `tools.listChanged` set. Driver received it; the next `tools/list` then included `late_added`. Also exist: `ResourceListChangedNotification`, `PromptListChangedNotification`. |
| Prompts with arguments | supported | `ListPrompts`, `GetPrompt` (`arguments: [String: String]?`), `Prompt.Argument(required:)`. Inspector `prompts/get --prompt-args thread_id=T9` returned the rendered message. |
| Pagination cursors | supported (ours to implement) | `ListTools.Parameters.cursor`, `Result.nextCursor`; same for resources, templates, prompts. Inspector `tools/list` followed `nextCursor` by itself; server log shows `cursor=nil`, `2`, `4`, and the client got all 6 tools. The Inspector CLI ignores `--cursor` for `tools/list` (it pages itself). |
| Progress notifications | supported | `ProgressNotification`; the token arrives in `CallTool.Parameters._meta.progressToken`. Driver: 3 `notifications/progress` (`progress` 1..3, `total` 3, `message`) before the result. Inspector CLI accepted `--tool-metadata progressToken=tok1` and the server saw it; the CLI does not print notifications. |
| Cancellation of a running tool | supported | `registerCancellationHandler()` (`Server/Server.swift:977`) cancels the handler `Task` stored in `pendingRequestTasks`. Driver: `notifications/cancelled` mid-`slow`; the handler's `Task.sleep` threw `CancellationError` (event log: `slow observed CancellationError`); no response was sent for that id (per spec); a later `echo` call worked. Not exercised: a handler that swallows cancellation and returns normally (source at `:800`, `:832` suggests the response would still be sent). |
| Server-initiated elicitation (form mode) | supported | `server.requestElicitation(message:requestedSchema:mode:_meta:)` and a URL-mode overload (`Server/Server.swift:528`, `:568`); types in `Client/Elicitation.swift`. Driver (client declared `elicitation.form`): server sent `elicitation/create` with `message` and `requestedSchema{type:object,properties,required}` and a UUID string request id; replies `accept` and `decline` both came back to the handler as `CreateElicitation.Result.action`. |
| Elicitation capability gating | supported with `Configuration.strict` only | With `.strict` and a client that did not declare elicitation (Inspector CLI), the call threw `[-32601] Method not found: Elicitation is not supported by the client` (`validateClientCapability`). With the default configuration the check is skipped and the request is sent regardless (source). |
| Logging | partly supported | `server.log(level:logger:data:)`, `SetLoggingLevel`. Driver: `notifications/message` received. The SDK does not filter by the level set via `logging/setLevel`: after `setLevel info`, a `debug` message was still delivered. Filtering is ours. Inspector sends `logging/setLevel debug` on connect. |
| Concurrent request handling | supported | See below. |
| Multi-round-trip requests (`resultType: "input_required"`, spec 2026-07-28) | unsupported | `grep -rn "input_required\|resultType\|2026-07" Sources` returns nothing. `Version.supported` is `2025-11-25, 2025-06-18, 2025-03-26, 2024-11-05` (`Base/Versioning.swift:10`). |
| JSON-RPC batch | supported, sequential | `handleBatch` awaits each item in a `for` loop (`Server/Server.swift:679`, `:693`). Source only; not exercised. |
| Unknown-tool error code | n/a | Our handler threw `MCPError.methodNotFound`, which the SDK sent as `-32601`. The spec wants `-32602` for an unknown tool; use `MCPError.invalidParams`. |

## Concurrency model

- `Server` is an `actor` (`Server/Server.swift:9`). The receive loop decodes each frame and, for a request, starts a new unstructured `Task` that calls `handleRequest` (`:234`). `handleRequest` stores the handler `Task` in `pendingRequestTasks` (`:816`) and awaits it; the actor is released during the await, so requests overlap.
- Handlers are `@Sendable` async closures, not actor-isolated. They run on the cooperative pool, not on the main actor.
- Observed: two simultaneous `probe` calls (each sleeps 1 s) both returned `maxInFlight=2` and finished together at t=2.55 s (driver). A `ping` sent 0.2 s into a 1.5 s `slow` call was answered first. Notifications, including `notifications/cancelled`, are handled inline in the receive loop (`:862`).
- Consequence for us: tool handlers can run in parallel, so any shared state (index, Mail bridge, confirmation store) needs its own isolation (an actor per resource). The Mail bridge needs its own serialization. The SDK gives none.
- The request id is not visible to a handler (`HandlerContext.id` is `package`, `:309`). The progress token is. This is enough for progress and cancellation, but a handler cannot tag its own log lines with the JSON-RPC id.

## Swift 6 friction

- No warnings or errors from the SDK in a Swift 6, strict-concurrency build (grep of the build output for `warning:`/`error:` found none).
- Every `server.withMethodHandler` needs `await` (actor); top-level code works in `main.swift`.
- `Tool.Content.text("...")` and `Metadata(fields:)` are not usable: the short `.text(_:)` constructors are `@available(*, deprecated)` (`Server/Tools.swift`) and `Metadata`'s initializer is `init(progressToken:additionalFields:)`. The echo server wraps the long form in `txt(_:)`.
- `Tool.encode` always writes `description` (`container.encode(description, ...)`), so a nil description is emitted as `null`. Draft note for upstream, not filed: use `encodeIfPresent`. Not exercised here (all spike tools have a description).
- Draft note, not filed: `Server.subscriptions` is dead state; `ResourceSubscribe` has no handler, so a server that declares `resources.subscribe: true` and registers nothing answers `-32601`.

## Build time

Clean `swift build` (debug), through the register, SDK fetch already cached: 7.1 s compile, 29.7 s wall including resolve/link. Release: 18.1 s compile, 38.4 s wall; echo binary 5.3 MB. Resolution also fetches `swift-nio`, `swift-atomics` and `swift-collections` because the SDK's manifest lists them for its conformance executables; the `MCP` library target links only `swift-system`, `swift-log` and `eventsource` (`Package.swift` of the SDK).

## Implications

- **0003 (out-of-band send confirmation):** confirmed. Server-initiated elicitation exists and works in 0.12.1, but only when the client declares the capability and the server runs `.strict`; the default configuration would send the request to a client that cannot answer it and wait. The recommendation (host-app confirmation; elicitation optional, later) needs no change. If option 3 is built later, use `.strict`, or check the client capability ourselves, and set a timeout (the SDK's `sendAndAwait` has none, and the request is not cancelled on timeout).
- **0007 (dependencies):** `exact: "0.12.1"` pin is workable. Correct the dependency note: resolution also fetches `swift-nio`, `swift-atomics`, `swift-collections` (not linked into `MCP`). The "one `MCPSurface` module" decision is supported: everything we use is in `MCP` and the pieces the SDK leaves to us (subscription set, template matching, log-level filter, `outputSchema` validation, pagination, untrusted marker) belong in that module.
- **PRD §5 untrusted marker:** carry `untrusted_content: true` as a field inside `structuredContent` (matches the PRD wording) and also as `_meta.untrusted_content` on text content blocks and resource contents, so clients that only render `content` still receive it. `Resource.Annotations` cannot carry it.
- **E11 (2026-07-28 migration):** the SDK has no `input_required` / MRTR support and negotiates only up to 2025-11-25, so E11 depends on an SDK release or on our own handling behind `MCPSurface`. 0003's design (`pending_confirmation` + `get_send_status`) does not touch the changed surface, as that memo says. Server-initiated elicitation is the one part of the SDK surface that 2026-07-28 removes; nothing in our v1 design should depend on it.

## Reproduce

Scratch package (not committed; lives in `.scratch/`, excluded via `.git/info/exclude`).

`Package.swift`:

```swift
// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "echo",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(
            url: "https://github.com/modelcontextprotocol/swift-sdk.git",
            revision: "a0ae212ebf6eab5f754c3129608bc5557637e605")
    ],
    targets: [
        .executableTarget(
            name: "echo",
            dependencies: [.product(name: "MCP", package: "swift-sdk")],
            swiftSettings: [.swiftLanguageMode(.v6)])
    ]
)
```

`Sources/echo/main.swift`:

```swift
import Foundation
import MCP

// Synthetic data only. Events go to stderr and, if ECHO_EVENT_LOG is set, to that file.

actor State {
    var subscribed: Set<String> = []
    var extraTool = false
    var logLevel: LogLevel = .info
    var inFlight = 0
    var maxInFlight = 0
    func subscribe(_ u: String) { subscribed.insert(u) }
    func unsubscribe(_ u: String) { subscribed.remove(u) }
    func isSubscribed(_ u: String) -> Bool { subscribed.contains(u) }
    func addExtraTool() { extraTool = true }
    func setLevel(_ l: LogLevel) { logLevel = l }
    func enter() -> Int { inFlight += 1; maxInFlight = max(maxInFlight, inFlight); return inFlight }
    func leave() { inFlight -= 1 }
}

func event(_ s: String) {
    let line = "[\(Date().timeIntervalSince1970)] \(s)\n"
    FileHandle.standardError.write(Data(line.utf8))
    if let p = ProcessInfo.processInfo.environment["ECHO_EVENT_LOG"],
        let h = FileHandle(forWritingAtPath: p) ?? {
            FileManager.default.createFile(atPath: p, contents: nil)
            return FileHandle(forWritingAtPath: p)
        }()
    {
        h.seekToEndOfFile()
        h.write(Data(line.utf8))
        try? h.close()
    }
}

func txt(_ s: String) -> Tool.Content { .text(text: s, annotations: nil, _meta: nil) }

let ann = Tool.Annotations(
    title: nil, readOnlyHint: true, destructiveHint: false, idempotentHint: true,
    openWorldHint: false)

func schema(_ props: [String: Value], required: [String] = []) -> Value {
    .object([
        "type": .string("object"),
        "properties": .object(props),
        "required": .array(required.map { .string($0) }),
    ])
}

let tools: [Tool] = [
    Tool(
        name: "echo", title: "Echo",
        description: "Echo text back as structured content; body is marked untrusted.",
        inputSchema: schema(["text": .object(["type": .string("string")])], required: ["text"]),
        annotations: ann,
        outputSchema: schema(
            [
                "text": .object(["type": .string("string")]),
                "untrusted_content": .object(["type": .string("boolean")]),
            ], required: ["text", "untrusted_content"])),
    Tool(
        name: "slow", description: "Sleeps N steps, sends progress, observes cancellation.",
        inputSchema: schema(["steps": .object(["type": .string("integer")])]),
        annotations: .init(
            readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)),
    Tool(
        name: "elicit", description: "Server-initiated elicitation.",
        inputSchema: schema([:]),
        annotations: .init(
            readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false
        )),
    Tool(
        name: "touch", description: "Emit resources/updated and tools/list_changed.",
        inputSchema: schema([:]),
        annotations: .init(
            readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
    ),
    Tool(
        name: "probe", description: "Concurrency probe: sleeps 1s, reports max in-flight.",
        inputSchema: schema([:]),
        annotations: .init(
            readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)),
    Tool(
        name: "log_demo", description: "Emit notifications/message.", inputSchema: schema([:]),
        annotations: .init(
            readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)),
]
let extra = Tool(
    name: "late_added", description: "Appears after touch.", inputSchema: schema([:]),
    annotations: .init(
        readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false))
let pageSize = 2

let state = State()
let server = Server(
    name: "s10-echo", version: "0.0.1", instructions: "S10 spike server; synthetic data.",
    capabilities: .init(
        logging: .init(), prompts: .init(listChanged: true),
        resources: .init(subscribe: true, listChanged: true), tools: .init(listChanged: true)),
    configuration: .strict)

await server.withMethodHandler(ListTools.self) { params in
    let all = tools + (await state.extraTool ? [extra] : [])
    event("tools/list cursor=\(params.cursor ?? "nil")")
    let start = params.cursor.flatMap { Int($0) } ?? 0
    let end = min(start + pageSize, all.count)
    return .init(tools: Array(all[start..<end]), nextCursor: end < all.count ? String(end) : nil)
}

await server.withMethodHandler(CallTool.self) { params in
    switch params.name {
    case "echo":
        let text = params.arguments?["text"]?.stringValue ?? ""
        return try .init(
            content: [
                .text(
                    text: text, annotations: nil,
                    _meta: Metadata(additionalFields: ["untrusted_content": .bool(true)]))
            ],
            structuredContent: Value.object([
                "text": .string(text), "untrusted_content": .bool(true),
            ]))
    case "slow":
        let steps = params.arguments?["steps"]?.intValue ?? 10
        let token = params._meta?.progressToken
        event("slow start token=\(String(describing: token)) cancelled=\(Task.isCancelled)")
        do {
            for i in 1...steps {
                try await Task.sleep(for: .milliseconds(300))
                if let token {
                    try await server.notify(
                        ProgressNotification.message(
                            .init(
                                progressToken: token, progress: Double(i), total: Double(steps),
                                message: "step \(i)")))
                }
            }
        } catch is CancellationError {
            event("slow observed CancellationError")
            throw CancellationError()
        }
        event("slow finished")
        return .init(content: [txt("done")])
    case "elicit":
        do {
            let r = try await server.requestElicitation(
                message: "Send synthetic message?",
                requestedSchema: .init(
                    properties: ["ok": .object(["type": .string("boolean")])], required: ["ok"]))
            event("elicit result action=\(r.action) content=\(String(describing: r.content))")
            return .init(content: [txt("action=\(r.action.rawValue)")])
        } catch {
            event("elicit error \(error)")
            return .init(content: [txt("elicit error: \(error)")], isError: true)
        }
    case "touch":
        await state.addExtraTool()
        try await server.notify(ToolListChangedNotification.message())
        if await state.isSubscribed("mail://message/1") {
            try await server.notify(
                ResourceUpdatedNotification.message(.init(uri: "mail://message/1")))
        }
        return .init(content: [txt("touched")])
    case "probe":
        let n = await state.enter()
        event("probe enter inFlight=\(n)")
        try await Task.sleep(for: .seconds(1))
        let m = await state.maxInFlight
        await state.leave()
        return .init(content: [txt("maxInFlight=\(m)")])
    case "log_demo":
        try await server.log(level: .info, logger: "s10", data: .string("hello from log_demo"))
        try await server.log(level: .debug, logger: "s10", data: .string("debug line"))
        return .init(content: [txt("logged")])
    case "late_added":
        return .init(content: [txt("late")])
    default:
        throw MCPError.methodNotFound("Unknown tool: \(params.name)")
    }
}

await server.withMethodHandler(ListResources.self) { _ in
    .init(resources: [
        .init(name: "msg1", uri: "mail://message/1", mimeType: "text/plain"),
        .init(name: "accounts", uri: "mail://accounts", mimeType: "application/json"),
    ])
}
await server.withMethodHandler(ListResourceTemplates.self) { _ in
    .init(templates: [
        .init(uriTemplate: "mail://message/{id}", name: "message", mimeType: "text/plain")
    ])
}
await server.withMethodHandler(ReadResource.self) { p in
    guard p.uri.hasPrefix("mail://message/") else {
        throw MCPError.invalidParams("unknown resource \(p.uri)")
    }
    let id = String(p.uri.dropFirst("mail://message/".count))
    return .init(contents: [
        .text(
            "synthetic body of message \(id)", uri: p.uri, mimeType: "text/plain",
            _meta: Metadata(additionalFields: ["untrusted_content": .bool(true)]))
    ])
}
await server.withMethodHandler(ResourceSubscribe.self) { p in
    await state.subscribe(p.uri)
    event("subscribe \(p.uri)")
    return .init()
}
await server.withMethodHandler(ResourceUnsubscribe.self) { p in
    await state.unsubscribe(p.uri)
    return .init()
}
await server.withMethodHandler(ListPrompts.self) { _ in
    .init(prompts: [
        .init(
            name: "summarize_thread", description: "Summarize a thread",
            arguments: [.init(name: "thread_id", description: "Thread ID", required: true)])
    ])
}
await server.withMethodHandler(GetPrompt.self) { p in
    let t = p.arguments?["thread_id"] ?? "?"
    return .init(
        description: "Summarize",
        messages: [.user(.text(text: "Summarize synthetic thread \(t)"))])
}
await server.withMethodHandler(SetLoggingLevel.self) { p in
    await state.setLevel(p.level)
    event("setLevel \(p.level)")
    return .init()
}

let transport = StdioTransport()
try await server.start(transport: transport)
await server.waitUntilCompleted()
```

Inspector invocations (run from a directory with a catalog path set, `MCP_CATALOG_PATH=$PWD/catalog.json`):

```sh
S=.build/debug/echo
I="npx -y @modelcontextprotocol/inspector@2.15.0 --cli $S"
$I --method tools/list
$I --method tools/call --tool-name echo --tool-arg text=hello
$I --method tools/call --tool-name slow --tool-arg steps=3 --tool-metadata progressToken=tok1
$I --method tools/call --tool-name elicit        # isError: client lacks elicitation (strict)
$I --method resources/list
$I --method resources/templates/list
$I --method resources/read --uri mail://message/42
$I --method prompts/list
$I --method prompts/get --prompt-name summarize_thread --prompt-args thread_id=T9
$I --method logging/setLevel --log-level warning
```

JSON-RPC driver (`python3 -I drive.py`, run from `.scratch/`; it starts the server, declares `elicitation.form`, answers elicitation, and prints every server message):

```python
import json, subprocess, sys, threading, time, os, queue
p = subprocess.Popen(["echo/.build/debug/echo"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, env={**os.environ, "ECHO_EVENT_LOG": os.path.abspath("insp/events.log")}, text=True)
q = queue.Queue(); t0 = time.time()
def rd():
    for l in p.stdout:
        m = json.loads(l); m["_t"] = round(time.time()-t0, 2); q.put(m)
threading.Thread(target=rd, daemon=True).start()
nid = [0]
def send(method, params=None, notif=False):
    m = {"jsonrpc": "2.0", "method": method}
    if params is not None: m["params"] = params
    if not notif: nid[0] += 1; m["id"] = nid[0]
    p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
    return m.get("id")
def reply(i, result):
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "result": result}) + "\n"); p.stdin.flush()
def pump(until_id=None, secs=3, elicit_action="accept"):
    out = []; end = time.time() + secs
    while time.time() < end:
        try: m = q.get(timeout=0.1)
        except queue.Empty: continue
        out.append(m)
        if m.get("method") == "elicitation/create":
            print("   SERVER->CLIENT", json.dumps(m)); reply(m["id"], {"action": elicit_action, "content": {"ok": True}})
        if until_id is not None and m.get("id") == until_id and "method" not in m: break
    return out
def show(label, msgs):
    print("==", label)
    for m in msgs: print("  ", json.dumps(m))
send("initialize", {"protocolVersion": "2025-11-25", "capabilities": {"elicitation": {"form": {}}}, "clientInfo": {"name": "drv", "version": "0"}}, )
show("initialize", pump(1, 2)); send("notifications/initialized", notif=True)
# progress
i = send("tools/call", {"name": "slow", "arguments": {"steps": 3}, "_meta": {"progressToken": "p1"}}); show("progress", pump(i, 4))
# logging
send("logging/setLevel", {"level": "info"}); pump(None, .5)
i = send("tools/call", {"name": "log_demo", "arguments": {}}); show("logging(level=info; debug line sent too)", pump(i, 2))
# elicitation
i = send("tools/call", {"name": "elicit", "arguments": {}}); show("elicitation accept", pump(i, 3))
i = send("tools/call", {"name": "elicit", "arguments": {}}); show("elicitation decline", pump(i, 3, "decline"))
# subscribe + touch
i = send("resources/subscribe", {"uri": "mail://message/1"}); show("subscribe", pump(i, 1))
i = send("tools/call", {"name": "touch", "arguments": {}}); show("touch -> notifications", pump(i, 1.5))
c = None
i = send("tools/list", {"cursor": "4"}); show("tools/list cursor=4 after list_changed", pump(i, 1))
# concurrency: two probes at once
a = send("tools/call", {"name": "probe", "arguments": {}}); b = send("tools/call", {"name": "probe", "arguments": {}})
show("concurrent probes", pump(None, 2.5))
# ping while slow is running
a = send("tools/call", {"name": "slow", "arguments": {"steps": 5}}); time.sleep(.2); pg = send("ping")
show("ping during slow (response order)", pump(a, 3))
# cancellation
a = send("tools/call", {"name": "slow", "arguments": {"steps": 20}, "_meta": {"progressToken": "p2"}}); time.sleep(.7)
send("notifications/cancelled", {"requestId": a, "reason": "test"}, notif=True)
show("cancel (expect no response to id %d)" % a, pump(a, 2))
# server still responsive after cancel
i = send("tools/call", {"name": "echo", "arguments": {"text": "after-cancel"}}); show("echo after cancel", pump(i, 1))
# unknown tool / invalid
i = send("tools/call", {"name": "nope", "arguments": {}}); show("unknown tool", pump(i, 1))
p.stdin.close(); time.sleep(.5); print("exit code", p.poll())
if p.poll() is None: p.terminate()
```
