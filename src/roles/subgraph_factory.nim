## Fabrique sans état pour les nœuds ncSubgraph avec isolement et portée budgétaire (C11.2, C8, SPEC 9).
import std/[json, options, locks]
import ../core/[types, runtime]
import ./[subgraph_iso, factory_isolation, factory_common]

type
  BuildSubgraphRegistryFn* = proc(depsPtr: ptr RoleDepsBoxObj, childDepth: int, graph: GraphDef): NodeRegistry {.gcsafe.}

proc executeSubgraphNode*(depsPtr: ptr RoleDepsBoxObj, currentDepth: int,
                          nodeEdges: seq[EdgeDef], ctx: NodeContext,
                          buildChildReg: BuildSubgraphRegistryFn): NodeOutcome {.gcsafe.} =
  ## Exécute un nœud ncSubgraph isolé via subgraph_iso avec construction de registre enfant (C8, SPEC 9).
  var thawedRoles: seq[RoleSpec] = @[]
  let needBudgetEst = (not ctx.accounting.reserve.isNil) or
    (not ctx.node.config.isNil and ctx.node.config.kind == JObject and
     (ctx.node.config.hasKey("allowBudgetOverrun") or ctx.node.config.hasKey("maxBudgetEur")))
  if needBudgetEst:
    thawedRoles = newSeq[RoleSpec](depsPtr[].roles.len)
    for i in 0 ..< depsPtr[].roles.len:
      thawedRoles[i] = thawRoleForEstimate(depsPtr[].roles[i])
  let execDeps = SubgraphExecDeps(
    maxSubgraphDepth: depsPtr[].maxSubgraphDepth,
    strictErrorPaths: depsPtr[].strictErrorPaths,
    roles: thawedRoles,
    defaultModel: depsPtr[].llmClient.model,
    subgraphs: @[],
    lookupSubgraph: proc(subId: string): Option[GraphDef] {.gcsafe.} =
      for i in 0 ..< depsPtr[].subgraphs.len:
        if depsPtr[].subgraphs[i].id == subId:
          result = some(thawGraph(depsPtr[].subgraphs[i].graph))
          return
      result = none(GraphDef)
    ,
    acquireRouter: proc(): Option[ChannelRouter] {.gcsafe.} =
      var routerOpt = none(ChannelRouter)
      acquire(depsPtr[].routerLock.lock)
      try:
        if not depsPtr[].channelRouterFactory.isNil:
          routerOpt = some(depsPtr[].channelRouterFactory())
      finally:
        release(depsPtr[].routerLock.lock)
      result = routerOpt
    ,
    buildChildRegistry: proc(childDepth: int, g: GraphDef): NodeRegistry {.gcsafe.} =
      if buildChildReg.isNil:
        result = @[]
      else:
        result = buildChildReg(depsPtr, childDepth, g)
  )
  result = executeSubgraphNodeIso(execDeps, currentDepth, nodeEdges, ctx)

proc makeSubgraphRunnerWithBuilder*(deps: RoleRuntimeDeps, edges: seq[EdgeDef],
                                    buildChildReg: BuildSubgraphRegistryFn): NodeRunner =
  ## Construit un NodeRunner ncSubgraph en injectant le constructeur de registre enfant.
  let depsBox = newDepsBox(deps)
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeSubgraphNode(addr depsBox[], depsBox.subgraphDepth, nodeEdges, ctx, buildChildReg)
  )

proc makeSubgraphRunnerWithMap*(depsBox: RoleDepsBox, mapBox: EdgeLookupBox,
                               buildChildReg: BuildSubgraphRegistryFn): NodeRunner =
  ## Construit un NodeRunner ncSubgraph indexé par EdgeLookupBox.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeSubgraphNode(addr depsBox[], depsBox.subgraphDepth, nodeEdges, ctx, buildChildReg)
  )

proc makeSubgraphRunnerWithPtr*(depsPtr: ptr RoleDepsBoxObj, depth: int,
                               mapBox: EdgeLookupBox,
                               buildChildReg: BuildSubgraphRegistryFn): NodeRunner =
  ## Construit un NodeRunner ncSubgraph pour exécution imbriquée sur pointeur RoleDepsBoxObj.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeSubgraphNode(depsPtr, depth, nodeEdges, ctx, buildChildReg)
  )
