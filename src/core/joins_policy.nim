## Types, parsing et validation statique des politiques de jointure fermées (C7, C7.1, AC7.1, R12).
import std/[json, options, algorithm]
import ./[ids, types, graph]

type
  JoinConfig* = object
    policy*: JoinPolicy
    quorum*: int

  JoinNodeStatus* = enum
    jnsPending = "pending"
    jnsResolved = "resolved"
    jnsFailed = "failed"

  JoinBranchOutcome* = enum
    jboPending = "pending"
    jboSucceeded = "succeeded"
    jboFailed = "failed"
    jboCancelled = "cancelled"

  JoinBranchState* = object
    producerNode*: NodeId
    outcome*: JoinBranchOutcome
    errorCode*, errorMessage*: string

  JoinNodeTracker* = object
    mergeNode*: NodeId
    config*: JoinConfig
    status*: JoinNodeStatus
    branches*: seq[JoinBranchState]
    cancelledNodes*, winnerBranches*: seq[NodeId]
    retainedEnvelopes*: seq[Envelope]
    lastFailureError*: Option[RuntimeError]

  JoinCoordinator* = object
    graph*: GraphDef
    trackers*: seq[JoinNodeTracker]
    cancelledNodes*: seq[NodeId]

  JoinCancelReceipt* = object
    mergeNode*, branchNode*: NodeId
    channelId*: ChannelId
    step*: int
    reason*: string

  JoinLateRejection* = object
    mergeNode*, fromNode*: NodeId
    envelope*: Envelope
    step*: int
    error*: RuntimeError

  JoinResolutionResult* = object
    readyMerges*: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]]
    failedMerges*: seq[tuple[nodeId: NodeId, error: RuntimeError]]
    cancelReceipts*: seq[JoinCancelReceipt]
    lateRejections*: seq[JoinLateRejection]

proc joinStrField*(n: JsonNode, k: string): string =
  ## Extrait un champ chaîne depuis un objet JSON ou retourne "".
  result = if not n.isNil and n.kind == JObject and n.hasKey(k) and n[k].kind == JString: n[k].getStr() else: ""

proc parseJoinPolicy*(s: string): Option[JoinPolicy] =
  ## Parse strictement un JoinPolicy fermé (C7.1).
  case s
  of "all_required": result = some(jpAllRequired)
  of "quorum": result = some(jpQuorum)
  of "first_success": result = some(jpFirstSuccess)
  else: result = none(JoinPolicy)

proc parseJoinStatus*(s: string): Option[JoinNodeStatus] =
  ## Parse strictement un JoinNodeStatus fermé (C4.1).
  for v in JoinNodeStatus:
    if $v == s:
      result = some(v)
      return
  result = none(JoinNodeStatus)

proc parseBranchOutcome*(s: string): Option[JoinBranchOutcome] =
  ## Parse strictement un JoinBranchOutcome fermé (C4.1).
  for v in JoinBranchOutcome:
    if $v == s:
      result = some(v)
      return
  result = none(JoinBranchOutcome)

proc parseNodeJoinConfig*(n: NodeDef): tuple[cfg: JoinConfig, err: Option[RuntimeError]] =
  ## Décode et valide joinPolicy et quorum depuis NodeDef.config (C7.1).
  var cfg = JoinConfig(policy: jpAllRequired, quorum: 0)
  template fail(c, m: string) =
    result = (cfg, some(makeError(ekValidation, c, m, n.id)))
    return
  if n.config.isNil or n.config.kind == JNull:
    result = (cfg, none(RuntimeError))
    return
  if n.config.kind != JObject:
    fail("errInvalidJoinConfig", "config must be object")
  if n.config.hasKey("joinPolicy"):
    let jp = n.config["joinPolicy"]
    if jp.kind != JString:
      fail("errInvalidJoinPolicy", "joinPolicy must be string")
    let opt = parseJoinPolicy(jp.getStr())
    if opt.isNone:
      fail("errUnknownJoinPolicy", "Unknown joinPolicy '" & jp.getStr() & "'")
    cfg.policy = opt.get()
  if n.config.hasKey("quorum"):
    let qn = n.config["quorum"]
    if qn.kind != JInt or qn.getBiggestInt() <= 0:
      fail("errInvalidJoinQuorum", "quorum must be integer > 0")
    cfg.quorum = int(qn.getBiggestInt())
  if cfg.policy == jpQuorum and not n.config.hasKey("quorum"):
    fail("errMissingJoinQuorum", "joinPolicy 'quorum' requires integer 'quorum' > 0")
  result = (cfg, none(RuntimeError))

proc incomingBranchProducers*(g: GraphDef, mergeId: NodeId): seq[NodeId] =
  ## Retourne les producteurs uniques entrants sur mergeId triés canoniquement (C7.1, R12).
  var res: seq[NodeId] = @[]
  for e in g.incomingEdges(mergeId):
    if not (e.fromNode in res):
      res.add(e.fromNode)
  sort(res)
  result = res

proc incomingJoinBranchCount*(g: GraphDef, mergeId: NodeId): int =
  ## Compte les branches productrices uniques entrantes sur un nœud ncMerge (C7.1).
  result = incomingBranchProducers(g, mergeId).len

proc validateJoinPolicies*(g: GraphDef): seq[ValidationIssue] =
  ## Valide statiquement toutes les politiques de jointure et bornes quorum (C7.1).
  var issues: seq[ValidationIssue] = @[]
  var nodes = g.nodes
  sort(nodes, proc(a, b: NodeDef): int = cmp(a.id, b.id))
  for n in nodes:
    let hasJ = not n.config.isNil and n.config.kind == JObject and
      (n.config.hasKey("joinPolicy") or n.config.hasKey("quorum"))
    if n.category == ncMerge or hasJ:
      let p = parseNodeJoinConfig(n)
      if p.err.isSome:
        let e = p.err.get()
        issues.add(makeIssue("C7.1", e.code, e.message, n.id))
      elif n.category == ncMerge and p.cfg.policy == jpQuorum:
        let bc = incomingJoinBranchCount(g, n.id)
        if p.cfg.quorum > bc:
          issues.add(makeIssue("C7.1", "errQuorumExceedsBranches",
            "quorum (" & $p.cfg.quorum & ") exceeds incoming branches (" & $bc & ")", n.id))
  result = issues

proc barrierReleaseThreshold*(g: GraphDef, ch: ChannelDef, expectedCount: int): int =
  ## Retourne 1 pour csBarrier ciblant jpFirstSuccess ou jpQuorum, sinon expectedCount (AC7.1, C7.2).
  if ch.semantics != csBarrier or expectedCount <= 1:
    result = expectedCount
    return
  var targets: seq[NodeId] = @[]
  for e in g.edges:
    if e.channelId == ch.id and e.kind != mkError and not e.isErrorEdge:
      if not (e.toNode in targets):
        targets.add(e.toNode)
  for tid in targets:
    let nOpt = g.findNode(tid)
    if nOpt.isSome and nOpt.get().category == ncMerge:
      let p = parseNodeJoinConfig(nOpt.get())
      if p.err.isNone and p.cfg.policy in {jpFirstSuccess, jpQuorum}:
        result = 1
        return
  result = expectedCount
