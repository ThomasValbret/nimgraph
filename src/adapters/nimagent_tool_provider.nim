## Adaptateur nimagentToolProvider : un registre d'outils nimagent derrière un ToolProvider, par la seule porte gardée (C12.1, C12.2, C12.3, C12.5, C12.6).
import std/[json, options, strutils]
import ../tools/types
import ./nimagent_ports

type
  NimagentToolOutcome* = object
    ok*: bool
    output*: JsonNode
    error*: string
    denial*: Option[NimagentDenial]
    meta*: JsonNode

  # C12.2 : unique point d'entrée = pipeline gardé de nimagent (core/execution.nim côté nimagent) ; aucun champ d'appel brut n'existe dans ce port
  NimagentGatedToolPort* = object
    listTools*: proc(): seq[ToolSpec] {.gcsafe.}
    hasTool*: proc(name: string): bool {.gcsafe.}
    executionGate*: proc(name: string, args: JsonNode, confirm: ConfirmationHook): NimagentToolOutcome {.gcsafe.}

proc typedToolErr(code, message: string, extra: JsonNode = nil): ToolResult =
  var meta = %*{"errorCode": code, "source": "nimagent"}
  if not extra.isNil and extra.kind == JObject:
    for k, v in extra.pairs:
      meta[k] = v
  result = toolErr(code & ": " & message, meta = meta)

proc mapOutcome(name: string, o: NimagentToolOutcome): ToolResult =
  if o.denial.isSome:
    if o.ok:
      result = typedToolErr("errNimagentInconsistentOutcome",
        "Tool '" & name & "' reported both success and denial")
      return
    let d = o.denial.get()
    result = typedToolErr(denialCode(d.kind), d.reason, %*{"denial": denialToJson(d)})
  elif o.ok:
    let meta = if o.meta.isNil or o.meta.kind != JObject: newJObject() else: o.meta
    result = toolOk(output = o.output, meta = meta)
  else:
    let msg = if o.error.len > 0: o.error else: "Tool '" & name & "' failed"
    result = typedToolErr("errNimagentToolFailed", msg)

proc newNimagentToolProvider*(port: NimagentGatedToolPort,
                              confirm: ConfirmationHook = nil): ToolProvider =
  ## Construit un ToolProvider adossé à la porte gardée nimagent ; la confirmation reste celle de l'hôte injecté (C12.1-C12.5).
  let capturedPort = port
  let hook = wrapConfirmation(confirm)
  result = ToolProvider(
    listTools: proc(): seq[ToolSpec] {.gcsafe.} =
      if capturedPort.listTools.isNil:
        result = @[]
      else:
        try:
          result = capturedPort.listTools()
        except CatchableError:
          result = @[]
    ,
    hasTool: proc(name: string): bool {.gcsafe.} =
      if capturedPort.hasTool.isNil:
        result = false
      else:
        try:
          result = capturedPort.hasTool(name)
        except CatchableError:
          result = false
    ,
    run: proc(name: string, args: JsonNode): ToolResult {.gcsafe.} =
      if capturedPort.executionGate.isNil or capturedPort.hasTool.isNil:
        result = typedToolErr("errNimagentNoGatedPort", "Gated nimagent port is not configured")
        return
      if name.strip().len == 0 or name.strip() != name:
        result = typedToolErr("errNimagentInvalidToolName", "Tool name must be non-empty and trimmed")
        return
      if args.isNil or args.kind != JObject:
        result = typedToolErr("errNimagentInvalidArguments",
          "Arguments for tool '" & name & "' must be a JSON object")
        return
      try:
        if not capturedPort.hasTool(name):
          result = typedToolErr("errNimagentUnknownTool", "Unknown nimagent tool: " & name)
          return
        result = mapOutcome(name, capturedPort.executionGate(name, args, hook))
      except CatchableError as e:
        result = typedToolErr("errNimagentPortException",
          "Gated port raised for tool '" & name & "': " & e.msg)
    ,
    registerTool: proc(spec: ToolSpec, fn: ToolFn) {.gcsafe.} =
      raise newException(ValueError,
        "errNimagentRegisterUnsupported: tools are registered in the nimagent registry, not via nimgraph (" &
        spec.name & ")")
  )
