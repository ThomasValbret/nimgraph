## Fabrique sans état pour les nœuds ncTool : allowedTools, arguments et capture fermée (C11.2, D6, R21, R29).
import std/[json, options, algorithm, strutils, locks]
import ../core/[ids, types, state, runtime]
import ../tools/types as toolTypes
import ./[factory_isolation, factory_common]

proc executeToolNode*(depsPtr: ptr RoleDepsBoxObj, nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  ## Exécute un nœud ncTool avec contrôle allowedTools et confinement des exceptions (R21, R29).
  let toolName = if ctx.node.toolName.strip().len > 0: ctx.node.toolName.strip()
                 else: getConfigStr(ctx.node, "toolName").strip()
  if toolName.len == 0:
    result = NodeOutcome(
      err: some(makeError(ekValidation, "errMissingToolName",
        "Tool node '" & $ctx.node.id & "' missing toolName", ctx.node.id, ctx.step))
    )
    return

  if depsPtr[].toolProvider.run.isNil:
    result = NodeOutcome(
      err: some(makeError(ekContract, "errMissingToolProvider",
        "ToolProvider.run is nil for node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
    )
    return

  let roleId = ctx.node.roleId.strip()
  var roleIdx = -1
  if roleId.len > 0:
    roleIdx = findRoleIdx(depsPtr[].roles, roleId)
    if roleIdx < 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errUnknownRole",
          "Unknown roleId '" & roleId & "' on tool node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
      )
      return
    if not (toolName in depsPtr[].roles[roleIdx].allowedTools):
      result = NodeOutcome(
        err: some(makeError(ekContract, "errToolNotAllowedForRole",
          "Tool '" & toolName & "' is not allowed for role '" & roleId & "'", ctx.node.id, ctx.step))
      )
      return

  let iid = resolveInterlocutor(ctx.node, depsPtr[].roles, roleIdx)
  var argsObj = newJObject()
  let cfgArgs = getConfigNode(ctx.node, "toolArgs")
  if not cfgArgs.isNil and cfgArgs.kind != JNull:
    if cfgArgs.kind != JObject:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidToolArgs",
          "toolArgs on node '" & $ctx.node.id & "' must be a JSON object", ctx.node.id, ctx.step))
      )
      return
    argsObj = renderJsonTemplates(cfgArgs, ctx)

  for env in sortedInbox(ctx.inbox):
    if not env.payload.isNil and env.payload.kind == JObject:
      for keyName in ["toolArgs", "arguments"]:
        if env.payload.hasKey(keyName) and env.payload[keyName].kind == JObject:
          var keys: seq[string] = @[]
          for k in env.payload[keyName].keys:
            keys.add(k)
          sort(keys)
          for k in keys:
            if not argsObj.hasKey(k):
              argsObj[k] = cloneJson(env.payload[keyName][k])

  let canonicalArgs = canonicalJson(argsObj)
  var tOk = false
  var tErr = ""
  var resJsonStr = ""
  var durationMs = 0'i64

  acquire(depsPtr[].toolLock.lock)
  try:
    let tStartMs = if not ctx.clock.nowMs.isNil: ctx.clock.nowMs() else: 0'i64
    var tRes: ToolResult
    try:
      try:
        tRes = depsPtr[].toolProvider.run(toolName, canonicalArgs)
      except CatchableError as e:
        tRes = toolErr("Unhandled tool exception: " & e.msg)
      tOk = tRes.ok
      tErr = tRes.error
      resJsonStr = toCanonicalJsonString(toolResultToJson(tRes))
    finally:
      tRes = ToolResult()
    let tEndMs = if not ctx.clock.nowMs.isNil: ctx.clock.nowMs() else: tStartMs
    durationMs = max(0'i64, tEndMs - tStartMs)
  finally:
    release(depsPtr[].toolLock.lock)

  var resJson: JsonNode
  try:
    resJson = parseJson(resJsonStr)
    if resJson.isNil or resJson.kind != JObject or not resJson.hasKey("data"):
      tOk = false
      if tErr.len == 0:
        tErr = "Tool result JSON missing required object/data field"
      resJson = canonicalJson(toolResultToJson(toolErr(tErr)))
  except CatchableError as e:
    tOk = false
    if tErr.len == 0:
      tErr = "Tool result JSON round-trip failed: " & e.msg
    else:
      tErr = tErr & " (JSON round-trip failed: " & e.msg & ")"
    resJson = canonicalJson(toolResultToJson(toolErr(tErr)))

  var toolMeta = cloneJson(resJson)
  if toolMeta.kind == JObject:
    toolMeta["durationMs"] = %durationMs
    toolMeta["toolName"] = %toolName
    toolMeta["verdict"] = %(if tOk: "ok" else: "failed")
    toolMeta = canonicalJson(toolMeta)

  let toolText = if tOk: toolName & ": " & toCanonicalJsonString(resJson["data"])
                 else: toolName & " error: " & tErr
  let toolEv = InfoEvent(
    nodeId: ctx.node.id,
    interlocutorId: iid,
    kind: "tool",
    text: toolText,
    meta: toolMeta
  )

  let captureErr = getConfigBool(ctx.node, "captureToolError", false)
  if not tOk and not captureErr:
    let errMsg = if tErr.len > 0: tErr else: "Tool '" & toolName & "' failed"
    result = NodeOutcome(
      info: @[toolEv],
      err: some(makeError(ekNode, "errToolFailed", errMsg, ctx.node.id, ctx.step, meta = resJson))
    )
    return

  var deltas: seq[Delta] = @[]
  let outSlot = resolveOutputSlot(ctx.node)
  if outSlot.len > 0:
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: 0,
      slotId: SlotId(outSlot),
      op: doSet,
      value: resJson,
      step: ctx.step,
      reason: "tool_output"
    ))

  let outEnvs = buildNonErrorOutbound(ctx.node.id, ctx.step, iid, nodeEdges, resJson)
  result = NodeOutcome(
    deltas: deltas,
    outbound: outEnvs,
    info: @[toolEv],
    err: none(RuntimeError)
  )

proc makeToolRunner*(deps: RoleRuntimeDeps, edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncTool avec contrôle allowedTools et D6/R21/R29.
  let depsBox = newDepsBox(deps)
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeToolNode(addr depsBox[], nodeEdges, ctx)
  )
  if not deps.toolRunnerWrapper.isNil:
    result = deps.toolRunnerWrapper(result)

proc makeToolRunnerWithMap*(depsBox: RoleDepsBox, mapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner ncTool indexé par EdgeLookupBox.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeToolNode(addr depsBox[], nodeEdges, ctx)
  )

proc makeToolRunnerWithPtr*(depsPtr: ptr RoleDepsBoxObj, mapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner ncTool utilisant un pointeur RoleDepsBoxObj pour sous-graphes.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeToolNode(depsPtr, nodeEdges, ctx)
  )
