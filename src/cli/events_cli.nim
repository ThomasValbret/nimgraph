## Aides CLI pour l'ouverture de flux NDJSON et l'inspection d'artefacts M8 (C4, C6, AC6.1-AC6.3, R37).
import std/[json, options, os, strutils]
import ../core/[ids, types, checkpoint, events]
import ../llm/keys
import ../roles/event_sink_bridge

type
  InspectM8Result* = object
    handled*: bool
    exitCode*: int
    stdoutText*: string
    stderrText*: string

proc isNdjsonPath*(path: string): bool =
  ## Indique si le chemin désigne un flux NDJSON par extension (.ndjson ou .jsonl).
  let low = path.strip().toLowerAscii()
  result = low.endsWith(".ndjson") or low.endsWith(".jsonl")

proc noopCloseSink() {.gcsafe.} =
  discard

proc openCliEventSink*(eventsPath: string, secrets: seq[string],
                       injectFault: string = ""):
    tuple[ok: bool, sink: EventSink, closeFn: proc() {.gcsafe.}, error: string] =
  ## Ouvre un EventSink NDJSON persistant ou retourne un puits neutre si non demandé (C6, AC6.3).
  let trimmed = eventsPath.strip()
  if trimmed.len == 0:
    result = (true, EventSink(), noopCloseSink, "")
    return
  let simSat = (injectFault == "event_sink_saturation")
  let res = newFileEventSink(
    path = trimmed,
    secrets = secrets,
    simulateSaturation = simSat
  )
  if not res.ok:
    result = (false, EventSink(), noopCloseSink, res.err)
    return
  result = (true, res.sink, res.closeFn, "")

proc redactInspectJson(node: JsonNode, secrets: openArray[string]): JsonNode =
  if node.isNil:
    result = newJNull()
    return
  case node.kind
  of JString:
    result = newJString(redactSecrets(node.getStr(), secrets))
  of JArray:
    var arr = newJArray()
    for it in node.items:
      arr.add(redactInspectJson(it, secrets))
    result = canonicalJson(arr)
  of JObject:
    var obj = newJObject()
    for k, v in node.pairs:
      obj[k] = redactInspectJson(v, secrets)
    result = canonicalJson(obj)
  else:
    result = cloneJson(node)

proc inspectArtifactM8*(artifactPath: string, jsonOutput: bool,
                        secrets: seq[string]): InspectM8Result =
  ## Inspecte un flux NDJSON versionné en mode fermé avec reconstruction de timeline (C6, AC6.1, AC6.2).
  if not isNdjsonPath(artifactPath):
    result = InspectM8Result(handled: false)
    return
  if not fileExists(artifactPath):
    result = InspectM8Result(
      handled: true,
      exitCode: 1,
      stderrText: redactSecrets("Artifact file not found: " & artifactPath, secrets)
    )
    return
  let ins = inspectNdjsonFile(artifactPath)
  if not ins.ok:
    let msg = if ins.error.isSome: ins.error.get().message else: "Invalid NDJSON event stream"
    result = InspectM8Result(
      handled: true,
      exitCode: 1,
      stderrText: redactSecrets(msg, secrets)
    )
    return
  let tl = ins.timeline
  let summary = "events=" & $tl.eventCount & " status=" & tl.status &
                " runId=" & $tl.runId & " llmCalls=" & $tl.llmCalls.len &
                " toolCalls=" & $tl.toolCalls.len & " errors=" & $tl.errors.len
  if jsonOutput:
    let payload = redactInspectJson(canonicalJson(%*{
      "artifact": "EventStream",
      "eventCount": tl.eventCount,
      "firstSeq": tl.firstSeq,
      "graphId": tl.graphId,
      "lastSeq": tl.lastSeq,
      "runId": $tl.runId,
      "schemaVersion": CurrentSchemaVersion,
      "status": tl.status,
      "summary": summary,
      "timeline": timelineToJson(tl)
    }), secrets)
    result = InspectM8Result(
      handled: true,
      exitCode: 0,
      stdoutText: toCanonicalJsonString(payload, prettyMode = true)
    )
    return
  result = InspectM8Result(
    handled: true,
    exitCode: 0,
    stdoutText: redactSecrets(
      "Artifact: EventStream schemaVersion=" & CurrentSchemaVersion & " " & summary,
      secrets
    )
  )

proc validateCheckpointDocForInspect*(doc: JsonNode): tuple[ok: bool, summary: string, error: string] =
  ## Valide strictement un document Checkpoint JSON lors de `orch inspect` (C4, I2).
  let cpRes = checkpointFromJson(doc)
  if cpRes.issue.isSome:
    result = (false, "", cpRes.issue.get().message)
    return
  let cp = cpRes.checkpoint
  let sumStr = "step=" & $cp.step & " completedNodes=" & $cp.completedNodes.len &
               " status=" & $cp.status & " unknownEffects=" & $cp.unknownEffects.len
  result = (true, sumStr, "")
