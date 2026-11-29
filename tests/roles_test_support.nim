## Aides partagées des suites tests/test_roles_*.nim (C11.3, C11.4).
import std/[json, options, os]
import core/[ids, types]
import llm/types as llmTypes
import roles/roles

proc makeTempWorkspace*(tag: string): string =
  ## Crée un répertoire temporaire vierge propre au processus de test.
  let base = getTempDir() / ("nimgraph_test_roles_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc makeSimpleLlmGraph*(id: string, roleId: string, promptTemplate: string,
                         addErrorEdge: bool = false): GraphDef =
  ## Construit un graphe LLM minimal avec arête d'erreur optionnelle.
  var nodes = @[
    NodeDef(id: NodeId("start"), category: ncStart),
    NodeDef(
      id: NodeId("llm_node"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: roleId,
      reads: @[SlotId("prompt"), SlotId("extra")],
      writes: @[SlotId("answer")],
      config: %*{"promptTemplate": promptTemplate, "outputSlot": "answer"}
    ),
    NodeDef(id: NodeId("end"), category: ncEnd)
  ]
  var edges = @[
    EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("llm_node"), kind: mkControl, channelId: ChannelId("ch")),
    EdgeDef(id: EdgeId("e2"), fromNode: NodeId("llm_node"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
  ]
  if addErrorEdge:
    nodes.add(NodeDef(id: NodeId("err_end"), category: ncEnd))
    edges.add(EdgeDef(
      id: EdgeId("e_err"),
      fromNode: NodeId("llm_node"),
      toNode: NodeId("err_end"),
      kind: mkError,
      channelId: ChannelId("ch"),
      isErrorEdge: true
    ))
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: id,
    entryNode: NodeId("start"),
    maxSteps: 10,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"hello"),
      SlotDecl(id: SlotId("extra"), slotType: stJsonObject, defaultValue: %*{"b": 2, "a": 1}),
      SlotDecl(id: SlotId("answer"), slotType: stString)
    ],
    channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
    nodes: nodes,
    edges: edges
  )

type
  SpyState* = ref object
    tools*: seq[string]
    sawTemp*: bool

proc makeSpyClient*(spy: SpyState): LlmClient =
  ## Construit un client LLM espion capturant les outils et la température.
  let s = spy
  result = LlmClient(
    kind: lpMock,
    model: "mock-model",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      var names: seq[string] = @[]
      for t in req.tools:
        names.add(t.name)
      s.tools = names
      s.sawTemp = req.temperature.isSome
      result = llmOk(LlmResponse(
        model: req.model,
        content: "reply:" & req.messages[0].content,
        finishReason: "stop",
        usage: LlmUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15, estimatedCostEur: 0.001)
      )),
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      if not onChunk.isNil:
        onChunk("")
      result = llmErr(makeLlmError(lekProvider, "unused", "unused"))
  )
