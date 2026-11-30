## Aides partagées des suites tests/test_m8_*.nim (C4, C5, C6, C11.3).
import std/[json, options, atomics]
import core/[ids, types, state, accounting, runtime]
import channels/channels
import llm/[types as llmTypes, mock]
import tools/provider
import roles/factories

proc sl*(id: string, t: SlotType = stString, def: JsonNode = nil): SlotDecl =
  ## Construit un SlotDecl de test.
  result = SlotDecl(id: SlotId(id), slotType: t, defaultValue: def)

proc ch*(id: string, sem: ChannelSemantics): ChannelDef =
  ## Construit un ChannelDef de test à capacité 16.
  result = ChannelDef(id: ChannelId(id), semantics: sem, capacity: 16)

proc cr*(): Option[ChannelRouter] =
  ## Instancie un ChannelRouter optionnel par défaut.
  result = some(newChannelRouter())

proc mkDeps*(c: LlmClient, r: seq[RoleSpec], tp = newToolProvider()): RoleRuntimeDeps =
  ## Construit les dépendances runtime de rôles.
  result = RoleRuntimeDeps(llmClient: c, toolProvider: tp, roles: r)

proc mkReg*(c: LlmClient, r: seq[RoleSpec], g: GraphDef, tp = newToolProvider()): NodeRegistry =
  ## Construit le registre de nœuds pour un graphe et un client LLM.
  result = buildNodeRegistry(mkDeps(c, r, tp), g)

proc stStr*(r: RunResult): string =
  ## Sérialise canoniquement l'état final d'un RunResult.
  result = toCanonicalJsonString(stateToJson(r.finalState))

proc mkLed*(c = 1_000_000'i64): MemoryAccountingLedger =
  ## Crée un grand livre comptable mémoire de test.
  result = newMemoryAccountingLedger(some(c))

proc ed*(id, fr, to, cid: string, k: MessageKind = mkData): EdgeDef =
  ## Construit une arête EdgeDef de test.
  result = EdgeDef(id: EdgeId(id), fromNode: NodeId(fr), toNode: NodeId(to), kind: k, channelId: ChannelId(cid))

proc nd*(id: string, cat: NodeCategory, fac = "", role = "", tool = "",
         rd: seq[string] = @[], wr: seq[string] = @[], cfg: JsonNode = nil): NodeDef =
  ## Construit un nœud NodeDef de test.
  var rs, ws: seq[SlotId] = @[]
  for x in rd: rs.add(SlotId(x))
  for x in wr: ws.add(SlotId(x))
  result = NodeDef(id: NodeId(id), category: cat, factoryId: fac, roleId: role, toolName: tool,
    reads: rs, writes: ws, config: cfg)

proc makeSeqLlmGraph*(): GraphDef =
  ## Construit un graphe séquentiel à trois nœuds LLM.
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion, id: "m8_seq_llm", name: "M8 Sequential LLM",
    entryNode: NodeId("start"), maxSteps: 16, conflictPolicy: cpFailClosed,
    slots: @[sl("prompt", def = %"hello m8"), sl("s1"), sl("s2"), sl("s3")],
    channels: @[ch("ch_dir", csDirect)],
    nodes: @[
      nd("start", ncStart),
      nd("n1", ncLlm, FactoryLlm, "architect", wr = @["s1"], cfg = %*{"promptTemplate": "1:{{prompt}}", "outputSlot": "s1"}),
      nd("n2", ncLlm, FactoryLlm, "developer", wr = @["s2"], cfg = %*{"promptTemplate": "2:{{slot:s1}}", "outputSlot": "s2"}),
      nd("n3", ncLlm, FactoryLlm, "reviewer", wr = @["s3"], cfg = %*{"promptTemplate": "3:{{slot:s2}}", "outputSlot": "s3"}),
      nd("finish", ncEnd)
    ],
    edges: @[
      ed("e1", "start", "n1", "ch_dir", mkControl), ed("e2", "n1", "n2", "ch_dir"),
      ed("e3", "n2", "n3", "ch_dir"), ed("e4", "n3", "finish", "ch_dir", mkControl)
    ]
  )

proc makeCountingClient*(counter: ptr Atomic[int], failTimeout: bool = false): LlmClient =
  ## Construit un client LLM factice comptant les appels et simulant optionnellement un timeout.
  let inner = newEchoMockClient("mock-model")
  let cnt = counter
  result = LlmClient(
    kind: lpMock, model: "mock-model",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      discard cnt[].fetchAdd(1, moRelaxed)
      if failTimeout:
        result = llmErr(makeLlmError(lekTimeout, "errMockPostSendTimeout", "post-send timeout", retryable = false))
      else:
        result = inner.generate(req)
  )
