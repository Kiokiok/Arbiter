# Arbiter entity serialization format

The byte layout written by `serialize_entity` and read by `deserialize_entity`
(`arbiter/serialize.odin`), and of saves, written by `save_world` and read by `load_world`
(`arbiter/save.odin`). One record holds one entity; a save holds the world around them and one
record per entity, in **save mode** (*Save mode* and *Saves* below).

This page is the reference for anyone reading or writing these bytes outside the library: tools,
debuggers, save inspectors, or a future version's migration code. For what serialization does
(what is saved, what is rebuilt, how sources and links behave), see *Serialization* in
`api-reference.md`.

---

## Conventions

- **Byte order:** little-endian for every integer.
- **No padding, no alignment:** fields follow each other exactly as listed.
- **Integer types:** `u8 u16 u32 u64` unsigned, `i16 i32 i64` signed (two's complement).
- **Counts come before their entries.** Every list is a count, then that many fixed-size
  entries.
- **Definitions are referred to by stable id:** a `u64`, `siphash-2-4` of the qualified name
  (`module::Name`, a tag's full path `module::state.marked`, a family member
  `module::spell_slot[3]`) with the key `arb-stable-id-v1` (`stable_id` in Odin). Ids stay the same
  across loads, content edits that keep the name, and other systems. `0` means "none".
- **Numbers:**

  | Kind | Encoding |
  |---|---|
  | `Number` (power, modifier values) | `i64`, Q48.16: the value × 65,536 |
  | attribute base | a storage kind (`u8`: `0` integral, `1` fractional) and an `i32` in that form: a whole number, or Q16.16 |
  | resource value | `i32`, a whole number |
- **Entity handles:** a `u64` with the slot index in the low 32 bits and the generation in the
  high 32 bits (`Entity{idx, gen}` as stored in memory). A handle only identifies an entity within
  the system that wrote it.

---

## Layout at a glance

| Section | Size in bytes |
|---|---|
| Header | 24 |
| Entity fields | 3 |
| Reaction policies | 9 per entry |
| Order key | 4 |
| Attribute bases | 2 + 13 per entry |
| Resources | 2 + 12 per entry |
| Tags | 2 + 9 per entry |
| Ability grants | 1 + 10 per entry |
| Statuses | 2 + 41 per entry |
| Modifiers | 2 + 27 per entry |

**Total:** `42 + 9·P + 13·B + 12·R + 9·T + 10·G + 41·S + 27·M` bytes, for P policies, B bases,
R resources, T tags, G grants, S statuses and M modifiers. A typical NPC is a few hundred bytes.
`serialized_size` gives the exact figure.

---

## Header

| Offset | Type | Field | Value |
|---|---|---|---|
| 0 | `u32` | magic | `0x45425241`: the bytes `41 52 42 45`, "ARBE" |
| 4 | `u16` | version | `1` (`SERIAL_VERSION`) |
| 6 | `u8` | mode | `0` streaming (`serialize_entity`), `1` save (a record inside a save) |
| 7 | `u8` | reserved | `0` (read and ignored) |
| 8 | `u64` | template | stable id of the entity's template; `0` for the blank template |
| 16 | `u64` | handle | the handle the entity had when serialized; informative only (deserializing gives a new one) |

## Entity fields

| Offset | Type | Field | Value |
|---|---|---|---|
| 24 | `u8` | flags | bit 0: dormant. Other bits are 0. |
| 25 | `u8` | default policy | the entity's reaction policy for all its reactions: `0` Ask, `1` Always, `2` Never |
| 26 | `u8` | policy count | number of per-reaction policies that follow, at most `ARBITER_MAX_POLICIES` (8) |

## Reaction policies

`policy count` entries, in the order they were set:

| Type | Field | Value |
|---|---|---|
| `u64` | status | stable id of the status (or passive) whose reactions this answers |
| `u8` | policy | `1` Always or `2` Never (`0` Ask is never written: it removes an entry) |

## Order key

| Type | Field | Value |
|---|---|---|
| `i32` | order key | the entity's `set_order` key: listeners of equal priority run in ascending key order; `0` when never set |

## Attribute bases

| Type | Field |
|---|---|
| `u16` | count |

Then one entry per non-derived attribute of the serializing content, in declaration order:

| Type | Field | Value |
|---|---|---|
| `u64` | attribute | stable id |
| `u8` | storage | `0` integral (a whole number), `1` fractional (Q16.16): the attribute's precision when serialized |
| `i32` | base | the stored base, in that form |

Derived attributes have no base and are not written. Every non-derived attribute is written,
including those still at their template value. Writing the storage kind lets a deserialization convert
the base when the attribute's precision changed since (see *Reading rules*).

## Resources

| Type | Field |
|---|---|
| `u16` | count |

Then one entry per resource of the serializing content, in declaration order (family members
included):

| Type | Field | Value |
|---|---|---|
| `u64` | resource | stable id |
| `i32` | value | the current value, a whole number |

## Tags

| Type | Field |
|---|---|
| `u16` | count |

Then one entry per tag the entity holds on its own, in tag declaration order:

| Type | Field | Value |
|---|---|---|
| `u64` | tag | stable id (full path) |
| `u8` | count | how many times it was added: from the template, by the API and by effects |

Tags its statuses grant are **not** counted here: they come back with the statuses. Only tags
held directly are written, not their ancestors (holding `state.marked.badly` implies `state`).

## Ability grants

| Type | Field |
|---|---|
| `u8` | count (at most `ARBITER_MAX_ENTITY_ABILITIES`, 32) |

Then one entry per ability granted to the entity on its own, in order of first grant:

| Type | Field | Value |
|---|---|---|
| `u64` | ability | stable id |
| `u16` | count | how many grants: from the template, by the API and by effects |

As with tags, grants from its statuses are left out.

## Statuses

| Type | Field |
|---|---|
| `u16` | count, S |

Then one 41-byte entry per status instance, in the order they were applied (the entity's status
list). An entry's position, 0 to S − 1, is how the anchor and modifier fields below refer to it.

| Offset in entry | Type | Field | Value |
|---|---|---|---|
| 0 | `u64` | status | stable id |
| 8 | `u16` | stacks | 1 or more |
| 10 | `i32` | remaining | a counted duration's occurrences left (`N per Event`); 0 otherwise |
| 14 | `i64` | power | `Number` (Q48.16); 0 when the status has no `power` |
| 22 | `i64` | expires | a timed duration's end, as a time of its clock (`N of Clock`, Q48.16); 0 otherwise |
| 30 | `u8` | source kind | see below |
| 31 | `u64` | source | the source's handle, for kinds 2 and 3; 0 otherwise |
| 39 | `i16` | anchor | position of the instance this one is linked to (`ends_with`) in this list; `-1` for none |

**Source kinds:**

| Value | Meaning | When deserialized |
|---|---|---|
| `0` | none | no source |
| `1` | the entity itself (template passives, self-applied) | the new handle |
| `2` | another entity, alive when serialized | reconnected if that handle is still alive in the deserializing system; otherwise kept stale, and the instance's `on source_lost` runs during the deserialization |
| `3` | another entity, already gone when serialized (its `on source_lost` has run) | kept stale, nothing runs |

A status linked to an anchor on **another** entity is not written (it ends when the entity is
unloaded), so every `anchor` refers to a status of this record.

## Modifiers

| Type | Field |
|---|---|
| `u16` | count |

Then one 27-byte entry per modifier on the entity's attributes: grouped by attribute in
declaration order, and within an attribute in the order the pipeline folds them (which `last`
buckets depend on). Modifiers of statuses that were not written are left out.

| Offset in entry | Type | Field | Value |
|---|---|---|---|
| 0 | `u64` | attribute | stable id |
| 8 | `u64` | bucket | stable id of the bucket's name alone (`stable_id("flat")`), so the bucket is found again in whatever order the pipeline lists its buckets, or in another pipeline with a bucket of that name |
| 16 | `u8` | live | `1` for a live modifier (`live_modifiers { }`), `0` otherwise |
| 17 | `i64` | value | `Number` (Q48.16): the snapshot value; 0 for live modifiers (evaluated on read) |
| 25 | `i16` | origin | position of the granting status in the status list; `-1` for a modifier added through the API |

---

## Example

An entity with one status from another entity, an API tag and a resource changed, in this
content:

```odin
Stat :: pipeline { flat: sum, result = base + flat }
strength :: attribute { pipeline = Stat, base = 10 }
hp       :: resource { max = 20 }
state    :: tag { marked }
Turn_Ended :: event(entity: Entity)
Hexed    :: status { duration = 3 per Turn_Ended(owner), modifiers { strength.flat = 2 } }
```

```odin
caster := arb.spawn(sys)                          // e1.1
e      := arb.spawn(sys)                          // e2.1
arb.apply_status(sys, e, hexed, caster)
arb.add_tag(sys, e, marked)
arb.resource_set(sys, e, hp, arb.num(13))
n, _ := arb.serialize_entity(sys, e, buf[:])         // n = 144
```

| Offset | Bytes | Meaning |
|---|---|---|
| 0 | `41 52 42 45` | magic "ARBE" |
| 4 | `01 00` | version 1 |
| 6 | `00` | mode: streaming |
| 7 | `00` | reserved |
| 8 | `00 00 00 00 00 00 00 00` | template: blank |
| 16 | `02 00 00 00 01 00 00 00` | handle e2.1 (idx 2, gen 1) |
| 24 | `00` | flags: not dormant |
| 25 | `00` | default policy: Ask |
| 26 | `00` | 0 per-reaction policies |
| 27 | `00 00 00 00` | order key 0 (never set) |
| 31 | `01 00` | 1 attribute base |
| 33 | `71 69 2a b0 f4 47 6d 8b` | `demo::strength` |
| 41 | `00` | integral |
| 42 | `0a 00 00 00` | base 10 |
| 46 | `01 00` | 1 resource |
| 48 | `b2 90 7f 50 41 f2 a4 bf` | `demo::hp` |
| 56 | `0d 00 00 00` | value 13 |
| 60 | `01 00` | 1 tag |
| 62 | `f5 26 33 9a 71 f4 67 cd` | `demo::state.marked` |
| 70 | `01` | added once |
| 71 | `00` | 0 ability grants |
| 72 | `01 00` | 1 status |
| 74 | `e4 6d fd cf 2a 65 a5 6a` | `demo::Hexed` |
| 82 | `01 00` | 1 stack |
| 84 | `03 00 00 00` | 3 left (`3 per Turn_Ended(owner)`) |
| 88 | `00 00 00 00 00 00 00 00` | power 0 |
| 96 | `00 00 00 00 00 00 00 00` | no expiry (not timed) |
| 104 | `02` | source: another entity |
| 105 | `01 00 00 00 01 00 00 00` | e1.1 |
| 113 | `ff ff` | no anchor |
| 115 | `01 00` | 1 modifier |
| 117 | `71 69 2a b0 f4 47 6d 8b` | on `demo::strength` |
| 125 | `d5 8b 1a 20 20 80 72 51` | bucket `flat` |
| 133 | `00` | not live |
| 134 | `00 00 02 00 00 00 00 00` | value 2 (0x20000 in Q48.16) |
| 142 | `00 00` | granted by status 0 (Hexed) |

Total: 42 + 13 (B=1) + 12 (R=1) + 9 (T=1) + 41 (S=1) + 27 (M=1) = 144 bytes.

---

## Reading rules

Deserialization first checks the whole record, then creates the entity; nothing is created when a check
fails (`.Invalid_Argument`):
- the magic and the version match exactly;
- the record ends exactly at the end of the data (no missing or trailing bytes);
- the template's stable id is `0` or a loaded template;
- policies are `0`–`2`, and there are at most 8 per-reaction ones;
- storage kinds are `0` or `1`;
- source kinds are `0`–`3`; anchors and origins are `-1` or a position in the status list;
- the status count is at most half of `ARBITER_MAX_STATUS_INST` (the deserialization's scratch space).

Content that changed since it was serialized is handled entry by entry:
- **A definition no longer loaded** (attribute, resource, tag, ability, status, a policy's status)
  drops its entry, with a `Definition_Dropped` log record: `warning: deserialize e3.1: Status
  6aa5652acffd6de4 is not loaded (dropped)`. A dropped status also drops its modifiers.
- **Derived attributes** ignore a saved base (one may have become derived).
- **An attribute whose precision changed** gets its base converted: a whole number becomes the
  same value in Q16.16; a Q16.16 value is rounded with the attribute's `rounding` (`.Floor` by
  default).
- **A modifier's bucket** is looked up by name in the attribute's current pipeline. If no bucket
  of that name is left, the modifier is dropped with a `Definition_Dropped` record: `warning:
  import e3.1: bucket 51728020201a8bd5 of test::strength is not loaded (modifier dropped)`.
- **Attributes and resources added since** start as for a spawn from the template: the
  template's base; resources at their max.
- **Values are brought back in range:** resources are clamped to their current bounds, stacks to
  `[1, max_stacks]`, durations to at least 1 (0 for a status now permanent).
- **A status's modifiers** are matched with its current definition: each saved modifier takes
  the place of the next definition modifier with the same attribute, bucket and kind (live or
  not). Saved ones without a match are dropped; definition modifiers without a saved value are
  evaluated when deserialized.
- **Status listeners, live modifiers, and status tags and abilities** always come from the
  current definitions.

## Save mode

A record inside a save (mode `1`) has the same layout, plus the entity's identity and everything
a streaming record leaves out:

| Where | Added | Type | Value |
|---|---|---|---|
| after the header's handle (offset 24) | seq | `u32` | the entity's creation sequence |
| each status entry, after its anchor | handle | `u64` | the instance's own handle (slot low, generation high) |
| | seq | `u32` | its creation sequence |
| | first listener | `u32` | the seq of its first listener (0: none); the others follow it |
| each modifier entry, after its origin | handle | `u64` | the modifier's own handle |

- **Every status** is written, including those linked to another entity's anchor.
- **Anchors** are written as `-1` here: the save's link section gives every link, across
  entities, in order.
- **The entity's handle** is its identity (it goes back to the same slot), not information.
- A save-mode record is only read inside a save; `deserialize_entity` refuses it.

## Saves

A save is the world around its entities, then their records, then the links between them:

| Section | Contents |
|---|---|
| header | `u32` magic `0x53425241` ("ARBS"), `u16` `SAVE_VERSION` (1), `u16` reserved, `u8` key length + the stable-id key's bytes (`arb-stable-id-v1`), `u64` content fingerprint |
| world | RNG state (4 × `u64`), `u32` next seq, `u32` next ability-use id, `u64` log record counter, `u64` cue counter |
| pools | for entities, statuses and modifiers in turn: `u32` used length (slot 0 included), a `u32` generation per slot from 1, `u32` free count, then the free slots in free-list order (`u32` each) |
| entities | `u32` count, then per entity `u32` record length and its save-mode record |
| links | per entity (same order): `u64` handle, `u32` count, the `u64` handles of the statuses it applied to others, in that list's order; then `u32` anchors count, per anchor: `u64` handle, `u32` count, its linked statuses' `u64` handles in order |
| clocks | `u32` timer sequence, `u16` clock count, then per clock: `u64` stable id, `i64` time (Q48.16), `u32` timer count, and per timer in heap order `i64` due time, `u32` sequence, `u64` status instance handle, `u16` what (0: the expiry; k: the status's every block k − 1) |

- **The fingerprint** is FNV-1a over every loaded definition's (kind, stable id), kind by kind;
  `save_content_matches` compares it with the content loaded now.
- **Pools** restore each slot's generation, including free slots, and the free list's order: the
  next spawn after loading gets the handle it would have had.
- **Links** exist because two lists are not always in creation order: a takeover moves a status
  to the end of its new source's list, and a refresh relinks a status to its anchor.
- **Clocks** keep their heaps as they are, stale timers included (a refreshed expiry, a removed
  status), so play after loading pops the same timers in the same order. A clock the content
  no longer declares is dropped with its timers.
- **The game's own time** (whose turn, the round) is not in a save: it is the game's state.
- **Not in a save:** the log's records (only its counter), cues not yet polled, budget
  high-water marks, previews, async jobs and decisions (a save is only made at idle).
- **Reading** checks the whole save first (bounds, versions, the key, each record's slots against
  the pools) and changes nothing if any check fails.

## Versioning

`SERIAL_VERSION` and `SAVE_VERSION` are both 1. Before 1.0 the formats may still change
without a version change, so a reader only reads its own version: data written by another build
may be refused. From 1.0 on, a version changes whenever its layout does, and a later reader keeps
reading earlier versions. The reserved bytes and the unused flag bits are written as 0 so they
can carry meaning later without a version change for readers that ignore them.
