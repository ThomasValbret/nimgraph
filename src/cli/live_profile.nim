## Résolution du profil CLI `--profile offline|live` (SI-34, AC34.1-AC34.4).
import std/[options, strutils]
import ../core/[types, runtime]
import ../adapters/live_ports
import ./m10_helpers

const
  ProfileOffline* = "offline"
  ProfileLive* = "live"
  LiveBudgetRequiredCode* = "errLiveProfileBudgetRequired"

type
  ProfilePorts* = object
    profile*: string
    clock*: Clock
    rng*: Rng
    allowLiveWeb*: bool

  ProfileResolveResult* = object
    ok*: bool
    ports*: ProfilePorts
    error*: Option[RuntimeError]

proc normalizeProfileName*(raw: string): string =
  ## Normalise le nom de profil ; défaut `offline` (SI-34).
  let s = raw.strip().toLowerAscii()
  if s.len == 0 or s == ProfileOffline:
    result = ProfileOffline
  elif s == ProfileLive:
    result = ProfileLive
  else:
    result = ""

proc checkLiveBudgetGuard*(profile: string, hasMaxBudget: bool): Option[RuntimeError] =
  ## Profil `live` exige `--max-budget-eur` explicite sinon `ekBudget` (SI-34, AC34.2).
  if normalizeProfileName(profile) == ProfileLive and not hasMaxBudget:
    return some(makeError(ekBudget, LiveBudgetRequiredCode,
      "Profile 'live' requires explicit --max-budget-eur (SI-34)"))
  result = none(RuntimeError)

proc resolveProfilePorts*(profile: string, clockOffsetMs: int64 = 0,
                          overrideClock: Clock = Clock(),
                          overrideRng: Rng = Rng()): ProfileResolveResult =
  ## Compose Clock/Rng selon le profil ; overrides scriptés pour tests CI (AC34.3).
  let name = normalizeProfileName(profile)
  if name.len == 0:
    return ProfileResolveResult(ok: false, error: some(makeError(ekValidation,
      "errUnknownProfile", "Unknown --profile (expected offline|live)")))
  var clock = overrideClock
  var rng = overrideRng
  if clock.nowMs.isNil:
    if name == ProfileLive:
      clock = newLiveWallClock(clockOffsetMs)
    elif clockOffsetMs != 0'i64:
      clock = newWallClock(clockOffsetMs)
    else:
      clock = defaultClock()
  if rng.nextInt.isNil:
    if name == ProfileLive:
      rng = newOsRng()
    else:
      rng = defaultRng()
  result = ProfileResolveResult(
    ok: true,
    ports: ProfilePorts(
      profile: name,
      clock: clock,
      rng: rng,
      allowLiveWeb: name == ProfileLive
    ),
    error: none(RuntimeError)
  )
