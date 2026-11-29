## Ports nimgraph-natifs décrivant un agent et un registre d'outils nimagent, sans importer nimagent (C12.1, C12.6, I1, D7).
import std/[json, options]

type
  NimagentDenialKind* = enum
    ndkMandate = "mandate"
    ndkSecurity = "security"
    ndkConfirmationDenied = "confirmation_denied"
    ndkConfirmationUnavailable = "confirmation_unavailable"
    ndkValidation = "validation"

  NimagentDenial* = object
    kind*: NimagentDenialKind
    sourceCode*: string  ## code propre à nimagent, conservé tel quel dans meta
    subject*: string
    reason*: string

  NimagentUsage* = object
    reported*: bool      ## absence de rapport distincte d'un zéro rapporté (C5.2)
    inputTokens*: int64
    outputTokens*: int64
    costEur*: Option[float]

  ConfirmationRequest* = object
    toolName*: string
    arguments*: JsonNode
    reason*: string

  # C12.3, C9.4 : closure injectée par l'hôte ; nil = confirmation indisponible
  ConfirmationHook* = proc(req: ConfirmationRequest): bool {.gcsafe.}

proc denialCode*(kind: NimagentDenialKind): string =
  ## Retourne le code d'erreur typé nimgraph associé à un refus structuré (C12.5).
  case kind
  of ndkMandate: result = "errNimagentMandateDenied"
  of ndkSecurity: result = "errNimagentSecurityDenied"
  of ndkConfirmationDenied: result = "errNimagentConfirmationDenied"
  of ndkConfirmationUnavailable: result = "errNimagentConfirmationUnavailable"
  of ndkValidation: result = "errNimagentValidationDenied"

proc denialToJson*(d: NimagentDenial): JsonNode =
  ## Sérialise un refus structuré en JSON déterministe pour les méta d'erreur (C12.5, R12).
  result = %*{
    "denied": true,
    "kind": $d.kind,
    "code": denialCode(d.kind),
    "sourceCode": d.sourceCode,
    "subject": d.subject,
    "reason": d.reason
  }

proc safeConfirm*(hook: ConfirmationHook, req: ConfirmationRequest): Option[bool] =
  ## Appelle le rappel hôte sans laisser fuir d'exception ; none = indisponible ou en échec (échec fermé, D6, I9).
  if hook.isNil:
    result = none(bool)
    return
  try:
    result = some(hook(req))
  except CatchableError:
    result = none(bool)

proc wrapConfirmation*(hook: ConfirmationHook): ConfirmationHook =
  ## Enveloppe le rappel hôte : une exception devient un refus, jamais une approbation ni une fuite (C12.3, I9).
  if hook.isNil:
    result = nil
    return
  let captured = hook
  result = proc(req: ConfirmationRequest): bool {.gcsafe.} =
    let r = safeConfirm(captured, req)
    result = r.isSome and r.get()
