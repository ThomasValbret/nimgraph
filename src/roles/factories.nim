## Façade d'assemblage des fabriques sans état de nœuds (C11.2, I4, R31, SPEC 5.4, SPEC 9).
import std/[json, options, tables]
import ../core/[types, runtime]
import ./[factory_isolation, factory_common, llm_factory, tool_factory, router_factory, subgraph_factory, speech_emit]

export factory_isolation, factory_common, llm_factory, tool_factory, router_factory, subgraph_factory, speech_emit

proc makeStartRunner*(edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncStart émettant sur les arêtes sortantes.
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      let outEnvs = buildNonErrorOutbound(
        ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, newJObject()
      )
      result = NodeOutcome(outbound: outEnvs)
  )

proc makeStartRunnerWithMap*(mapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner ncStart indexé par EdgeLookupBox.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      let outEnvs = buildNonErrorOutbound(
        ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, newJObject()
      )
      result = NodeOutcome(outbound: outEnvs)
  )

proc makeEndRunner*(): NodeRunner =
  ## Construit un NodeRunner sans état pour ncEnd.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      discard ctx
      result = NodeOutcome()
  )

proc assembleRegistry(startRunner, endRunner, llmRunner, toolRunner,
                      routerRunner, mergeRunner, subgraphRunner,
                      speechEmitRunner: NodeRunner): NodeRegistry =
  result = @[
    (FactoryStart, startRunner),
    (FactoryEnd, endRunner),
    (FactoryLlm, llmRunner),
    (FactoryTool, toolRunner),
    (FactoryRouter, routerRunner),
    (FactoryMerge, mergeRunner),
    (FactorySubgraph, subgraphRunner),
    (FactorySpeechEmit, speechEmitRunner),
    ("role.llm", llmRunner),
    ("role.tool", toolRunner),
    ("role.router", routerRunner),
    ("role.merge", mergeRunner),
    ("role.subgraph", subgraphRunner),
    ("role.speech_emit", speechEmitRunner),
    ("ncStart", startRunner),
    ("ncEnd", endRunner),
    ("ncLlm", llmRunner),
    ("ncTool", toolRunner),
    ("ncRouter", routerRunner),
    ("ncMerge", mergeRunner),
    ("ncSubgraph", subgraphRunner)
  ]

proc buildSubgraphRegistry(depsPtr: ptr RoleDepsBoxObj, childDepth: int, graph: GraphDef): NodeRegistry {.gcsafe.} =
  let mapBox = newEdgeLookupBox(buildEdgeLookup(graph))
  let inMapBox = newEdgeLookupBox(buildIncomingEdgeLookup(graph))
  let startRunner = makeStartRunnerWithMap(mapBox)
  let endRunner = makeEndRunner()
  let llmRunner = makeLlmRunnerWithPtr(depsPtr, mapBox)
  var toolRunner = makeToolRunnerWithPtr(depsPtr, mapBox)
  if not depsPtr[].toolRunnerWrapper.isNil:
    toolRunner = depsPtr[].toolRunnerWrapper(toolRunner)
  let routerRunner = makeRouterRunnerWithMap(mapBox, inMapBox)
  let mergeRunner = makeMergeRunnerWithMap(mapBox, inMapBox)
  let speechEmitRunner = makeSpeechEmitRunnerWithMap(mapBox)
  let subgraphRunner = makeSubgraphRunnerWithPtr(depsPtr, childDepth, mapBox, buildSubgraphRegistry)
  result = assembleRegistry(startRunner, endRunner, llmRunner, toolRunner,
                            routerRunner, mergeRunner, subgraphRunner, speechEmitRunner)

proc makeSubgraphRunner*(deps: RoleRuntimeDeps, edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncSubgraph (SPEC 9, D6, V1-V8).
  result = makeSubgraphRunnerWithBuilder(deps, edges, buildSubgraphRegistry)

proc buildNodeRegistry*(deps: RoleRuntimeDeps, graph: Option[GraphDef] = none(GraphDef)): NodeRegistry {.gcsafe.} =
  ## Construit le registre complet des NodeRunner pour les 7 catégories de nœuds (I4, R31).
  let depsBox = newDepsBox(deps)
  let edgeMap = if graph.isSome: buildEdgeLookup(graph.get())
                else: initOrderedTable[string, seq[SerializedEdge]]()
  let inEdgeMap = if graph.isSome: buildIncomingEdgeLookup(graph.get())
                  else: initOrderedTable[string, seq[SerializedEdge]]()
  let mapBox = newEdgeLookupBox(edgeMap)
  let inMapBox = newEdgeLookupBox(inEdgeMap)
  let startRunner = makeStartRunnerWithMap(mapBox)
  let endRunner = makeEndRunner()
  let llmRunner = makeLlmRunnerWithMap(depsBox, mapBox)
  var toolRunner = makeToolRunnerWithMap(depsBox, mapBox)
  if not depsBox.toolRunnerWrapper.isNil:
    toolRunner = depsBox.toolRunnerWrapper(toolRunner)
  let routerRunner = makeRouterRunnerWithMap(mapBox, inMapBox)
  let mergeRunner = makeMergeRunnerWithMap(mapBox, inMapBox)
  let speechEmitRunner = makeSpeechEmitRunnerWithMap(mapBox)
  let subgraphRunner = makeSubgraphRunnerWithMap(depsBox, mapBox, buildSubgraphRegistry)
  result = assembleRegistry(startRunner, endRunner, llmRunner, toolRunner,
                            routerRunner, mergeRunner, subgraphRunner, speechEmitRunner)

proc buildNodeRegistry*(deps: RoleRuntimeDeps, graph: GraphDef): NodeRegistry =
  ## Surcharge construisant le registre des NodeRunner à partir d'un GraphDef (I4, R31).
  result = buildNodeRegistry(deps, some(graph))
