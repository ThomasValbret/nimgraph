## Suite de tests dédiée pour la fabrique d'outils ncTool (C11.2, D6, R21, R29).
import std/[unittest, json, options, strutils]
import core/[ids, types, delta, state]
import llm/mock
import tools/[types as toolTypes, provider]
import roles/[factory_common, tool_factory]

proc mkToolState(): State =
  let res = newState(@[
    SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"alpha"),
    SlotDecl(id: SlotId("extra"), slotType: stString, defaultValue: %"beta"),
    SlotDecl(id: SlotId("out"), slotType: stJsonObject)
  ])
  doAssert res.err.isNone
  result = res.state

proc mkToolDeps(tp: ToolProvider, roles: seq[RoleSpec] = @[]): RoleRuntimeDeps =
  result = RoleRuntimeDeps(llmClient: newEchoMockClient("mock-model"), toolProvider: tp, roles: roles)

type
  ToolSpy = ref object
    args: JsonNode

proc makeSpyEchoToolProvider(spy: ToolSpy): ToolProvider =
  let s = spy
  var tp = newToolProvider()
  tp.registerTool(ToolSpec(name: "echo_tool"), proc(args: JsonNode): ToolResult {.gcsafe.} =
    s.args = args
    result = toolOk(%*{"done": true})
  )
  result = tp

suite "Factory Tool (C11.2)":
  test "missing toolName and allowedTools enforcement fail closed":
    var tp = newToolProvider()
    tp.registerTool(ToolSpec(name: "echo_tool"), proc(args: JsonNode): ToolResult {.gcsafe.} =
      result = toolOk(%*{"echo": args})
    )
    let role = RoleSpec(
      schemaVersion: CurrentSchemaVersion, id: "restricted",
      systemPrompt: "strict", allowedTools: @["other_tool"]
    )
    let runner = makeToolRunner(mkToolDeps(tp, @[role]), @[])

    let noName = runner.run(NodeContext(
      runId: RunId("rt1"), step: 1,
      node: NodeDef(id: NodeId("t1"), category: ncTool),
      stateSnapshot: mkToolState()
    ))
    check(noName.err.isSome and noName.err.get().code == "errMissingToolName")

    let denied = runner.run(NodeContext(
      runId: RunId("rt1"), step: 1,
      node: NodeDef(id: NodeId("t1"), category: ncTool, toolName: "echo_tool", roleId: "restricted"),
      stateSnapshot: mkToolState()
    ))
    check(denied.err.isSome and denied.err.get().code == "errToolNotAllowedForRole")

  test "toolArgs template rendering merges inbox arguments without overriding explicit keys":
    let spy = ToolSpy(args: newJNull())
    let tp = makeSpyEchoToolProvider(spy)
    let edge = EdgeDef(
      id: EdgeId("e1"), fromNode: NodeId("t1"), toNode: NodeId("end"),
      kind: mkData, channelId: ChannelId("ch")
    )
    let runner = makeToolRunner(mkToolDeps(tp), @[edge])
    let inboxEnv = Envelope(
      schemaVersion: CurrentSchemaVersion, id: "env1", kind: mkData,
      channelId: ChannelId("ch"), fromNode: NodeId("llm1"), toNode: some(NodeId("t1")),
      step: 1, payload: %*{"toolArgs": {"a": "from_inbox", "b": "inbox_only"}}, meta: newJNull()
    )
    let ctx = NodeContext(
      runId: RunId("rt2"), step: 1,
      node: NodeDef(
        id: NodeId("t1"), category: ncTool, toolName: "echo_tool",
        config: %*{"toolArgs": {"a": "{{prompt}}", "c": "{{slot:extra}}"}, "outputSlot": "out"}
      ),
      stateSnapshot: mkToolState(),
      inbox: @[inboxEnv]
    )
    let outc = runner.run(ctx)
    check(outc.err.isNone)
    check(spy.args["a"].getStr() == "alpha")
    check(spy.args["b"].getStr() == "inbox_only")
    check(spy.args["c"].getStr() == "beta")
    check(outc.outbound.len == 1 and outc.deltas.len == 1)

  test "captureToolError=false vs true and R29 exception containment":
    var tp = newToolProvider()
    tp.registerTool(ToolSpec(name: "fail_tool"), proc(args: JsonNode): ToolResult {.gcsafe.} =
      discard args
      result = toolErr("tool denied", meta = %*{"errorCode": "errCustomTool"})
    )
    tp.registerTool(ToolSpec(name: "boom_tool"), proc(args: JsonNode): ToolResult {.gcsafe.} =
      discard args
      raise newException(ValueError, "boom inside tool")
    )
    let edge = EdgeDef(
      id: EdgeId("e1"), fromNode: NodeId("t1"), toNode: NodeId("end"),
      kind: mkData, channelId: ChannelId("ch")
    )
    let runner = makeToolRunner(mkToolDeps(tp), @[edge])

    let failRes = runner.run(NodeContext(
      runId: RunId("rt3"), step: 1,
      node: NodeDef(id: NodeId("t1"), category: ncTool, toolName: "fail_tool"),
      stateSnapshot: mkToolState()
    ))
    check(failRes.err.isSome and failRes.err.get().code == "errToolFailed")
    check(failRes.err.get().meta["meta"]["errorCode"].getStr() == "errCustomTool")

    let capRes = runner.run(NodeContext(
      runId: RunId("rt3"), step: 1,
      node: NodeDef(id: NodeId("t1"), category: ncTool, toolName: "fail_tool",
        config: %*{"captureToolError": true, "outputSlot": "out"}),
      stateSnapshot: mkToolState()
    ))
    check(capRes.err.isNone and capRes.deltas.len == 1 and not capRes.deltas[0].value["ok"].getBool())

    let boomRes = runner.run(NodeContext(
      runId: RunId("rt3"), step: 1,
      node: NodeDef(id: NodeId("t1"), category: ncTool, toolName: "boom_tool"),
      stateSnapshot: mkToolState()
    ))
    check(boomRes.err.isSome and boomRes.err.get().code == "errToolFailed")
    check(boomRes.err.get().message.contains("boom inside tool"))
