## Aides partagées des suites tests/test_m9_*.nim (C7, C8, C11.3).
import std/[json, options, os]
import ../src/core/[ids, types, state, runtime]
import ../src/channels/channels
import ../src/llm/mock
import ../src/tools/provider
import ../src/roles/[subgraph_iso, factories]

proc makeWs*(tag: string): string =
  ## Crée un répertoire temporaire vierge pour les tests d'intégration M9.
  let d = getTempDir() / ("nimgraph_m9_int_" & tag & "_" & $getCurrentProcessId())
  if dirExists(d): removeDir(d)
  createDir(d)
  result = d

proc mkSlot*(id: string, st: SlotType = stString, def: JsonNode = newJNull()): SlotDecl =
  ## Construit un SlotDecl de test.
  result = SlotDecl(id: SlotId(id), slotType: st, defaultValue: def)

proc mkEnv*(id, fn, tn, ch: string, k: MessageKind, p: JsonNode): Envelope =
  ## Construit une enveloppe de test.
  result = Envelope(
    schemaVersion: CurrentSchemaVersion, id: id, kind: k,
    channelId: ChannelId(ch), fromNode: NodeId(fn), toNode: some(NodeId(tn)),
    step: 1, payload: p, meta: newJNull()
  )

proc runDirectIsoFail*(ws: string, roles: seq[RoleSpec], snap: State, failNode: NodeDef): NodeOutcome =
  ## Exécute directement un nœud sous-graphe isolé destiné à échouer.
  let d = RoleRuntimeDeps(
    llmClient: newEchoMockClient("mock-model"),
    toolProvider: defaultToolProvider(ws),
    roles: roles,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )
  result = executeSubgraphNodeIso(
    SubgraphExecDeps(
      maxSubgraphDepth: 4, roles: roles, defaultModel: "mock-model",
      acquireRouter: proc(): Option[ChannelRouter] {.gcsafe.} = some(newChannelRouter()),
      buildChildRegistry: proc(depth: int, g: GraphDef): NodeRegistry {.gcsafe.} =
        buildNodeRegistry(d, g)
    ),
    0, @[], NodeContext(runId: RunId("iso-fail"), step: 1, node: failNode, stateSnapshot: snap)
  )
