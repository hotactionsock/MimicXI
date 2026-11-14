# FatePos - FATE survey tool

Fills in the ~870 unsurveyed positions (`{ 0, 0, 0, 0 }, -- TODO: !pos survey NN`)
across `scripts/globals/fate_zones/*.lua` (see `FATE_AUDIT.md` at the repo root
for the full per-event checklist) without hand-copying coordinates between the
game client and a text editor.

Two pieces:

## 1. `ashita_addon/fatepos/` - client-side Ashita v4 addon

Copy the `fatepos` folder into your Ashita `addons/` directory, then
`/addon load fatepos` (or add it to your Ashita profile so it loads
automatically).

It does **not** read raw game memory. It watches the chat log for the exact
line the server's own `!pos` GM command prints
(`scripts/commands/pos.lua`) and writes the parsed X/Y/Z/Rot/Zone to
`addons/fatepos/live.json`. Since the numbers come straight from the server's
own reply, there's no memory-offset guessing and no rotation-unit ambiguity.

Workflow in-game: stand where you want to survey, type `!pos` (or
`/fatepos capture`, which best-effort tries to send `!pos` for you - if it
doesn't fire on your build, typing `!pos` manually always works). The addon
prints a confirmation and updates `live.json`.

`/fatepos status` prints the last captured reading and the file path.

## 2. `app/` - standalone desktop app (FatePosTool)

A small WinForms app (`dotnet build`, or `dotnet run`, from `tools/fatepos/app`)
that:

- Polls the addon's `live.json` for a live position readout (updates within
  ~1 second of each `!pos`).
- Loads a `fate_zones/*.lua` file and lists its FATEs by name. Selecting one
  shows just that event's fillable slots - area coords, entry NPC pos, map
  grid reference, and each mob group's spawn points - mirroring the checklist
  in `FATE_AUDIT.md`, with placeholders flagged in red.
- The "FATE settings" panel next to the list edits an existing event's level,
  duration, progress value, objective type/count, and EXP rewards
  (victory/fail x gold/silver/bronze) in place - each a surgical replace of
  just that value, same as position edits. Selecting the Area slot also shows
  its radius as an editable field alongside X/Y/Z. Boss events also get a
  "Boss stars" dropdown (1-3; written as `bossStars`, inserted after `isBoss` when
  missing) and the New FATE dialog has the same field. Chaining and boss status
  are shown for context but aren't editable yet (see below).
- Lets you capture the live reading into the selected slot, tweak it if
  needed, and write it straight into that exact spot in the `.lua` file -
  as a surgical text edit that only touches that one tuple (plus its trailing
  `-- !pos x y z zone` comment, matching the file's existing convention).
  Every other line, comment, and piece of formatting in the file is left
  exactly as it was.
- Warns if the live reading's zone ID doesn't match the zone file you're
  editing (easy mistake if you forgot to `!zone` back after testing
  something else).

**The app edits `.lua` source files on disk directly** (not the running
server - the server process never touches its own scripts). Before its first
write to a given file in a session it makes a one-time `<file>.lua.bak` copy.
Git is still the real safety net: run `git diff` on the zone file after a
survey session before committing, the same as any other hand edit.

### Randomizing spawn points (navmesh-aware)

Selecting any spawn-point slot shows a "Randomize spawn points" panel. It
defaults the center to the event's surveyed entry pos (or area center),
radius to the event's area radius, and count to however many slots in that
mob group are still unfilled. "Copy command" puts a
`!posrandom <radius> <count> <x> <y> <z>` on your clipboard - a new GM
command (`scripts/commands/posrandom.lua`) that calls the exact same
`zone:getRandomNavmeshPoint()` the live FATE spawner uses, so every point is
guaranteed walkable. Run it in-game, then "Apply batch to group" fills as
many of that group's remaining placeholder slots as the batch has points for.

For a quick one-off, "Randomize this spawn" rolls a random point inside the
event's Area circle (Area X/Z center + radius, Y from the area center, random
rotation) and writes it to the selected slot immediately. It's a plain disc
roll, **not** navmesh-checked, so use the `!posrandom` batch above when
walkability matters. Click it again to re-roll.

### Creating a new FATE

The "New FATE..." button next to the zone file selector opens a wizard
(Basics / Position / Mobs / Rewards & Loot tabs) covering id, name, level,
duration, chaining, boss warnings, objective type/count, area/entry position
(captured live or left as a survey placeholder), a repeatable mob-group grid,
EXP rewards, and loot.

Both mob templates and loot items are picked from real, validated catalogs -
typing either field directly is disabled whenever the catalog loads, so a GM
can't reference a template or item that doesn't exist:

- **Mobs**: the leftmost "Pick..." button per row opens a search dialog over
  every `templateName` in every zone's `data/zones/<zone>/mobs.yaml` (~13,800
  entries across the whole server, not just the zone you're editing - a mob
  group is free to borrow another zone's template). Picking one from a
  different zone than the one you're authoring automatically writes
  `templateZoneId` alongside `templateName`, matching how the engine expects
  a cross-zone borrow to be declared.
- **Loot**: a repeatable grid - "Pick..." opens a search dialog over every
  `xi.item` constant in `scripts/enum/item.lua` (~12,900 items). Weight isn't
  typed as a raw number; instead a "Tier" dropdown offers Common/Uncommon/
  Rare/Very Rare/Extremely Rare, mapped to the exact weights
  (240/150/100/50/10 out of 1000) documented at the top of every
  `fate_zones/*.lua` file, so generated loot always matches the convention
  every hand-authored event already uses. Tier is disabled for the
  "Guaranteed" band, which always drops regardless of weight.

If either catalog can't be found (fate_zones folder path isn't set to
somewhere inside the repo), that field falls back to free-typed and
unvalidated rather than blocking mob/loot entry entirely - a status label
above each grid says which mode it's in.

A mob group set to "navmesh random" gets an empty `spawnPoints = {}` and
needs no further authoring - the engine rolls a new valid point every spawn.
A group left on manual survey gets N `TODO: !pos survey` placeholders that
show up in the main slot list immediately, ready for the normal capture flow
or the randomize-and-bake-in batch above.

### Not yet handled

- `mob_groups verified` and `Tested in-game` from the `FATE_AUDIT.md`
  checklist stay manual (mob templates and loot items are now validated
  against real catalogs, but balance/tuning still needs a human).
- Map grid reference (`mapPos`, e.g. `"I-8"`) is typed in by hand - it's read
  off the client's minimap overlay, not derivable from X/Y/Z.
- `defend` and `collect` objective types can be selected, but their extra
  data (defense posts, collection points) isn't generated - only the
  `objective` block itself is written correctly for those.
- Editing an existing FATE's chaining (`chainOnly`/`chainOnWin`), boss status,
  mob composition (adding/removing/reordering mob groups or templates), and
  loot isn't supported yet - those are shown read-only for context. Editable
  today: level, duration, progress value, objective type/count, EXP rewards,
  and every position (area/entry/spawn points, including radius). Creating a
  brand-new FATE from scratch still covers all of it via "New FATE...".

### Setup

1. Build: `dotnet build tools/fatepos/app` (or open the folder and
   `dotnet run`).
2. On first launch, browse to your Ashita addon's `live.json` and to
   `scripts/globals/fate_zones`, then click "Save paths" - they're
   remembered for next time.
