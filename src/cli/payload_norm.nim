## Normalisation CLI des contrats de charge utile optionnels sur nœuds et arêtes (C1.1, AC1.4).
import std/[json, options]
import ../core/[types, payload]

proc parseOptionalPayloadContract*(item: JsonNode,
                                   contextLabel: string): tuple[ok: bool, contract: Option[PayloadContract], error: string] =
  ## Parse le champ optionnel payloadContract d'un nœud ou d'une arête en mode fermé (AC1.4).
  let decRes = decodeOptionalPayloadContract(item)
  if not decRes.ok:
    result = (false, none(PayloadContract),
      contextLabel & " invalid payloadContract (" & decRes.code & "): " & decRes.message)
    return
  result = (true, decRes.contract, "")
