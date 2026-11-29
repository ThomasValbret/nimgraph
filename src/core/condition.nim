## Grammaire fermée des conditions d'arête : AST typé, codec JSON canonique, traducteur 1.0 et évaluation pure (C10, AC10.1-AC10.3, R12).
import std/[json, options, algorithm, strutils, math]

const
  MaxConditionDepth* = 8
  MaxConditionChildren* = 16
  MaxConditionNodes* = 64

type
  # C10.1 : somme fermée de conditions (présence, comparaison typée, conjonction et disjonction bornées)
  EdgeConditionKind* = enum
    eckAlways = "always"
    eckSlotPresent = "slotPresent"
    eckCompare = "compare"
    eckAnd = "and"
    eckOr = "or"

  CompareOp* = enum
    coEq = "=="
    coNe = "!="
    coLt = "<"
    coLe = "<="
    coGt = ">"
    coGe = ">="

  ConditionLiteralKind* = enum
    clNull = "null"
    clBool = "bool"
    clInt = "int"
    clFloat = "float"
    clString = "string"

  ConditionLiteral* = object
    kind*: ConditionLiteralKind
    boolVal*: bool
    intVal*: int64
    floatVal*: float
    strVal*: string

  EdgeCondition* = object
    kind*: EdgeConditionKind
    slotId*: string
    op*: CompareOp
    value*: ConditionLiteral
    children*: seq[EdgeCondition]

  ConditionParseResult* = tuple[ok: bool, cond: EdgeCondition, code: string, message: string]
  ConditionEvalResult* = tuple[ok: bool, value: bool, code: string, message: string]
  SlotLookup* = proc(slotId: string): Option[JsonNode] {.gcsafe.}

proc parseCompareOp*(s: string): Option[CompareOp] =
  ## Parse strictement un opérateur de comparaison de la grammaire fermée (C10.1).
  case s
  of "==": result = some(coEq)
  of "!=": result = some(coNe)
  of "<": result = some(coLt)
  of "<=": result = some(coLe)
  of ">": result = some(coGt)
  of ">=": result = some(coGe)
  else: result = none(CompareOp)

proc parseEdgeConditionKind*(s: string): Option[EdgeConditionKind] =
  ## Parse strictement le genre d'une condition d'arête (C10.2).
  case s
  of "always": result = some(eckAlways)
  of "slotPresent": result = some(eckSlotPresent)
  of "compare": result = some(eckCompare)
  of "and": result = some(eckAnd)
  of "or": result = some(eckOr)
  else: result = none(EdgeConditionKind)

proc condFail(code, msg: string): ConditionParseResult =
  result = (false, EdgeCondition(), code, msg)

proc literalToJson*(l: ConditionLiteral): JsonNode =
  ## Sérialise un littéral de condition en JSON.
  case l.kind
  of clNull: result = newJNull()
  of clBool: result = newJBool(l.boolVal)
  of clInt: result = newJInt(l.intVal)
  of clFloat: result = newJFloat(l.floatVal)
  of clString: result = newJString(l.strVal)

proc literalFromJson*(n: JsonNode): tuple[ok: bool, lit: ConditionLiteral] =
  ## Décode un littéral scalaire de condition ; tout objet ou tableau est refusé (C10.2).
  if n.isNil:
    return (false, ConditionLiteral())
  case n.kind
  of JNull: result = (true, ConditionLiteral(kind: clNull))
  of JBool: result = (true, ConditionLiteral(kind: clBool, boolVal: n.getBool()))
  of JInt: result = (true, ConditionLiteral(kind: clInt, intVal: n.getBiggestInt()))
  of JFloat:
    let f = n.getFloat()
    if classify(f) in {fcNan, fcInf, fcNegInf}:
      result = (false, ConditionLiteral())
    else:
      result = (true, ConditionLiteral(kind: clFloat, floatVal: f))
  of JString: result = (true, ConditionLiteral(kind: clString, strVal: n.getStr()))
  else: result = (false, ConditionLiteral())

proc conditionToJson*(c: EdgeCondition): JsonNode =
  ## Sérialise canoniquement une condition typée (clés triées, R12).
  var obj = newJObject()
  case c.kind
  of eckAlways:
    discard
  of eckSlotPresent:
    obj["slotId"] = %c.slotId
  of eckCompare:
    obj["op"] = %($c.op)
    obj["slotId"] = %c.slotId
    obj["value"] = literalToJson(c.value)
  of eckAnd, eckOr:
    var arr = newJArray()
    for ch in c.children:
      arr.add(conditionToJson(ch))
    obj["conditions"] = arr
  obj["kind"] = %($c.kind)
  var keys: seq[string] = @[]
  for k in obj.keys:
    keys.add(k)
  sort(keys)
  var sorted = newJObject()
  for k in keys:
    sorted[k] = obj[k]
  result = sorted

proc parseConditionNode(n: JsonNode, depth: int, budget: var int): ConditionParseResult =
  if n.isNil or n.kind != JObject:
    return condFail("errInvalidEdgeCondition", "EdgeCondition must be a typed JSON object (C10.1)")
  if depth > MaxConditionDepth:
    return condFail("errEdgeConditionTooDeep",
      "EdgeCondition nesting exceeds maximum depth " & $MaxConditionDepth & " (C10.1)")
  budget = budget - 1
  if budget < 0:
    return condFail("errEdgeConditionTooLarge",
      "EdgeCondition exceeds maximum node count " & $MaxConditionNodes & " (C10.1)")
  if not n.hasKey("kind") or n["kind"].kind != JString:
    return condFail("errInvalidEdgeCondition", "EdgeCondition requires string field 'kind'")
  let kOpt = parseEdgeConditionKind(n["kind"].getStr())
  if kOpt.isNone:
    return condFail("errUnknownEdgeConditionKind",
      "EdgeCondition kind '" & n["kind"].getStr() & "' is outside the closed grammar (C10.2)")
  var allowed: seq[string] = @["kind"]
  var cond = EdgeCondition(kind: kOpt.get())
  case kOpt.get()
  of eckAlways:
    discard
  of eckSlotPresent:
    allowed.add("slotId")
    if not n.hasKey("slotId") or n["slotId"].kind != JString or n["slotId"].getStr().len == 0:
      return condFail("errInvalidEdgeCondition", "slotPresent requires non-empty string 'slotId'")
    cond.slotId = n["slotId"].getStr()
  of eckCompare:
    allowed.add("slotId")
    allowed.add("op")
    allowed.add("value")
    if not n.hasKey("slotId") or n["slotId"].kind != JString or n["slotId"].getStr().len == 0:
      return condFail("errInvalidEdgeCondition", "compare requires non-empty string 'slotId'")
    if not n.hasKey("op") or n["op"].kind != JString:
      return condFail("errInvalidEdgeCondition", "compare requires string 'op'")
    let opOpt = parseCompareOp(n["op"].getStr())
    if opOpt.isNone:
      return condFail("errUnknownCompareOp",
        "compare operator '" & n["op"].getStr() & "' is outside the closed grammar (C10.2)")
    if not n.hasKey("value"):
      return condFail("errInvalidEdgeCondition", "compare requires scalar 'value'")
    let litRes = literalFromJson(n["value"])
    if not litRes.ok:
      return condFail("errInvalidEdgeCondition", "compare 'value' must be a finite scalar (null, bool, number, string)")
    cond.slotId = n["slotId"].getStr()
    cond.op = opOpt.get()
    cond.value = litRes.lit
  of eckAnd, eckOr:
    allowed.add("conditions")
    if not n.hasKey("conditions") or n["conditions"].kind != JArray:
      return condFail("errInvalidEdgeCondition", $kOpt.get() & " requires array 'conditions'")
    let cnt = n["conditions"].len
    if cnt == 0 or cnt > MaxConditionChildren:
      return condFail("errEdgeConditionTooLarge",
        $kOpt.get() & " requires 1.." & $MaxConditionChildren & " conditions (C10.1)")
    for item in n["conditions"].items:
      let chRes = parseConditionNode(item, depth + 1, budget)
      if not chRes.ok:
        return chRes
      cond.children.add(chRes.cond)
  for k in n.keys:
    if not (k in allowed):
      return condFail("errInvalidEdgeCondition", "EdgeCondition has unknown field '" & k & "' (C10.2)")
  result = (true, cond, "", "")

proc parseEdgeConditionJson*(n: JsonNode): ConditionParseResult =
  ## Décode une condition typée en mode fermé, profondeur et taille bornées (C10.1, C10.2, AC10.1).
  var budget = MaxConditionNodes
  result = parseConditionNode(n, 1, budget)

proc parseLegacyLiteral(tok: string): ConditionLiteral =
  let t = tok.strip()
  if t == "null":
    return ConditionLiteral(kind: clNull)
  if t == "true":
    return ConditionLiteral(kind: clBool, boolVal: true)
  if t == "false":
    return ConditionLiteral(kind: clBool, boolVal: false)
  if t.len >= 2 and ((t[0] == '"' and t[^1] == '"') or (t[0] == '\'' and t[^1] == '\'')):
    return ConditionLiteral(kind: clString, strVal: t[1 .. ^2])
  try:
    if not (t.contains('.') or t.contains('e') or t.contains('E')):
      return ConditionLiteral(kind: clInt, intVal: parseBiggestInt(t))
    let f = parseFloat(t)
    if classify(f) notin {fcNan, fcInf, fcNegInf}:
      return ConditionLiteral(kind: clFloat, floatVal: f)
  except ValueError:
    discard
  result = ConditionLiteral(kind: clString, strVal: t)

proc translateLegacyClause(clause: string): ConditionParseResult =
  let s = clause.strip()
  if s.len == 0:
    return condFail("errInvalidEdgeCondition", "empty legacy condition clause")
  if s == "always" or s == "true":
    return (true, EdgeCondition(kind: eckAlways), "", "")
  if s.startsWith("present ") or s.startsWith("present:"):
    let slot = s[8 .. ^1].strip()
    if slot.len == 0 or slot.contains(' '):
      return condFail("errInvalidEdgeCondition", "legacy 'present' requires a single slot identifier")
    return (true, EdgeCondition(kind: eckSlotPresent, slotId: slot), "", "")
  for opText in ["<=", ">=", "==", "!=", "<", ">"]:
    let idx = s.find(opText)
    if idx > 0:
      let slot = s[0 ..< idx].strip()
      let rhs = s[idx + opText.len .. ^1].strip()
      if slot.len == 0 or rhs.len == 0 or slot.contains(' '):
        return condFail("errInvalidEdgeCondition", "legacy comparison must read '<slot> <op> <literal>'")
      let opOpt = parseCompareOp(opText)
      return (true, EdgeCondition(kind: eckCompare, slotId: slot, op: opOpt.get(),
        value: parseLegacyLiteral(rhs)), "", "")
  result = condFail("errInvalidEdgeCondition",
    "legacy condition '" & s & "' is outside the closed grammar (C10.3)")

proc translateLegacyCondition*(s: string): ConditionParseResult =
  ## Traducteur 1.0 explicite : 'always', 'present <slot>', '<slot> <op> <littéral>' et chaînes plates '&&' ou '||' (C10.3).
  let t = s.strip()
  if t.contains("&&") and t.contains("||"):
    return condFail("errInvalidEdgeCondition", "legacy condition cannot mix '&&' and '||' (C10.3)")
  var sep = ""
  if t.contains("&&"):
    sep = "&&"
  elif t.contains("||"):
    sep = "||"
  if sep.len == 0:
    return translateLegacyClause(t)
  var cond = EdgeCondition(kind: (if sep == "&&": eckAnd else: eckOr))
  for part in t.split(sep):
    let pr = translateLegacyClause(part)
    if not pr.ok:
      return pr
    cond.children.add(pr.cond)
  if cond.children.len > MaxConditionChildren:
    return condFail("errEdgeConditionTooLarge", "legacy condition has too many clauses (C10.1)")
  result = (true, cond, "", "")

proc collectConditionSlots*(c: EdgeCondition): seq[string] =
  ## Liste triée sans doublon des slots référencés par une condition (V5, C10.2).
  var acc: seq[string] = @[]
  proc walk(x: EdgeCondition, dst: var seq[string]) =
    if x.kind in {eckSlotPresent, eckCompare}:
      if not (x.slotId in dst):
        dst.add(x.slotId)
    for ch in x.children:
      walk(ch, dst)
  walk(c, acc)
  sort(acc)
  result = acc

proc evalFail(code, msg: string): ConditionEvalResult =
  result = (false, false, code, msg)

proc orderResult(op: CompareOp, c: int): bool =
  case op
  of coEq: result = c == 0
  of coNe: result = c != 0
  of coLt: result = c < 0
  of coLe: result = c <= 0
  of coGt: result = c > 0
  of coGe: result = c >= 0

proc evalCompare(c: EdgeCondition, v: JsonNode): ConditionEvalResult =
  let lit = c.value
  let mismatch = "compare type mismatch on slot '" & c.slotId & "' (" & $c.op & ")"
  if v.isNil or v.kind == JNull:
    if lit.kind == clNull and c.op in {coEq, coNe}:
      return (true, c.op == coEq, "", "")
    if c.op in {coEq, coNe}:
      return (true, c.op == coNe, "", "")
    return evalFail("errConditionTypeMismatch", mismatch)
  case v.kind
  of JBool:
    if lit.kind != clBool or c.op notin {coEq, coNe}:
      return evalFail("errConditionTypeMismatch", mismatch)
    result = (true, (v.getBool() == lit.boolVal) == (c.op == coEq), "", "")
  of JInt, JFloat:
    if lit.kind notin {clInt, clFloat}:
      return evalFail("errConditionTypeMismatch", mismatch)
    if v.kind == JInt and lit.kind == clInt:
      result = (true, orderResult(c.op, cmp(v.getBiggestInt(), lit.intVal)), "", "")
    else:
      let a = if v.kind == JInt: float(v.getBiggestInt()) else: v.getFloat()
      let b = if lit.kind == clInt: float(lit.intVal) else: lit.floatVal
      result = (true, orderResult(c.op, cmp(a, b)), "", "")
  of JString:
    if lit.kind != clString:
      return evalFail("errConditionTypeMismatch", mismatch)
    result = (true, orderResult(c.op, cmp(v.getStr(), lit.strVal)), "", "")
  else:
    result = evalFail("errConditionTypeMismatch", mismatch)

proc evalCondition*(c: EdgeCondition, lookup: SlotLookup): ConditionEvalResult =
  ## Évalue une condition de façon pure : sans I/O, sans aléa, sans horloge, échec fermé sur type incompatible (C10.2, AC10.2).
  case c.kind
  of eckAlways:
    result = (true, true, "", "")
  of eckSlotPresent:
    let vOpt = lookup(c.slotId)
    result = (true, vOpt.isSome and vOpt.get().kind != JNull, "", "")
  of eckCompare:
    let vOpt = lookup(c.slotId)
    if vOpt.isNone:
      return evalFail("errConditionUndeclaredSlot", "condition references undeclared slot '" & c.slotId & "'")
    result = evalCompare(c, vOpt.get())
  of eckAnd:
    for ch in c.children:
      let r = evalCondition(ch, lookup)
      if not r.ok or not r.value:
        return r
    result = (true, true, "", "")
  of eckOr:
    for ch in c.children:
      let r = evalCondition(ch, lookup)
      if not r.ok:
        return r
      if r.value:
        return (true, true, "", "")
    result = (true, false, "", "")
