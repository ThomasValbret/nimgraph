## Sérialisation et décodage JSON canonique du JoinCoordinator (C4.1, R12).
import std/[json, options]
import ./[ids, types, joins_policy, joins_coord]

proc encNids(xs: seq[NodeId]): JsonNode =
  var a = newJArray()
  for x in xs:
    a.add(x.toJson())
  result = a

proc decNids(n: JsonNode, k: string): seq[NodeId] =
  var r: seq[NodeId] = @[]
  if n.hasKey(k) and n[k].kind == JArray:
    for it in n[k].items:
      if it.kind == JString:
        r.add(NodeId(it.getStr()))
  result = r

proc joinCoordinatorToJson*(coord: JoinCoordinator): JsonNode =
  ## Sérialise l'état du JoinCoordinator en JSON canonique trié (C4.1, R12).
  var tArr = newJArray()
  for tr in coord.trackers:
    var bArr, eArr = newJArray()
    for b in tr.branches:
      bArr.add(canonicalJson(%*{
        "errorCode": b.errorCode,
        "errorMessage": b.errorMessage,
        "outcome": $b.outcome,
        "producerNode": $b.producerNode
      }))
    for env in tr.retainedEnvelopes:
      eArr.add(envelopeToJson(env))
    var tObj = %*{
      "branches": bArr,
      "cancelledNodes": encNids(tr.cancelledNodes),
      "config": %*{"policy": $tr.config.policy, "quorum": tr.config.quorum},
      "mergeNode": $tr.mergeNode,
      "retainedEnvelopes": eArr,
      "status": $tr.status,
      "winnerBranches": encNids(tr.winnerBranches)
    }
    if tr.lastFailureError.isSome:
      tObj["lastFailureError"] = runtimeErrorToJson(tr.lastFailureError.get())
    tArr.add(canonicalJson(tObj))
  result = canonicalJson(%*{"cancelledNodes": encNids(coord.cancelledNodes), "trackers": tArr})

proc joinCoordinatorFromJson*(g: GraphDef, node: JsonNode): tuple[coord: JoinCoordinator, err: Option[RuntimeError]] =
  ## Restaure l'état du JoinCoordinator depuis JSON en mode fermé (C4.1, R12).
  var base = initJoinCoordinator(g)
  template failJ(c, m: string) =
    result = (base, some(makeError(ekValidation, c, m)))
    return
  if node.isNil or node.kind == JNull:
    result = (base, none(RuntimeError))
    return
  if node.kind != JObject or not node.hasKey("trackers") or node["trackers"].kind != JArray:
    failJ("errMalformedJoinCoordinator", "Expected trackers array")
  if node.hasKey("cancelledNodes") and node["cancelledNodes"].kind != JArray:
    failJ("errMalformedJoinCoordinator", "Bad cancelledNodes")
  let cAll = decNids(node, "cancelledNodes")
  var restored: seq[JoinNodeTracker] = @[]
  for tn in node["trackers"].items:
    if tn.kind != JObject or joinStrField(tn, "mergeNode").len == 0 or joinStrField(tn, "status").len == 0 or
       not tn.hasKey("config") or tn["config"].kind != JObject:
      failJ("errMalformedJoinCoordinator", "Malformed tracker")
    let po = parseJoinPolicy(joinStrField(tn["config"], "policy"))
    let so = parseJoinStatus(joinStrField(tn, "status"))
    if po.isNone or so.isNone:
      failJ("errMalformedJoinCoordinator", "Bad policy/status")
    let qv = if tn["config"].hasKey("quorum") and tn["config"]["quorum"].kind == JInt: tn["config"]["quorum"].getInt() else: 0
    var br: seq[JoinBranchState] = @[]
    if tn.hasKey("branches") and tn["branches"].kind == JArray:
      for bn in tn["branches"].items:
        if bn.kind != JObject or joinStrField(bn, "producerNode").len == 0:
          failJ("errMalformedJoinCoordinator", "Bad branch")
        let bo = parseBranchOutcome(joinStrField(bn, "outcome"))
        if bo.isNone:
          failJ("errMalformedJoinCoordinator", "Bad branch outcome")
        br.add(JoinBranchState(
          producerNode: NodeId(joinStrField(bn, "producerNode")),
          outcome: bo.get(),
          errorCode: joinStrField(bn, "errorCode"),
          errorMessage: joinStrField(bn, "errorMessage")
        ))
    var te: seq[Envelope] = @[]
    if tn.hasKey("retainedEnvelopes") and tn["retainedEnvelopes"].kind == JArray:
      for en in tn["retainedEnvelopes"].items:
        let er = envelopeFromJson(en)
        if er.issue.isSome:
          result = (base, some(makeError(ekVersion, er.issue.get().code, er.issue.get().message)))
          return
        te.add(er.env)
    var feOpt = none(RuntimeError)
    if tn.hasKey("lastFailureError") and tn["lastFailureError"].kind == JObject:
      let fr = runtimeErrorFromJson(tn["lastFailureError"])
      if fr.issue.isSome:
        failJ(fr.issue.get().code, fr.issue.get().message)
      feOpt = some(fr.err)
    restored.add(JoinNodeTracker(
      mergeNode: NodeId(joinStrField(tn, "mergeNode")),
      config: JoinConfig(policy: po.get(), quorum: qv),
      status: so.get(),
      branches: br,
      cancelledNodes: decNids(tn, "cancelledNodes"),
      winnerBranches: decNids(tn, "winnerBranches"),
      retainedEnvelopes: te,
      lastFailureError: feOpt
    ))
  result = (JoinCoordinator(graph: g, trackers: restored, cancelledNodes: cAll), none(RuntimeError))
