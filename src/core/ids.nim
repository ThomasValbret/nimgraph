## Identifiants typés distincts du noyau (D5).
import std/[hashes, json]

type
  NodeId* = distinct string
  EdgeId* = distinct string
  SlotId* = distinct string
  RunId* = distinct string
  ChannelId* = distinct string
  InterlocutorId* = distinct string

proc `$`*(id: NodeId): string {.borrow.}
  ## Convertit un NodeId en chaîne.
proc `==`*(a, b: NodeId): bool {.borrow.}
  ## Compare l'égalité de deux NodeId.
proc `<`*(a, b: NodeId): bool {.borrow.}
  ## Compare l'ordre lexicographique de deux NodeId.
proc cmp*(a, b: NodeId): int {.borrow.}
  ## Compare deux NodeId pour le tri déterministe.
proc hash*(id: NodeId): Hash {.borrow.}
  ## Calcule le hachage d'un NodeId.
proc isEmpty*(id: NodeId): bool =
  ## Indique si le NodeId est vide.
  result = string(id).len == 0
proc toJson*(id: NodeId): JsonNode =
  ## Sérialise un NodeId en JSON.
  result = %string(id)

proc `$`*(id: EdgeId): string {.borrow.}
  ## Convertit un EdgeId en chaîne.
proc `==`*(a, b: EdgeId): bool {.borrow.}
  ## Compare l'égalité de deux EdgeId.
proc `<`*(a, b: EdgeId): bool {.borrow.}
  ## Compare l'ordre lexicographique de deux EdgeId.
proc cmp*(a, b: EdgeId): int {.borrow.}
  ## Compare deux EdgeId pour le tri déterministe.
proc hash*(id: EdgeId): Hash {.borrow.}
  ## Calcule le hachage d'un EdgeId.
proc isEmpty*(id: EdgeId): bool =
  ## Indique si l'EdgeId est vide.
  result = string(id).len == 0
proc toJson*(id: EdgeId): JsonNode =
  ## Sérialise un EdgeId en JSON.
  result = %string(id)

proc `$`*(id: SlotId): string {.borrow.}
  ## Convertit un SlotId en chaîne.
proc `==`*(a, b: SlotId): bool {.borrow.}
  ## Compare l'égalité de deux SlotId.
proc `<`*(a, b: SlotId): bool {.borrow.}
  ## Compare l'ordre lexicographique de deux SlotId.
proc cmp*(a, b: SlotId): int {.borrow.}
  ## Compare deux SlotId pour le tri déterministe.
proc hash*(id: SlotId): Hash {.borrow.}
  ## Calcule le hachage d'un SlotId.
proc isEmpty*(id: SlotId): bool =
  ## Indique si le SlotId est vide.
  result = string(id).len == 0
proc toJson*(id: SlotId): JsonNode =
  ## Sérialise un SlotId en JSON.
  result = %string(id)

proc `$`*(id: RunId): string {.borrow.}
  ## Convertit un RunId en chaîne.
proc `==`*(a, b: RunId): bool {.borrow.}
  ## Compare l'égalité de deux RunId.
proc `<`*(a, b: RunId): bool {.borrow.}
  ## Compare l'ordre lexicographique de deux RunId.
proc cmp*(a, b: RunId): int {.borrow.}
  ## Compare deux RunId pour le tri déterministe.
proc hash*(id: RunId): Hash {.borrow.}
  ## Calcule le hachage d'un RunId.
proc isEmpty*(id: RunId): bool =
  ## Indique si le RunId est vide.
  result = string(id).len == 0
proc toJson*(id: RunId): JsonNode =
  ## Sérialise un RunId en JSON.
  result = %string(id)

proc `$`*(id: ChannelId): string {.borrow.}
  ## Convertit un ChannelId en chaîne.
proc `==`*(a, b: ChannelId): bool {.borrow.}
  ## Compare l'égalité de deux ChannelId.
proc `<`*(a, b: ChannelId): bool {.borrow.}
  ## Compare l'ordre lexicographique de deux ChannelId.
proc cmp*(a, b: ChannelId): int {.borrow.}
  ## Compare deux ChannelId pour le tri déterministe.
proc hash*(id: ChannelId): Hash {.borrow.}
  ## Calcule le hachage d'un ChannelId.
proc isEmpty*(id: ChannelId): bool =
  ## Indique si le ChannelId est vide.
  result = string(id).len == 0
proc toJson*(id: ChannelId): JsonNode =
  ## Sérialise un ChannelId en JSON.
  result = %string(id)

proc `$`*(id: InterlocutorId): string {.borrow.}
  ## Convertit un InterlocutorId en chaîne.
proc `==`*(a, b: InterlocutorId): bool {.borrow.}
  ## Compare l'égalité de deux InterlocutorId.
proc `<`*(a, b: InterlocutorId): bool {.borrow.}
  ## Compare l'ordre lexicographique de deux InterlocutorId.
proc cmp*(a, b: InterlocutorId): int {.borrow.}
  ## Compare deux InterlocutorId pour le tri déterministe.
proc hash*(id: InterlocutorId): Hash {.borrow.}
  ## Calcule le hachage d'un InterlocutorId.
proc isEmpty*(id: InterlocutorId): bool =
  ## Indique si l'InterlocutorId est vide.
  result = string(id).len == 0
proc toJson*(id: InterlocutorId): JsonNode =
  ## Sérialise un InterlocutorId en JSON.
  result = %string(id)
