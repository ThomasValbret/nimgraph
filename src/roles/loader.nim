## Chargeur déclaratif et validé des spécifications de rôles JSON (I2, I5, I7, I8, R2, R9, R12, R32).
import std/[json, options, algorithm, strutils, math]
import ../core/[ids, types, payload]
import ../store/store except canonicalJson, toCanonicalJsonString

const
  UnsetTemperatureSentinel* = -1.0

type
  RoleCatalog* = object
    roles*: seq[RoleSpec]

  RoleLoadResult* = object
    ok*: bool
    role*: RoleSpec
    error*: Option[RuntimeError]

  RoleCatalogResult* = object
    ok*: bool
    catalog*: RoleCatalog
    error*: Option[RuntimeError]

proc mapStoreError(err: StoreError): RuntimeError =
  let kind = case err.kind
    of sekSchemaVersion: ekVersion
    else: ekValidation
  result = makeError(kind, err.code, err.message, meta = %*{"key": err.key, "storeErrorKind": $err.kind})

proc validateSlotsField(slotsNode: JsonNode): Option[RuntimeError] =
  if slotsNode.isNil or slotsNode.kind == JNull:
    result = none(RuntimeError)
  elif slotsNode.kind == JObject:
    result = none(RuntimeError)
  elif slotsNode.kind == JArray:
    for item in slotsNode.items:
      if item.kind != JString and item.kind != JObject:
        result = some(makeError(ekValidation, "errInvalidRoleSlots",
          "RoleSpec.slots array items must be strings or objects"))
        return
      if item.kind == JString and item.getStr().strip().len == 0:
        result = some(makeError(ekValidation, "errInvalidRoleSlots",
          "RoleSpec.slots string items must not be empty"))
        return
    result = none(RuntimeError)
  else:
    result = some(makeError(ekValidation, "errInvalidRoleSlots",
      "RoleSpec.slots must be an array or object"))

proc roleSpecFromJson*(node: JsonNode): RoleLoadResult =
  ## Décode et valide un RoleSpec depuis JSON avec contrôle strict schemaVersion == "1.0" (I2, I5, R9, R32).
  let zeroRole = RoleSpec(temperature: UnsetTemperatureSentinel)
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    let iss = verIssue.get()
    result = RoleLoadResult(
      ok: false,
      role: zeroRole,
      error: some(makeError(ekVersion, iss.code, iss.message))
    )
    return

  if not node.hasKey("id") or node["id"].kind != JString or node["id"].getStr().strip().len == 0:
    result = RoleLoadResult(
      ok: false,
      role: zeroRole,
      error: some(makeError(ekValidation, "errMissingRoleId", "RoleSpec requires a non-empty string 'id'"))
    )
    return
  let roleId = node["id"].getStr().strip()

  if not node.hasKey("systemPrompt") or node["systemPrompt"].kind != JString:
    result = RoleLoadResult(
      ok: false,
      role: zeroRole,
      error: some(makeError(ekValidation, "errMissingRoleSystemPrompt",
        "RoleSpec '" & roleId & "' requires a string 'systemPrompt'"))
    )
    return
  let sysPrompt = node["systemPrompt"].getStr()

  var roleName = roleId
  if node.hasKey("name") and node["name"].kind != JNull:
    if node["name"].kind != JString:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleName", "RoleSpec.name must be a string"))
      )
      return
    let nTrim = node["name"].getStr().strip()
    if nTrim.len > 0:
      roleName = nTrim

  var iid = InterlocutorId(roleId)
  if node.hasKey("interlocutorId") and node["interlocutorId"].kind != JNull:
    if node["interlocutorId"].kind != JString:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidInterlocutorId",
          "RoleSpec.interlocutorId must be a string"))
      )
      return
    let iTrim = node["interlocutorId"].getStr().strip()
    if iTrim.len > 0:
      iid = InterlocutorId(iTrim)

  var colorVal = ""
  if node.hasKey("color") and node["color"].kind != JNull:
    if node["color"].kind != JString:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleColor", "RoleSpec.color must be a string"))
      )
      return
    colorVal = node["color"].getStr().strip()

  var modelVal = ""
  if node.hasKey("model") and node["model"].kind != JNull:
    if node["model"].kind != JString:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleModel", "RoleSpec.model must be a string"))
      )
      return
    modelVal = node["model"].getStr().strip()

  var tools: seq[string] = @[]
  if node.hasKey("allowedTools") and node["allowedTools"].kind != JNull:
    if node["allowedTools"].kind != JArray:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidAllowedTools",
          "RoleSpec.allowedTools must be an array of strings"))
      )
      return
    for item in node["allowedTools"].items:
      if item.kind != JString or item.getStr().strip().len == 0:
        result = RoleLoadResult(
          ok: false,
          role: zeroRole,
          error: some(makeError(ekValidation, "errInvalidAllowedTools",
            "RoleSpec.allowedTools items must be non-empty strings"))
        )
        return
      tools.add(item.getStr().strip())

  var tempVal = UnsetTemperatureSentinel
  if node.hasKey("temperature") and node["temperature"].kind != JNull:
    let tNode = node["temperature"]
    if tNode.kind == JFloat:
      tempVal = tNode.getFloat()
    elif tNode.kind == JInt:
      tempVal = float(tNode.getBiggestInt())
    else:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleTemperature",
          "RoleSpec.temperature must be a finite number in [0.0, 2.0]"))
      )
      return
    let fc = classify(tempVal)
    if fc in {fcNan, fcInf, fcNegInf} or tempVal < 0.0 or tempVal > 2.0:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleTemperature",
          "RoleSpec.temperature must be finite and between 0.0 and 2.0"))
      )
      return

  var maxTokVal = 0
  if node.hasKey("maxTokens") and node["maxTokens"].kind != JNull:
    if node["maxTokens"].kind != JInt:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleMaxTokens",
          "RoleSpec.maxTokens must be a positive integer"))
      )
      return
    let rawTok = node["maxTokens"].getBiggestInt()
    if rawTok <= 0 or rawTok > int64(high(int)):
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleMaxTokens",
          "RoleSpec.maxTokens must be > 0"))
      )
      return
    maxTokVal = int(rawTok)

  var metaObj = newJObject()
  if node.hasKey("meta") and node["meta"].kind != JNull:
    if node["meta"].kind != JObject:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, "errInvalidRoleMeta", "RoleSpec.meta must be a JSON object"))
      )
      return
    metaObj = canonicalJson(node["meta"])

  if node.hasKey("slots") and node["slots"].kind != JNull:
    let slotErr = validateSlotsField(node["slots"])
    if slotErr.isSome:
      result = RoleLoadResult(ok: false, role: zeroRole, error: slotErr)
      return
    metaObj["slots"] = canonicalJson(node["slots"])

  var outContract = none(PayloadContract)
  if node.hasKey("outputContract") and node["outputContract"].kind != JNull:
    let ocRes = payloadContractFromJson(node["outputContract"])
    if not ocRes.ok:
      result = RoleLoadResult(
        ok: false,
        role: zeroRole,
        error: some(makeError(ekValidation, ocRes.code,
          "RoleSpec '" & roleId & "' invalid outputContract: " & ocRes.message))
      )
      return
    outContract = some(ocRes.contract)
  elif node["schemaVersion"].getStr() == "1.1":
    result = RoleLoadResult(
      ok: false,
      role: zeroRole,
      error: some(makeError(ekValidation, "errMissingOutputContract",
        "RoleSpec '" & roleId & "' with schemaVersion '1.1' requires 'outputContract'"))
    )
    return

  result = RoleLoadResult(
    ok: true,
    role: RoleSpec(
      schemaVersion: node["schemaVersion"].getStr(),
      id: roleId,
      name: roleName,
      interlocutorId: iid,
      color: colorVal,
      systemPrompt: sysPrompt,
      model: modelVal,
      allowedTools: tools,
      temperature: tempVal,
      maxTokens: maxTokVal,
      outputContract: outContract,
      meta: canonicalJson(metaObj)
    ),
    error: none(RuntimeError)
  )

proc parseRoleSpecJson*(raw: string): RoleLoadResult =
  ## Parse une chaîne JSON brute en RoleSpec validé en mode fermé (I2, R9).
  let zeroRole = RoleSpec(temperature: UnsetTemperatureSentinel)
  var parsed: JsonNode = nil
  try:
    parsed = parseJson(raw)
  except JsonParsingError as e:
    result = RoleLoadResult(
      ok: false,
      role: zeroRole,
      error: some(makeError(ekValidation, "errMalformedRoleJson", e.msg))
    )
    return
  result = roleSpecFromJson(parsed)

proc roleSpecToJson*(role: RoleSpec): JsonNode =
  ## Sérialise un RoleSpec en JSON canonique trié et versionné (I2, R12).
  var toolsArr = newJArray()
  for t in role.allowedTools:
    toolsArr.add(%t)
  var obj = newJObject()
  obj["allowedTools"] = toolsArr
  obj["color"] = %role.color
  obj["id"] = %role.id
  obj["interlocutorId"] = role.interlocutorId.toJson()
  if role.maxTokens > 0:
    obj["maxTokens"] = %role.maxTokens
  obj["meta"] = if role.meta.isNil or role.meta.kind == JNull: newJObject() else: canonicalJson(role.meta)
  obj["model"] = %role.model
  obj["name"] = %role.name
  if role.outputContract.isSome:
    obj["outputContract"] = payloadContractToJson(role.outputContract.get())
  obj["schemaVersion"] = if role.schemaVersion.len > 0: %role.schemaVersion else: %CurrentSchemaVersion
  obj["systemPrompt"] = %role.systemPrompt
  if role.temperature >= 0.0:
    obj["temperature"] = %role.temperature
  result = canonicalJson(obj)

proc loadRoleFromStore*(st: Store, key: string): RoleLoadResult =
  ## Charge et valide un RoleSpec depuis un Store versionné (I2, R9, R32).
  let zeroRole = RoleSpec(temperature: UnsetTemperatureSentinel)
  if st.loadJson.isNil:
    result = RoleLoadResult(
      ok: false,
      role: zeroRole,
      error: some(makeError(ekValidation, "errInvalidStore", "Store.loadJson is nil"))
    )
    return
  let loadRes = st.loadJson(key, CurrentSchemaVersion)
  if not loadRes.ok:
    let err = if loadRes.error.isSome: mapStoreError(loadRes.error.get())
              else: makeError(ekValidation, "errStoreLoadFailed", "Failed to load role key: " & key)
    result = RoleLoadResult(ok: false, role: zeroRole, error: some(err))
    return
  result = roleSpecFromJson(loadRes.payload)

proc loadRolesFromStore*(st: Store, allowEmpty: bool = false): RoleCatalogResult =
  ## Charge tous les fichiers *.json racine d'un Store triés par id sans doublon (I2, R12, R32).
  let emptyCatalog = RoleCatalog(roles: @[])
  if st.listKeys.isNil or st.loadJson.isNil:
    result = RoleCatalogResult(
      ok: false,
      catalog: emptyCatalog,
      error: some(makeError(ekValidation, "errInvalidStore", "Store callbacks are nil"))
    )
    return
  let listRes = st.listKeys()
  if not listRes.ok:
    let err = if listRes.error.isSome: mapStoreError(listRes.error.get())
              else: makeError(ekValidation, "errStoreListFailed", "Failed to list role keys")
    result = RoleCatalogResult(ok: false, catalog: emptyCatalog, error: some(err))
    return

  var loaded: seq[RoleSpec] = @[]
  var seenIds: seq[string] = @[]
  for key in listRes.keys:
    if '/' in key or not key.endsWith(".json"):
      continue
    let rRes = loadRoleFromStore(st, key)
    if not rRes.ok:
      result = RoleCatalogResult(ok: false, catalog: emptyCatalog, error: rRes.error)
      return
    if rRes.role.id in seenIds:
      result = RoleCatalogResult(
        ok: false,
        catalog: emptyCatalog,
        error: some(makeError(ekValidation, "errDuplicateRoleId",
          "Duplicate role id '" & rRes.role.id & "' in '" & key & "'"))
      )
      return
    seenIds.add(rRes.role.id)
    loaded.add(rRes.role)

  if not allowEmpty and loaded.len == 0:
    result = RoleCatalogResult(
      ok: false,
      catalog: emptyCatalog,
      error: some(makeError(ekValidation, "errRolesDirEmptyOrMissing",
        "Roles directory '" & st.rootDir & "' does not exist or contains no role JSON files"))
    )
    return

  sort(loaded, proc(a, b: RoleSpec): int = cmp(a.id, b.id))
  result = RoleCatalogResult(
    ok: true,
    catalog: RoleCatalog(roles: loaded),
    error: none(RuntimeError)
  )

proc splitDirAndFile(path: string): tuple[ok: bool, dir: string, file: string] =
  let trimmed = path.strip()
  if trimmed.len == 0 or '\0' in trimmed:
    result = (false, "", "")
    return
  let slashIdx = trimmed.rfind('/')
  if slashIdx < 0:
    result = (true, ".", trimmed)
  elif slashIdx == 0:
    let filePart = trimmed[1 .. ^1]
    result = (filePart.len > 0, "/", filePart)
  else:
    let dirPart = trimmed[0 ..< slashIdx]
    let filePart = trimmed[slashIdx + 1 .. ^1]
    result = (filePart.len > 0, dirPart, filePart)

proc loadRoleFile*(path: string): RoleLoadResult =
  ## Charge un fichier RoleSpec JSON via Store sans importer std/os (I2, I7, R2, R32).
  let zeroRole = RoleSpec(temperature: UnsetTemperatureSentinel)
  let parts = splitDirAndFile(path)
  if not parts.ok:
    result = RoleLoadResult(
      ok: false,
      role: zeroRole,
      error: some(makeError(ekValidation, "errInvalidRolePath", "Invalid role file path: '" & path & "'"))
    )
    return
  result = loadRoleFromStore(newFileStore(parts.dir), parts.file)

proc loadRolesDir*(dirPath: string): RoleCatalogResult =
  ## Charge un répertoire de fichiers RoleSpec JSON via Store sans importer std/os (I2, I7, R2, R32).
  let emptyCatalog = RoleCatalog(roles: @[])
  if dirPath.strip().len == 0:
    result = RoleCatalogResult(
      ok: false,
      catalog: emptyCatalog,
      error: some(makeError(ekValidation, "errInvalidRolesDir", "Roles directory path must not be empty"))
    )
    return
  result = loadRolesFromStore(newFileStore(dirPath.strip()))

proc findRole*(roles: seq[RoleSpec], id: string): Option[RoleSpec] =
  ## Recherche un RoleSpec par identifiant dans une liste de rôles.
  for r in roles:
    if r.id == id:
      result = some(r)
      return
  result = none(RoleSpec)

proc findRole*(catalog: RoleCatalog, id: string): Option[RoleSpec] =
  ## Recherche un RoleSpec par identifiant dans un RoleCatalog.
  result = findRole(catalog.roles, id)
