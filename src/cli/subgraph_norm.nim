## Normalisation CLI des sous-graphes imbriqués config.graph/subgraph et extraction récursive (C8, I2, R12).
import std/[json]
import ../core/[types, graph]

type
  SubgraphNormProc* = proc(raw: JsonNode, isSubgraph: bool): tuple[ok: bool, graph: GraphDef, error: string]

proc normalizeInlineSubgraphsOnContainer*(container: var JsonNode, nidStr: string,
                                          normFn: SubgraphNormProc): string =
  ## Normalise récursivement les champs inline 'subgraph' et 'graph' d'un objet config ou meta (C8).
  if container.isNil or container.kind != JObject:
    result = ""
    return
  for key in ["subgraph", "graph"]:
    if container.hasKey(key) and container[key].kind != JNull:
      if container[key].kind != JObject:
        result = "Invalid inline subgraph on '" & nidStr & "': " & key & " must be a JSON object"
        return
      let subNorm = normFn(container[key], true)
      if not subNorm.ok:
        result = "Invalid inline subgraph on '" & nidStr & "': " & subNorm.error
        return
      container[key] = graphToJson(subNorm.graph)
  result = ""

proc getInlineSubgraphJson*(n: NodeDef): tuple[present: bool, node: JsonNode] =
  ## Extrait le sous-graphe inline depuis config.graph/subgraph ou meta.graph/subgraph (C8).
  for src in [n.config, n.meta]:
    if not src.isNil and src.kind == JObject:
      for key in ["graph", "subgraph"]:
        if src.hasKey(key) and src[key].kind != JNull:
          result = (true, src[key])
          return
  result = (false, nil)
