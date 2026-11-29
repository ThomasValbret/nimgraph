## Schéma fermé, codec JSON canonique et vérificateur pur des contrats de charge utile (C1, AC1.1-AC1.4, R12).
import std/[json, options, algorithm, math]

type
  PayloadConstraintKind* = enum
    pckType = "type"
    pckRequired = "required"
    pckOptional = "optional"
    pckEnum = "enum"
    pckMin = "min"
    pckMax = "max"
    pckItems = "items"

  PayloadValueType* = enum
    pvtAny = "any"
    pvtString = "string"
    pvtInt = "int"
    pvtFloat = "float"
    pvtNumber = "number"
    pvtBool = "bool"
    pvtObject = "object"
    pvtArray = "array"
    pvtNull = "null"

  PayloadField* = object
    name*: string
    schema*: PayloadNode

  PayloadNode* = object
    hasType*: bool
    valType*: PayloadValueType
    requiredFields*: seq[PayloadField]
    optionalFields*: seq[PayloadField]
    hasEnum*: bool
    enumValues*: seq[string]
    minVal*: Option[float]
    maxVal*: Option[float]
    itemsSchema*: seq[PayloadNode]

  PayloadContract* = object
    root*: PayloadNode
    meta*: JsonNode

  PayloadParseResult* = tuple[ok: bool, contract: PayloadContract, code: string, message: string]

proc schemaCanonicalJson*(n: JsonNode): JsonNode =
  ## Retourne une copie JSON canonique à clés triées pour les métadonnées de contrat (R12).
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull:
      result = newJNull()
    of JBool:
      result = newJBool(n.getBool())
    of JInt:
      result = newJInt(n.getBiggestInt())
    of JFloat:
      result = newJFloat(n.getFloat())
    of JString:
      result = newJString(n.getStr())
    of JArray:
      var arr = newJArray()
      for item in n.items:
        arr.add(schemaCanonicalJson(item))
      result = arr
    of JObject:
      var keys: seq[string] = @[]
      for k in n.keys:
        keys.add(k)
      sort(keys)
      var obj = newJObject()
      for k in keys:
        obj[k] = schemaCanonicalJson(n[k])
      result = obj

proc parsePayloadConstraintKind*(s: string): Option[PayloadConstraintKind] =
  ## Parse strictement une contrainte fermée de PayloadConstraintKind (C1.1).
  case s
  of "type": result = some(pckType)
  of "required": result = some(pckRequired)
  of "optional": result = some(pckOptional)
  of "enum": result = some(pckEnum)
  of "min": result = some(pckMin)
  of "max": result = some(pckMax)
  of "items": result = some(pckItems)
  else: result = none(PayloadConstraintKind)

proc parsePayloadValueType*(s: string): Option[PayloadValueType] =
  ## Parse strictement un type fermé de PayloadValueType (C1.1).
  case s
  of "any": result = some(pvtAny)
  of "string": result = some(pvtString)
  of "int": result = some(pvtInt)
  of "float": result = some(pvtFloat)
  of "number": result = some(pvtNumber)
  of "bool": result = some(pvtBool)
  of "object": result = some(pvtObject)
  of "array": result = some(pvtArray)
  of "null": result = some(pvtNull)
  else: result = none(PayloadValueType)

proc sortFields(fields: seq[PayloadField]): seq[PayloadField] =
  var res = fields
  sort(res, proc(a, b: PayloadField): int = cmp(a.name, b.name))
  result = res

proc pNode*(valType: PayloadValueType,
            required: openArray[(string, PayloadNode)] = [],
            optional: openArray[(string, PayloadNode)] = [],
            enumVals: openArray[string] = [],
            minVal: Option[float] = none(float),
            maxVal: Option[float] = none(float),
            items: seq[PayloadNode] = @[]): PayloadNode =
  ## Construit un PayloadNode canonique avec champs et énumérations triés (R12).
  var reqSeq: seq[PayloadField] = @[]
  for item in required:
    reqSeq.add(PayloadField(name: item[0], schema: item[1]))
  var optSeq: seq[PayloadField] = @[]
  for item in optional:
    optSeq.add(PayloadField(name: item[0], schema: item[1]))
  var enums: seq[string] = @[]
  for ev in enumVals:
    enums.add(ev)
  sort(enums)
  result = PayloadNode(
    hasType: true,
    valType: valType,
    requiredFields: sortFields(reqSeq),
    optionalFields: sortFields(optSeq),
    hasEnum: enums.len > 0,
    enumValues: enums,
    minVal: minVal,
    maxVal: maxVal,
    itemsSchema: items
  )

proc makeContract*(root: PayloadNode, meta: JsonNode = newJNull()): PayloadContract =
  ## Construit un PayloadContract avec métadonnées canonisées (C1.1, R12).
  let m = if meta.isNil: newJNull() else: schemaCanonicalJson(meta)
  result = PayloadContract(root: root, meta: m)

proc isFiniteFloat(v: float): bool =
  let fc = classify(v)
  result = not (fc in {fcNan, fcInf, fcNegInf})

proc validatePayloadNode*(n: PayloadNode, path: string = "$"): Option[tuple[code, message: string]] =
  ## Valide la cohérence structurelle et la fermeture d'un PayloadNode (AC1.4).
  let hasAny = n.hasType or n.requiredFields.len > 0 or n.optionalFields.len > 0 or
               n.hasEnum or n.minVal.isSome or n.maxVal.isSome or n.itemsSchema.len > 0
  if not hasAny:
    result = some(("errEmptyPayloadContract", "Payload contract node at " & path & " must declare at least one constraint"))
    return
  if n.itemsSchema.len > 1:
    result = some(("errInvalidPayloadItems", "PayloadNode.itemsSchema at " & path & " must have at most 1 element"))
    return
  if n.minVal.isSome and not isFiniteFloat(n.minVal.get()):
    result = some(("errInvalidPayloadBounds", "Non-finite min bound at " & path))
    return
  if n.maxVal.isSome and not isFiniteFloat(n.maxVal.get()):
    result = some(("errInvalidPayloadBounds", "Non-finite max bound at " & path))
    return
  if n.minVal.isSome and n.maxVal.isSome and n.minVal.get() > n.maxVal.get():
    result = some(("errInvalidPayloadBounds", "Payload min bound exceeds max bound at " & path))
    return
  if n.hasEnum and n.enumValues.len == 0:
    result = some(("errInvalidPayloadEnum", "Payload enum constraint at " & path & " cannot be empty"))
    return

  if (n.requiredFields.len > 0 or n.optionalFields.len > 0) and n.hasType and n.valType != pvtObject:
    result = some(("errIncompatiblePayloadConstraint",
      "required/optional fields at " & path & " require type 'object', got '" & $n.valType & "'"))
    return
  if n.itemsSchema.len > 0 and n.hasType and n.valType != pvtArray:
    result = some(("errIncompatiblePayloadConstraint",
      "items constraint at " & path & " requires type 'array', got '" & $n.valType & "'"))
    return
  if (n.minVal.isSome or n.maxVal.isSome) and n.hasType and not (n.valType in {pvtInt, pvtFloat, pvtNumber}):
    result = some(("errIncompatiblePayloadConstraint",
      "min/max bounds at " & path & " require numeric type, got '" & $n.valType & "'"))
    return
  if n.hasEnum and n.hasType and n.valType != pvtString:
    result = some(("errIncompatiblePayloadConstraint",
      "enum constraint at " & path & " requires type 'string', got '" & $n.valType & "'"))
    return

  var seenReq: seq[string] = @[]
  for f in n.requiredFields:
    if f.name.len == 0:
      result = some(("errInvalidPayloadField", "Empty required field name at " & path))
      return
    if f.name in seenReq:
      result = some(("errDuplicatePayloadField", "Duplicate required field '" & f.name & "' at " & path))
      return
    seenReq.add(f.name)
    let sub = validatePayloadNode(f.schema, path & "." & f.name)
    if sub.isSome:
      result = sub
      return

  var seenOpt: seq[string] = @[]
  for f in n.optionalFields:
    if f.name.len == 0:
      result = some(("errInvalidPayloadField", "Empty optional field name at " & path))
      return
    if f.name in seenOpt:
      result = some(("errDuplicatePayloadField", "Duplicate optional field '" & f.name & "' at " & path))
      return
    if f.name in seenReq:
      result = some(("errOverlappingPayloadFields",
        "Field '" & f.name & "' cannot be both required and optional at " & path))
      return
    seenOpt.add(f.name)
    let sub = validatePayloadNode(f.schema, path & "." & f.name)
    if sub.isSome:
      result = sub
      return

  if n.itemsSchema.len == 1:
    let sub = validatePayloadNode(n.itemsSchema[0], path & "[]")
    if sub.isSome:
      result = sub
      return

  result = none(tuple[code, message: string])

proc payloadNodeToJson*(n: PayloadNode): JsonNode =
  ## Sérialise un PayloadNode en JSON canonique à clés triées (R12, C1.1).
  var obj = newJObject()
  if n.hasEnum:
    var arr = newJArray()
    var sortedEnums = n.enumValues
    sort(sortedEnums)
    for ev in sortedEnums:
      arr.add(%ev)
    obj["enum"] = arr
  if n.itemsSchema.len > 0:
    obj["items"] = payloadNodeToJson(n.itemsSchema[0])
  if n.maxVal.isSome:
    obj["max"] = %(n.maxVal.get())
  if n.minVal.isSome:
    obj["min"] = %(n.minVal.get())
  if n.optionalFields.len > 0:
    var optObj = newJObject()
    for f in sortFields(n.optionalFields):
      optObj[f.name] = payloadNodeToJson(f.schema)
    obj["optional"] = optObj
  if n.requiredFields.len > 0:
    var reqObj = newJObject()
    for f in sortFields(n.requiredFields):
      reqObj[f.name] = payloadNodeToJson(f.schema)
    obj["required"] = reqObj
  if n.hasType:
    obj["type"] = %($n.valType)
  result = obj

proc payloadContractToJson*(c: PayloadContract): JsonNode =
  ## Sérialise un PayloadContract en JSON canonique à clés triées (C1.1, R12).
  var obj = newJObject()
  obj["meta"] = if c.meta.isNil: newJNull() else: schemaCanonicalJson(c.meta)
  obj["root"] = payloadNodeToJson(c.root)
  result = obj

proc parseFloatNode(n: JsonNode): Option[float] =
  if n.isNil:
    result = none(float)
  elif n.kind == JInt:
    result = some(float(n.getBiggestInt()))
  elif n.kind == JFloat:
    let v = n.getFloat()
    if isFiniteFloat(v):
      result = some(v)
    else:
      result = none(float)
  else:
    result = none(float)

proc payloadNodeFromJson*(node: JsonNode, path: string = "$"): tuple[ok: bool, node: PayloadNode, code: string, message: string] =
  ## Décode un PayloadNode depuis JSON en mode fermé (AC1.4).
  var zeroNode = PayloadNode()
  if node.isNil or node.kind != JObject:
    result = (false, zeroNode, "errMalformedPayloadContract", "PayloadNode at " & path & " must be a JSON object")
    return

  var keys: seq[string] = @[]
  for k in node.keys:
    keys.add(k)
  sort(keys)

  var res = PayloadNode()
  for k in keys:
    let ckOpt = parsePayloadConstraintKind(k)
    if ckOpt.isNone:
      result = (false, zeroNode, "errUnknownPayloadConstraint",
        "Unknown payload constraint '" & k & "' at " & path)
      return
    let val = node[k]
    case ckOpt.get()
    of pckType:
      if val.kind != JString:
        result = (false, zeroNode, "errInvalidPayloadType", "Constraint 'type' at " & path & " must be a string")
        return
      let vtOpt = parsePayloadValueType(val.getStr())
      if vtOpt.isNone:
        result = (false, zeroNode, "errInvalidPayloadType",
          "Unknown payload type '" & val.getStr() & "' at " & path)
        return
      res.hasType = true
      res.valType = vtOpt.get()
    of pckRequired, pckOptional:
      if val.kind != JObject:
        result = (false, zeroNode, "errInvalidPayloadField",
          "Constraint '" & k & "' at " & path & " must be a JSON object")
        return
      var fKeys: seq[string] = @[]
      for fk in val.keys:
        fKeys.add(fk)
      sort(fKeys)
      var parsedFields: seq[PayloadField] = @[]
      for fk in fKeys:
        if fk.len == 0:
          result = (false, zeroNode, "errInvalidPayloadField", "Empty field name in '" & k & "' at " & path)
          return
        let subRes = payloadNodeFromJson(val[fk], path & "." & fk)
        if not subRes.ok:
          result = (false, zeroNode, subRes.code, subRes.message)
          return
        parsedFields.add(PayloadField(name: fk, schema: subRes.node))
      if ckOpt.get() == pckRequired:
        res.requiredFields = parsedFields
      else:
        res.optionalFields = parsedFields
    of pckEnum:
      if val.kind != JArray or val.len == 0:
        result = (false, zeroNode, "errInvalidPayloadEnum",
          "Constraint 'enum' at " & path & " must be a non-empty array of strings")
        return
      var vals: seq[string] = @[]
      for item in val.items:
        if item.kind != JString:
          result = (false, zeroNode, "errInvalidPayloadEnum",
            "Constraint 'enum' items at " & path & " must be strings")
          return
        vals.add(item.getStr())
      sort(vals)
      res.hasEnum = true
      res.enumValues = vals
    of pckMin:
      let fOpt = parseFloatNode(val)
      if fOpt.isNone:
        result = (false, zeroNode, "errInvalidPayloadBounds",
          "Constraint 'min' at " & path & " must be a finite number")
        return
      res.minVal = fOpt
    of pckMax:
      let fOpt = parseFloatNode(val)
      if fOpt.isNone:
        result = (false, zeroNode, "errInvalidPayloadBounds",
          "Constraint 'max' at " & path & " must be a finite number")
        return
      res.maxVal = fOpt
    of pckItems:
      if val.kind != JObject:
        result = (false, zeroNode, "errInvalidPayloadItems",
          "Constraint 'items' at " & path & " must be a JSON object")
        return
      let subRes = payloadNodeFromJson(val, path & "[]")
      if not subRes.ok:
        result = (false, zeroNode, subRes.code, subRes.message)
        return
      res.itemsSchema = @[subRes.node]

  let vErr = validatePayloadNode(res, path)
  if vErr.isSome:
    let e = vErr.get()
    result = (false, zeroNode, e.code, e.message)
    return
  result = (true, res, "", "")

proc payloadContractFromJson*(node: JsonNode): PayloadParseResult =
  ## Décode un PayloadContract depuis JSON en mode fermé (AC1.4).
  var zeroC = PayloadContract()
  if node.isNil or node.kind != JObject:
    result = (false, zeroC, "errMalformedPayloadContract", "PayloadContract must be a JSON object")
    return

  if node.hasKey("root"):
    for k in node.keys:
      if k != "root" and k != "meta":
        result = (false, zeroC, "errUnknownPayloadConstraint",
          "Unknown top-level PayloadContract key '" & k & "'")
        return
    var metaNode = newJNull()
    if node.hasKey("meta") and node["meta"].kind != JNull:
      if node["meta"].kind != JObject:
        result = (false, zeroC, "errMalformedPayloadContract", "PayloadContract.meta must be a JSON object or null")
        return
      metaNode = schemaCanonicalJson(node["meta"])
    let rootRes = payloadNodeFromJson(node["root"], "$")
    if not rootRes.ok:
      result = (false, zeroC, rootRes.code, rootRes.message)
      return
    result = (true, PayloadContract(root: rootRes.node, meta: metaNode), "", "")
  else:
    let rootRes = payloadNodeFromJson(node, "$")
    if not rootRes.ok:
      result = (false, zeroC, rootRes.code, rootRes.message)
      return
    result = (true, PayloadContract(root: rootRes.node, meta: newJNull()), "", "")

proc encodeOptionalPayloadContract*(obj: JsonNode, c: Option[PayloadContract]) =
  ## Encode optionnellement payloadContract dans un JsonNode sans modifier les graphes 1.0 sans contrat.
  if c.isSome:
    obj["payloadContract"] = payloadContractToJson(c.get())

proc decodeOptionalPayloadContract*(node: JsonNode): tuple[ok: bool, contract: Option[PayloadContract], code: string, message: string] =
  ## Décode optionnellement le champ payloadContract d'un nœud ou d'une arête en mode fermé (AC1.4).
  if node.isNil or node.kind != JObject or not node.hasKey("payloadContract") or node["payloadContract"].kind == JNull:
    result = (true, none(PayloadContract), "", "")
    return
  let res = payloadContractFromJson(node["payloadContract"])
  if not res.ok:
    result = (false, none(PayloadContract), res.code, res.message)
    return
  result = (true, some(res.contract), "", "")

proc matchesValueType(vt: PayloadValueType, payload: JsonNode): bool =
  case vt
  of pvtAny: result = not payload.isNil
  of pvtString: result = payload.kind == JString
  of pvtInt: result = payload.kind == JInt
  of pvtFloat: result = payload.kind == JFloat and isFiniteFloat(payload.getFloat())
  of pvtNumber:
    result = payload.kind == JInt or (payload.kind == JFloat and isFiniteFloat(payload.getFloat()))
  of pvtBool: result = payload.kind == JBool
  of pvtObject: result = payload.kind == JObject
  of pvtArray: result = payload.kind == JArray
  of pvtNull: result = payload.kind == JNull

proc checkNode(n: PayloadNode, payload: JsonNode, path: string): Option[tuple[code, message: string]] =
  if payload.isNil:
    result = some(("errPayloadContract", "Payload at " & path & " is nil"))
    return
  if n.hasType and not matchesValueType(n.valType, payload):
    result = some(("errPayloadContract",
      "Payload at " & path & " expected type '" & $n.valType & "', got " & $payload.kind))
    return
  if n.hasEnum:
    if payload.kind != JString:
      result = some(("errPayloadContract", "Payload at " & path & " expected string for enum check"))
      return
    if not (payload.getStr() in n.enumValues):
      result = some(("errPayloadContract",
        "Payload at " & path & " value '" & payload.getStr() & "' is not in allowed enum"))
      return
  if n.minVal.isSome or n.maxVal.isSome:
    let fOpt = parseFloatNode(payload)
    if fOpt.isNone:
      result = some(("errPayloadContract", "Payload at " & path & " expected finite number for bounds check"))
      return
    let v = fOpt.get()
    if n.minVal.isSome and v < n.minVal.get():
      result = some(("errPayloadContract",
        "Payload at " & path & " value " & $v & " is below min " & $n.minVal.get()))
      return
    if n.maxVal.isSome and v > n.maxVal.get():
      result = some(("errPayloadContract",
        "Payload at " & path & " value " & $v & " exceeds max " & $n.maxVal.get()))
      return
  if n.requiredFields.len > 0 or n.optionalFields.len > 0:
    if payload.kind != JObject:
      result = some(("errPayloadContract", "Payload at " & path & " expected JSON object"))
      return
    for f in n.requiredFields:
      if not payload.hasKey(f.name):
        result = some(("errPayloadContract",
          "Payload at " & path & " missing required key '" & f.name & "'"))
        return
      let sub = checkNode(f.schema, payload[f.name], path & "." & f.name)
      if sub.isSome:
        result = sub
        return
    for f in n.optionalFields:
      if payload.hasKey(f.name):
        let sub = checkNode(f.schema, payload[f.name], path & "." & f.name)
        if sub.isSome:
          result = sub
          return
  if n.itemsSchema.len > 0:
    if payload.kind != JArray:
      result = some(("errPayloadContract", "Payload at " & path & " expected JSON array"))
      return
    for idx in 0 ..< payload.len:
      let sub = checkNode(n.itemsSchema[0], payload[idx], path & "[" & $idx & "]")
      if sub.isSome:
        result = sub
        return
  result = none(tuple[code, message: string])

proc checkPayload*(c: PayloadContract, payload: JsonNode): Option[tuple[code, message: string]] =
  ## Vérifie purement et déterministement une charge JSON contre un PayloadContract (C1.1, AC1.3).
  let structErr = validatePayloadNode(c.root, "$")
  if structErr.isSome:
    result = some(("errPayloadContract", structErr.get().message))
    return
  result = checkNode(c.root, payload, "$")
