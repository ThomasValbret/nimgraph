## Points de fragilité C4.4, digest de graphe et conversion d'erreurs de reprise (C4.4, C8, R12).
import std/[strutils, options]
import ./[ids, types, graph]

type
  FragilityPoint* = enum
    fpNone = ""
    fpPreBarrier = "pre_barrier"
    fpPostBarrier = "post_barrier"
    fpPrePublish = "pre_publish"
    fpPostPublish = "post_publish"
    fpPreCheckpoint = "pre_checkpoint"
    fpPostCheckpoint = "post_checkpoint"

proc parseFragilityPoint*(s: string): Option[FragilityPoint] =
  ## Parse strictement un nom de point de fragilité C4.4.
  case s
  of "": result = some(fpNone)
  of "pre_barrier": result = some(fpPreBarrier)
  of "post_barrier": result = some(fpPostBarrier)
  of "pre_publish": result = some(fpPrePublish)
  of "post_publish": result = some(fpPostPublish)
  of "pre_checkpoint": result = some(fpPreCheckpoint)
  of "post_checkpoint": result = some(fpPostCheckpoint)
  else: result = none(FragilityPoint)

proc shouldInterruptAtImpl(interruptAt: string, point: string, step: int,
                           hasExecutableWork: bool, activeNodes: seq[NodeId]): bool =
  if interruptAt.len == 0 or not hasExecutableWork or step < 0:
    result = false
    return
  let parsed = parseFragilityPoint(point)
  if parsed.isNone or parsed.get() == fpNone:
    result = false
    return
  let colonIdx = interruptAt.find(':')
  if colonIdx < 0:
    result = interruptAt == point
  else:
    let ptPart = interruptAt[0 ..< colonIdx]
    let nidPart = interruptAt[colonIdx + 1 .. ^1]
    result = (ptPart == point) and (nidPart.len > 0) and (NodeId(nidPart) in activeNodes)

proc shouldInterruptAt*(interruptAt: string, point: string, step: int = 0,
                        hasExecutableWork: bool = true,
                        scopedNodes: seq[NodeId] = @[]): bool =
  ## Indique si l'exécution doit s'interrompre au point de fragilité (ou point:nodeId) donné (C4.4, C8).
  result = shouldInterruptAtImpl(interruptAt, point, step, hasExecutableWork, scopedNodes)

proc shouldInterruptAt*(interruptAt, point: string; activeNodes: seq[NodeId]): bool =
  ## Surcharge vérifiant l'interruption au point de fragilité scopé sur activeNodes (C8).
  result = shouldInterruptAtImpl(interruptAt, point, 0, true, activeNodes)

proc shouldInterruptAt*(interruptAt: string, point: FragilityPoint,
                        hasExecutableWork: bool = true): bool =
  ## Surcharge typée indiquant si l'exécution doit s'interrompre au FragilityPoint donné (C4.4).
  result = shouldInterruptAtImpl(interruptAt, $point, 0, hasExecutableWork, @[])

proc computeGraphHash*(g: GraphDef): string =
  ## Calcule un digest déterministe FNV-1a 64 bits sur le JSON canonique du graphe (C4, R12).
  let s = toCanonicalJsonString(graphToJson(g))
  var h = 14695981039346656037'u64
  for ch in s:
    h = h xor uint64(ord(ch))
    h = h * 1099511628211'u64
  var hex = ""
  const digits = "0123456789abcdef"
  for i in countdown(15, 0):
    hex.add(digits[int((h shr (i * 4)) and 0xF'u64)])
  result = hex

proc checkpointIssueToError*(iss: ValidationIssue, step: int = 0): RuntimeError =
  ## Convertit une ValidationIssue de checkpoint en RuntimeError typé (ekVersion ou ekValidation).
  let kind = if iss.clause in ["I2/R9", "V1"]: ekVersion else: ekValidation
  result = makeError(kind, iss.code, iss.message, iss.nodeId, step)
