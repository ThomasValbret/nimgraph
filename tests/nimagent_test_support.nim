## Aides partagées des suites tests/test_nimagent_adapters*.nim (C12, C11.3).
import std/[json, options, strutils, tables, locks]
import core/[ids, types, runtime, accounting]
import channels/channels
import llm/[types as llmTypes, budget]
import tools/types as toolTypes
import roles/[loader, factories, accounting_bridge]
import adapters/[nimagent_ports, nimagent_tool_provider, nimagent_llm_client]

type
  Registry* = ref object  # double du registre nimFactory : coût par tentative
    lock*: Lock
    costEur*: Table[string, float]
    executed*: seq[string]
    cAsked*: seq[string]

proc nReg*(): Registry =
  ## Initialise un registre de test verrouillé.
  result = Registry(costEur: initTable[string, float]())
  initLock(result.lock)

proc keyStr*(k: LlmAttemptKey): string =
  ## Formate une clé de tentative LLM en chaîne canonique.
  result = k.runId & "/" & k.nodeId & "/" & k.branch & "/" & $k.attempt

proc regMicro*(r: Registry): int64 =
  ## Calcule le total en micro-USD enregistré dans le double.
  for _, c in r.costEur.pairs:
    let conv = eurToMicroUsd(c)
    doAssert conv.ok
    result = result + conv.microUsd

proc den*(k: NimagentDenialKind, sc, sub, rsn: string): Option[NimagentDenial] =
  ## Construit un refus NimagentDenial optionnel.
  result = some(NimagentDenial(kind: k, sourceCode: sc, subject: sub, reason: rsn))

proc mkSpec*(n, d, c: string, ro: bool): ToolSpec =
  ## Construit une spécification d'outil de test.
  result = ToolSpec(name: n, description: d, category: c, inputSchema: %*{"type": "object"}, readOnly: ro)

proc mkLdg*(): MemoryAccountingLedger =
  ## Crée un grand livre comptable mémoire plafonné à 50 USD.
  result = newMemoryAccountingLedger(some(50_000_000'i64))

const
  Am* = "agent-model"
  Uu* = "errNimagentUsageUnreported"
  Cu* = "errNimagentConfirmationUnavailable"
  De* = "doc_extract"
  Cd* = "errNimagentConfirmationDenied"

let gRoles* = (let c = loadRolesDir("roles"); doAssert c.ok; c.catalog.roles)

proc lc*(s: string): JsonNode =
  ## Construit une configuration minimale de nœud LLM.
  result = %*{"promptTemplate": "{{prompt}}", "outputSlot": s}

proc mkG*(id, p: string, ns: seq[NodeDef], es: seq[EdgeDef], ent = "start", s2 = "out"): GraphDef =
  ## Construit un GraphDef minimal pour les tests d'adaptateurs.
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion, id: id, entryNode: NodeId(ent), maxSteps: 12,
    slots: @[SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %p), SlotDecl(id: SlotId(s2), slotType: stString)],
    channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)], nodes: ns, edges: es
  )

proc nd*(id: string, c: NodeCategory, w = "", cfg = newJNull(), m = newJNull()): NodeDef =
  ## Construit un NodeDef avec fabrique par défaut selon la catégorie.
  let fid = if c == ncLlm: FactoryLlm elif c == ncSubgraph: FactorySubgraph else: ""
  result = NodeDef(
    id: NodeId(id), category: c, factoryId: fid, roleId: (if c == ncLlm: "developer" else: ""),
    writes: (if w.len > 0: @[SlotId(w)] else: @[]), config: cfg, meta: m
  )

proc sNd*(id = "start"): NodeDef =
  ## Construit un nœud ncStart.
  result = nd(id, ncStart)

proc eNn*(id = "end"): NodeDef =
  ## Construit un nœud ncEnd.
  result = nd(id, ncEnd)

proc gEd*(f, t: string, k = mkData): EdgeDef =
  ## Construit un EdgeDef sur le canal direct par défaut.
  result = EdgeDef(id: EdgeId(f & t), fromNode: NodeId(f), toNode: NodeId(t), kind: k,
    channelId: ChannelId("ch"), isErrorEdge: (k == mkError))

proc mTP*(reg: Registry): NimagentGatedToolPort =
  ## Construit un port d'outil gardé factice pour les tests.
  let sp = @[mkSpec("doc_search", "s", "doc", true), mkSpec(De, "e", "doc", false),
    mkSpec("web_fetch", "f", "web", true), mkSpec("web_search", "b", "web", true)]
  result = NimagentGatedToolPort(
    listTools: proc(): seq[ToolSpec] {.gcsafe.} = sp,
    hasTool: proc(n: string): bool {.gcsafe.} =
      for s in sp:
        if s.name == n:
          return true
      false,
    executionGate: proc(n: string, a: JsonNode, c: ConfirmationHook): NimagentToolOutcome {.gcsafe.} =
      if n == "web_search": raise newException(ValueError, "boom")
      if n == "web_fetch": return NimagentToolOutcome(denial: den(ndkMandate, "msOutOfScope", n, "no"))
      if n == De:
        acquire(reg.lock); reg.cAsked.add(n); release(reg.lock)
        if c.isNil: return NimagentToolOutcome(denial: den(ndkConfirmationUnavailable, "confirmation_required", n, "no host"))
        if not c(ConfirmationRequest(toolName: n, arguments: a, reason: "w")):
          return NimagentToolOutcome(denial: den(ndkConfirmationDenied, "user_denied", n, "denied"))
      acquire(reg.lock); reg.executed.add(n); release(reg.lock)
      NimagentToolOutcome(ok: true, output: %*{"hits": ["README.md"]}, meta: newJObject())
  )

proc mAP*(reg: Registry): NimagentAgentPort =
  ## Construit un port d'agent factice simulant réponses, blocages et timeouts.
  result = NimagentAgentPort(run: proc(req: NimagentRunRequest): NimagentRunOutcome {.gcsafe.} =
    let u = NimagentUsage(reported: true, inputTokens: 100, outputTokens: 50, costEur: some(0.015))
    if "BLOCK" in req.prompt: return NimagentRunOutcome(status: nrsBlocked, code: "inference_blocked", message: "refused")
    if "RAISE" in req.prompt: raise newException(ValueError, "exploded")
    if "TIMEOUT" in req.prompt: return NimagentRunOutcome(status: nrsFailed, outcomeUnknown: true, message: "timeout")
    if "NOUSAGE" in req.prompt: return NimagentRunOutcome(status: nrsCompleted, text: "ok")
    if "MANDATE" in req.prompt: return NimagentRunOutcome(status: nrsFailed, denial: den(ndkMandate, "msExpired", De, "exp"))
    if "CONFIRM" in req.prompt:
      if req.confirm.isNil or not req.confirm(ConfirmationRequest(toolName: De, arguments: %*{}, reason: "t")):
        return NimagentRunOutcome(status: nrsCompleted, denial: den(ndkConfirmationDenied, "user_denied", De, "denied"))
    let k = if req.attemptKey.isSome: keyStr(req.attemptKey.get()) else: "_nokey/" & $reg.costEur.len
    acquire(reg.lock); reg.costEur[k] = 0.015; release(reg.lock)
    NimagentRunOutcome(status: nrsCompleted, text: req.prompt, usage: u)
  )

proc llmReq*(p: string, nid = "n1", att = 0): LlmRequest =
  ## Construit une requête LLM avec attemptKey.
  result = LlmRequest(model: Am, messages: @[LlmMessage(role: lrUser, content: p)],
    attemptKey: some(LlmAttemptKey(runId: "r12", nodeId: nid, branch: "main", attempt: att)))

proc mkTp*(c: ConfirmationHook = nil): ToolProvider =
  ## Construit un ToolProvider adaptateur avec hook de confirmation optionnel.
  result = newNimagentToolProvider(mTP(nReg()), c)

proc mkCl*(a: NimagentAgentPort, p: Option[LlmAccountingPort] = none(LlmAccountingPort), m = Am): LlmClient =
  ## Construit un LlmClient adaptateur autour d'un NimagentAgentPort.
  result = newNimagentLlmClient(NimagentLlmConfig(agent: a, model: m, accountingPort: p))

proc cr*(): ChannelRouter {.gcsafe.} =
  ## Fabrique un ChannelRouter par défaut.
  result = newChannelRouter()

proc mkDeps*(reg: Registry, c: ConfirmationHook, sp: Option[LlmAccountingPort] = none(LlmAccountingPort)): RoleRuntimeDeps =
  ## Construit les dépendances runtime avec les ports adaptateurs de test.
  result = RoleRuntimeDeps(llmClient: mkCl(mAP(reg), sp), toolProvider: newNimagentToolProvider(mTP(reg), c),
    roles: gRoles, channelRouterFactory: cr)

proc mkE*(id, f, t, k: string): JsonNode =
  ## Construit une arête JSON brute de test.
  result = %*{"id": id, "from": f, "to": t, "kind": k, "semantics": "csDirect"}

proc eC*(f, t: string): JsonNode =
  ## Construit une arête JSON mkControl.
  result = mkE(f & t, f, t, "mkControl")

proc eD*(f, t: string): JsonNode =
  ## Construit une arête JSON mkData.
  result = mkE(f & t, f, t, "mkData")

proc nS*(id = "start"): JsonNode =
  ## Construit un nœud JSON ncStart.
  result = %*{"id": id, "category": "ncStart"}

proc nE*(id = "end"): JsonNode =
  ## Construit un nœud JSON ncEnd.
  result = %*{"id": id, "category": "ncEnd"}

proc mLN*(id, slot: string, m = %*{}): JsonNode =
  ## Construit un nœud JSON ncLlm de test.
  result = %*{"id": id, "category": "ncLlm", "roleId": "developer", "promptTemplate": "{{prompt}}", "outputSlot": slot, "meta": m}

proc runG*(deps: RoleRuntimeDeps, g: GraphDef, rid = "", sink: Option[AccountingSink] = none(AccountingSink),
           ev: EventSink = noopEventSink(), est: proc(c: NodeContext): int64 {.gcsafe.} = nil): RunResult =
  ## Exécute un GraphDef avec les adaptateurs configurés.
  result = runGraph(g, buildNodeRegistry(deps, g), RunConfig(runId: RunId(rid), channelRouter: some(cr()),
    accountingSink: sink, eventSink: ev, estimateMicroUsd: est))

proc codeLines*(p: string): string =
  ## Extrait les lignes non commentées d'un fichier source Nim.
  for l in readFile(p).splitLines():
    if not l.strip().startsWith("#"): result.add(l & "\n")

proc ec*(r: ToolResult): string =
  ## Retourne le code d'erreur méta d'un ToolResult.
  result = r.meta["errorCode"].getStr()

proc ak*(nid: string): AttemptId =
  ## Construit un AttemptId de test sur le run r12.
  result = toAttemptId(LlmAttemptKey(runId: "r12", nodeId: nid, branch: "main", attempt: 0))

let cT*: ConfirmationHook = proc(r: ConfirmationRequest): bool {.gcsafe.} = true
let cF*: ConfirmationHook = proc(r: ConfirmationRequest): bool {.gcsafe.} = false
