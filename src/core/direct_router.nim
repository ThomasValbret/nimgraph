## Routeur autonome minimal csDirect/csBroadcast du noyau (I3, D1).
import std/[json, options, algorithm]
import ./runtime_support
import ./[ids, types, graph, payload]

type
  PendingDelivery = object
    nodeId: NodeId
    env: Envelope

  DirectRouterState = ref object
    graph: GraphDef
    pending: seq[PendingDelivery]

proc directControlRouter*(): ChannelRouter =
  ## Routeur autonome minimal (csDirect et csBroadcast) pour le noyau sans src/channels/ (I3).
  var st = DirectRouterState(pending: @[])
  result = ChannelRouter(
    init: proc(g: GraphDef): Option[RuntimeError] {.gcsafe.} =
      for c in g.channels:
        if not (c.semantics in {csDirect, csBroadcast}):
          result = some(makeError(ekChannel, "errUnsupportedChannelSemanticsInStandaloneCore",
            "Standalone core router supports csDirect/csBroadcast only; inject src/channels for " & $c.semantics))
          return
      st.graph = g
      st.pending = @[]
      result = none(RuntimeError),
    admit: proc(env: Envelope): ChannelAdmitResult {.gcsafe.} =
      if env.id.len == 0 or env.fromNode.isEmpty():
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errInvalidEnvelopeIdentity", "Envelope requires non-empty id and fromNode", env.fromNode, env.step)))
        return
      if env.kind == mkInfo:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekContract,
          "errInfoEnvelopeForbidden", "mkInfo cannot be admitted on a channel (SPEC 5.4)", env.fromNode, env.step)))
        return
      if env.schemaVersion.len > 0 and not isSupportedSchemaVersion(env.schemaVersion):
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekVersion,
          "errUnsupportedSchemaVersion", "Envelope schemaVersion must be '1.0' or '1.1'", env.fromNode, env.step)))
        return
      if env.payload.isNil:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekContract,
          "errNilEnvelopePayload", "Envelope payload cannot be nil", env.fromNode, env.step)))
        return
      if env.payload.kind == JObject and env.payload.hasKey("schemaVersion"):
        if env.payload["schemaVersion"].kind != JString or
           not isSupportedSchemaVersion(env.payload["schemaVersion"].getStr()):
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekVersion,
            "errInvalidPayloadSchemaVersion", "Envelope payload schemaVersion must be '1.0' or '1.1'", env.fromNode, env.step)))
          return
      let chOpt = st.graph.findChannel(env.channelId)
      if chOpt.isNone:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errUnknownChannel", "Channel '" & $env.channelId & "' does not exist", env.fromNode, env.step)))
        return
      let ch = chOpt.get()
      if not (env.kind in effectiveAllowedKinds(ch)):
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errDisallowedMessageKind", "MessageKind not allowed on channel '" & $env.channelId & "'", env.fromNode, env.step)))
        return
      var matchingEdges: seq[EdgeDef] = @[]
      for e in st.graph.outgoingEdges(env.fromNode):
        if e.channelId == env.channelId and e.kind == env.kind:
          if env.toNode.isNone or e.toNode == env.toNode.get():
            matchingEdges.add(e)
      if matchingEdges.len == 0:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errUndeclaredRoute", "No matching declared edge for envelope", env.fromNode, env.step)))
        return
      let contractErr = validateEdgesPayload(matchingEdges, env)
      if contractErr.isSome:
        result = ChannelAdmitResult(ok: false, error: contractErr)
        return
      if ch.semantics == csDirect:
        if matchingEdges.len > 1:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
            "errAmbiguousDirectTarget", "csDirect requires unambiguous target", env.fromNode, env.step)))
          return
        if ch.capacity > 0:
          var countCh = 0
          for p in st.pending:
            if p.env.channelId == env.channelId:
              countCh = countCh + 1
          if countCh >= ch.capacity:
            result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
              "errChannelFull", "Channel capacity exceeded", env.fromNode, env.step)))
            return
        var cloned = cloneEnvelope(env)
        cloned.toNode = some(matchingEdges[0].toNode)
        st.pending.add(PendingDelivery(nodeId: matchingEdges[0].toNode, env: cloned))
      else:
        if ch.capacity > 0:
          for edge in matchingEdges:
            var countForSub = 0
            for p in st.pending:
              if p.env.channelId == env.channelId and p.nodeId == edge.toNode:
                countForSub = countForSub + 1
            var addForSub = 0
            for e2 in matchingEdges:
              if e2.toNode == edge.toNode:
                addForSub = addForSub + 1
            if countForSub + addForSub > ch.capacity:
              result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
                "errChannelFull", "csBroadcast subscriber '" & $edge.toNode &
                "' capacity (" & $ch.capacity & ") exceeded on channel '" & $ch.id & "'",
                env.fromNode, env.step)))
              return
        for edge in matchingEdges:
          var cloned = cloneEnvelope(env)
          cloned.toNode = some(edge.toNode)
          st.pending.add(PendingDelivery(nodeId: edge.toNode, env: cloned))
      result = ChannelAdmitResult(ok: true, error: none(RuntimeError)),
    deliver: proc(step: int): ChannelDeliverResult {.gcsafe.} =
      discard step
      var byNode: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
      var nodeOrder: seq[NodeId] = @[]
      for p in st.pending:
        if not (p.nodeId in nodeOrder):
          nodeOrder.add(p.nodeId)
      sort(nodeOrder)
      for nid in nodeOrder:
        var envs: seq[Envelope] = @[]
        for p in st.pending:
          if p.nodeId == nid:
            envs.add(p.env)
        byNode.add((nodeId: nid, envelopes: envs))
      st.pending = @[]
      result = ChannelDeliverResult(deliveries: byNode, error: none(RuntimeError)),
    hasPending: proc(): bool {.gcsafe.} =
      result = st.pending.len > 0,
    snapshot: proc(): JsonNode {.gcsafe.} =
      var arr = newJArray()
      for p in st.pending:
        var item = newJObject()
        item["envelope"] = envelopeToJson(p.env)
        item["nodeId"] = p.nodeId.toJson()
        arr.add(canonicalJson(item))
      var obj = newJObject()
      obj["pending"] = arr
      obj["schemaVersion"] = %CurrentSchemaVersion
      result = canonicalJson(obj),
    restore: proc(snap: JsonNode): Option[RuntimeError] {.gcsafe.} =
      let verIssue = checkSchemaVersion(snap)
      if verIssue.isSome:
        let iss = verIssue.get()
        result = some(makeError(ekVersion, iss.code, iss.message))
        return
      if not snap.hasKey("pending") or snap["pending"].kind != JArray:
        result = some(makeError(ekValidation, "errMalformedRouterSnapshot", "Direct router snapshot missing pending"))
        return
      var restored: seq[PendingDelivery] = @[]
      for item in snap["pending"].items:
        if item.kind != JObject or not item.hasKey("nodeId") or item["nodeId"].kind != JString or
           not item.hasKey("envelope"):
          result = some(makeError(ekValidation, "errMalformedRouterSnapshot", "Invalid pending entry"))
          return
        let envRes = envelopeFromJson(item["envelope"])
        if envRes.issue.isSome:
          let iss = envRes.issue.get()
          result = some(makeError(ekVersion, iss.code, iss.message))
          return
        restored.add(PendingDelivery(nodeId: NodeId(item["nodeId"].getStr()), env: envRes.env))
      st.pending = restored
      result = none(RuntimeError)
  )
