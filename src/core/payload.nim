## Validation RuntimeError des contrats sémantiques de charge utile (C1, AC1.1-AC1.4).
import std/[json, options]
import ./[ids, types, payload_schema]

export payload_schema

proc validatePayload*(c: PayloadContract, payload: JsonNode): Option[RuntimeError] =
  ## Valide purement et déterministement une charge contre un PayloadContract (SPEC2 C1, AC1.3).
  let chk = checkPayload(c, payload)
  if chk.isNone:
    result = none(RuntimeError)
    return
  let e = chk.get()
  result = some(makeError(ekContract, e.code, e.message))

proc validatePayloadWithContext*(c: PayloadContract, payload: JsonNode,
                                 nodeId: NodeId = NodeId(""), step: int = 0,
                                 edgeId: EdgeId = EdgeId(""),
                                 env: Option[Envelope] = none(Envelope)): Option[RuntimeError] =
  ## Valide une charge utile en attachant le contexte et en préservant l'enveloppe rejetée (C1.2).
  let chk = checkPayload(c, payload)
  if chk.isNone:
    result = none(RuntimeError)
    return
  let e = chk.get()
  var metaObj = newJObject()
  if not edgeId.isEmpty():
    metaObj["edgeId"] = edgeId.toJson()
  if env.isSome:
    metaObj["envelope"] = envelopeToJson(env.get())
  metaObj["reason"] = %e.message
  result = some(makeError(ekContract, e.code, e.message, nodeId, step, meta = canonicalJson(metaObj)))

proc checkContractMeta*(c: PayloadContract, nodeId: NodeId = NodeId(""),
                        edgeId: EdgeId = EdgeId("")): Option[ValidationIssue] =
  ## Vérifie la cohérence structurelle d'un PayloadContract pour la validation statique (C1.1, AC1.4).
  if not c.meta.isNil and not (c.meta.kind in {JNull, JObject}):
    result = some(makeIssue("C1.1", "errMalformedPayloadContract",
      "PayloadContract.meta must be a JSON object or null", nodeId, edgeId))
    return
  let vErr = validatePayloadNode(c.root, "$")
  if vErr.isSome:
    let e = vErr.get()
    result = some(makeIssue("C1.1", e.code, e.message, nodeId, edgeId))
    return
  result = none(ValidationIssue)

proc validateEdgesPayload*(edges: seq[EdgeDef], env: Envelope): Option[RuntimeError] =
  ## Valide la charge d'une enveloppe contre les contrats déclarés sur les arêtes correspondantes (C1.2).
  for e in edges:
    if e.payloadContract.isSome:
      let pErr = validatePayloadWithContext(e.payloadContract.get(), env.payload,
        env.fromNode, env.step, e.id, some(env))
      if pErr.isSome:
        result = pErr
        return
  result = none(RuntimeError)
