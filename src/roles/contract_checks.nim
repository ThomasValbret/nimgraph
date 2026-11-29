## Contrôles des contrats de charge utile pour les rôles LLM, nœuds consommateurs et sérialisation inter-threads (C1.3, C1.4, AC1.2).
import std/[json, options]
import ../core/[ids, types, payload]

proc freezePayloadContract*(c: Option[PayloadContract]): string =
  ## Sérialise optionnellement un PayloadContract en chaîne JSON canonique pour isolement inter-threads.
  if c.isNone:
    result = ""
  else:
    result = toCanonicalJsonString(payloadContractToJson(c.get()))

proc thawPayloadContract*(s: string): Option[PayloadContract] =
  ## Désérialise un PayloadContract figé en chaîne JSON canonique.
  if s.len == 0:
    result = none(PayloadContract)
    return
  try:
    let node = parseJson(s)
    let res = payloadContractFromJson(node)
    if res.ok:
      result = some(res.contract)
    else:
      result = none(PayloadContract)
  except CatchableError:
    result = none(PayloadContract)

proc validateRoleOutputContract*(roleContract: Option[PayloadContract],
                                 nodeContract: Option[PayloadContract],
                                 outPayload: JsonNode, nid: NodeId,
                                 step: int, roleId: string): Option[RuntimeError] =
  ## Valide la sortie d'un nœud LLM contre RoleSpec.outputContract et NodeDef.payloadContract avant émission (C1.4, AC1.2).
  if roleContract.isSome:
    let chk = checkPayload(roleContract.get(), outPayload)
    if chk.isSome:
      let e = chk.get()
      let meta = canonicalJson(%*{
        "envelopePayload": canonicalJson(outPayload),
        "reason": e.message,
        "roleId": roleId
      })
      result = some(makeError(ekContract, e.code,
        "Role '" & roleId & "' outputContract violation: " & e.message, nid, step, meta = meta))
      return
  if nodeContract.isSome:
    let chk = checkPayload(nodeContract.get(), outPayload)
    if chk.isSome:
      let e = chk.get()
      let meta = canonicalJson(%*{
        "envelopePayload": canonicalJson(outPayload),
        "reason": e.message,
        "roleId": roleId
      })
      result = some(makeError(ekContract, e.code,
        "Node '" & $nid & "' payloadContract violation: " & e.message, nid, step, meta = meta))
      return
  result = none(RuntimeError)

proc validateInboxContracts*(inEdges: seq[EdgeDef], inbox: seq[Envelope],
                             nid: NodeId, step: int): Option[RuntimeError] =
  ## Valide les enveloppes entrantes d'un nœud consommateur contre les contrats des arêtes entrantes (C1.3).
  if inEdges.len == 0 or inbox.len == 0:
    result = none(RuntimeError)
    return
  for env in inbox:
    for e in inEdges:
      if e.fromNode == env.fromNode and e.channelId == env.channelId and e.kind == env.kind:
        if env.toNode.isNone or e.toNode == env.toNode.get():
          if e.payloadContract.isSome:
            let pErr = validatePayloadWithContext(
              e.payloadContract.get(), env.payload, nid, step, e.id, some(env)
            )
            if pErr.isSome:
              result = pErr
              return
  result = none(RuntimeError)
