## Aides partagées des suites tests/test_payload_*.nim (C1, C11.3).
import std/[json, options, os]
import core/[ids, types, runtime]
import channels/channels
import llm/[types as llmTypes, mock, replay]
import tools/provider
import roles/[loader, factories]

proc makeTempWs*(tag: string): string =
  ## Crée un répertoire temporaire vierge contenant un README.md minimal.
  let base = getTempDir() / ("nimgraph_test_payload_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  writeFile(base / "README.md", "# nimgraph test doc\n\nnimgraph payload contract test.\n")
  result = base

proc makeOfflineDeps*(ws: string): RoleRuntimeDeps =
  ## Construit les dépendances runtime hors-ligne sur mock-model.
  let catRes = loadRolesDir("roles")
  doAssert catRes.ok
  result = RoleRuntimeDeps(
    llmClient: newEchoMockClient("mock-model"),
    toolProvider: defaultToolProvider(ws),
    roles: catRes.catalog.roles,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )

proc buildReplayClientFromMotif*(g: GraphDef, deps: RoleRuntimeDeps): LlmClient =
  ## Enregistre un run sur motif et construit un client ReplayLlmClient séquentiel.
  var entries: seq[ReplayEntry] = @[]
  var counter = 0
  let spyClient = LlmClient(
    kind: lpMock,
    model: "mock-model",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      let innerRes = deps.llmClient.generate(req)
      if innerRes.ok:
        counter = counter + 1
        entries.add(ReplayEntry(
          requestKey: "motif-req-" & $counter,
          model: innerRes.response.model,
          response: innerRes.response,
          chunks: @[]
        ))
      result = innerRes,
    generateStream: deps.llmClient.generateStream
  )
  var spyDeps = deps
  spyDeps.llmClient = spyClient
  let runRes = runGraph(g, buildNodeRegistry(spyDeps, g), RunConfig(
    runId: RunId("rec-" & g.id),
    channelRouter: some(newChannelRouter())
  ))
  doAssert runRes.status == rsCompleted
  let repRes = newReplayLlmClient(ReplayTrace(schemaVersion: CurrentLlmSchemaVersion, entries: entries), rmSequential)
  doAssert repRes.ok
  result = repRes.client

proc makeBadContractInjector*(capEdge: EdgeDef, vLabel: string, payloadStr: string): NodeRunner =
  ## Construit un nœud injectant une enveloppe hors contrat sur une arête donnée.
  result = NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
    result = NodeOutcome(outbound: @[Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: "bad-" & vLabel,
      kind: capEdge.kind,
      channelId: capEdge.channelId,
      fromNode: ctx.node.id,
      toNode: some(capEdge.toNode),
      payload: parseJson(payloadStr)
    )])
  )
