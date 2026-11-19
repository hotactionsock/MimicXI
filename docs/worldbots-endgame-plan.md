# World bots: the endgame loop - plan (first pass)

Status: proposal, nothing built yet. Written 2026-11-16 against `694c184122`.

## Where things stand

| Area | What exists | What it means here |
|---|---|---|
| Jobs | One **career** job per bot, plus an optional **second career** sharing its gear (`worldbots_jobs.lua`); feeders to unlock advanced jobs; subjob kept at half by `SUB_LAG`; `SUBJOB_META` per main | The 2-5 "mains" model replaces career + second career; subs become chosen per *activity*, not fixed |
| Linkshells | Formed from friendships, leader + officers, invites, kicks, rivalries, real in-game pearls (`worldbots_linkshell.lua`, server vars `WB_LS_*`) | The LS is the endgame unit: leader decides, members follow. Needs ranks (HNM), a bank, a calendar |
| NM camps | Lottery placeholders, timed windows, ??? pops, solo/party difficulty, claim etiquette (`worldbots_nm.lua`) | Tier 1 and 4 (gear NMs, open-world HNMs) are LS-sized versions of this |
| Battlefields | Orb -> team -> travel -> enter -> fight -> crate, runs swept, job-aware recruiting (`worldbots_bcnm.lua`) | Tier 3 and 5 (KSNMs) are this with Kindred's Seal orbs and composition rules |
| Content data | All 14 Dynamis zones + `dynamis.lua`; hourglasses (4236/4237); Dynamis currency; all 15 relic chains, every stage (e.g. 18266 Relic Dagger -> 18267 -> 18268 -> 18269 -> 18270 Mandau (75)); relic armour; KS orbs (Clotho 1175, Lachesis 1178, Atropos 1180, Themis 1553); King Arthro, Charybdis, Roc, Fafnir, Adamantoise, Behemoth, Simurgh, Serket... | Everything needed exists - no new item data |
| Dynamis entry | `xi.dynamis.entryNpcOnEventFinish` sets `Dynamis_Entry`, then `setPos(enterPos)`; `zoneOnZoneIn` grants the 60-min DYNAMIS effect | Bots skip hourglass/rank/missions: set the char var, move them in. Same timer, same ejection |

**The blocker is population, not code: 17 of 590 bots are 66+, 4 are 75.**
Two linkshells have 6 members at 66+ each (one with two 75s); one more has 3.
No linkshell can field an 18-person Dynamis today, or a full KSNM. The
plan below works at small scale first, and section 9 asks how you want to
get there.

## 1. Mains and supports (jobs rework)

Replace "career + second career" with a **main cluster** of 2-5 jobs, chosen
once (re-rolled only by the existing reroll mechanism):

* **How a bot picks** (weights per personality, stored as char vars):
  * *by preference* - a role it likes (damage / healing / tanking / support),
    mains drawn from that role (e.g. damage: WAR, DRK, SAM, DRG...);
  * *by gear group* - jobs sharing armour (`GEAR_SHARE`: SAM/NIN/MNK, WAR/DRK/PLD,
    WHM/BLM/SCH...), so one wardrobe serves all its mains;
  * *at random* - any 2-5 handed-out jobs.
* **Count**: 2-5, weighted towards 2-3 (5 is the dedicated "plays everything" player).
* **Levelling**: the first main as today (feeders included); the others
  follow it as the second career does now (trail by N levels, catch up).
* **Supports**: subjobs are levelled because a main needs them, from a
  per-main menu of *scenarios* rather than one fixed meta:

| Sub | Scenario it covers |
|---|---|
| /DNC | waltzes (self-heal), Drain Samba - solo and duo play |
| /NIN | dual wield, Utsusemi - tanks and melee needing shadows |
| /WAR | Double Attack, Berserk - melee damage |
| /SAM | Hasso, Meditate, Seigan - two-handed weapons, TP |
| /DRG | accuracy (Jump, traits), Ancient Circle - vs dragons |
| /WHM, /RDM, /BLM, /SCH | cures, refresh, utility - mages and hybrids |

  The **activity picks the sub** (a KSNM tank wants /NIN, an HNM melee /WAR or
  /SAM, a Dynamis puller /DNC...), and a bot keeps the 2-3 most useful subs for
  its mains levelled to half (not every combination). `SUBJOB_META` becomes
  per-main *ordered options with a reason*, and the team builder (section 4)
  asks for a sub.

## 2. Linkshells: ranks, the HNM roster, the bank

New per-LS state (server vars like the rest, `WB_LS_<id>_*`, or a small
`world_bot_ls_*` table if lists get big - recommended: tables):

* **HNM roster** - the leader marks 75s (any of their mains at 75) as **HNM**.
  An HNM member favours LS endgame over everything except logging off:
  levelling, crafting, social gatherings all yield to an LS call.
  * Unmarked 66+ members can still join Dynamis (section 6), below HNM members.
* **Standing** - time in the LS (`WB_LSJ_<charid>` exists) plus attendance:
  each LS event attended adds points. Used for loot priority and the
  Gjallarhorn rule ("long-standing member").
* **LS bank** - Dynamis currency and gil pooled from members (section 6).
* **Calendar** - the leader schedules the next activity: what, where, when,
  and who's called. One event at a time per LS for the first pass.

## 3. The leader's decisions

Every LS check (as `linkshell.manage`, every few minutes), the leader:

1. **Reads the roster**: HNM members online, their mains and levels, what
   gear each main still wants (from the existing gear-upgrade logic).
2. **Picks an activity** from the tiers it can field (section 5), weighing
   *who would benefit*: a King Arthro camp if two melee want Speed Belt; Roc
   if the WHMs want Dryad Staff; Dynamis if relic progress is waiting.
3. **Schedules it** a little ahead (5-15 min) so members can stop what
   they're doing, travel, and change jobs.
4. **Builds the team** (section 4) and calls it.
5. **Runs it** (the activity runner), then **shares the loot** (section 7) and
   writes the story (section 8).

## 4. Team building and composition rules

The leader assigns each called member **one of their mains + a sub**:

* **Hard rules** per activity type - no run without them:
  * KSNM: at least 1 tank (PLD / NIN / RUN), 1 healer (WHM / SCH / RDM),
    damage to fill;
  * HNM / open world: 1-2 tanks, 2+ healers for 18, 1 per 6 otherwise;
  * Dynamis: 1 healer per 6, a puller (THF / NIN / RNG), the rest damage;
  * gear NM camps: small - the members who want the drop, plus a healer.
* **Soft preferences**: the job the drop is for (the Speed Belt wearer
  brings the job that wants it), relic jobs (section 7), subs covering gaps
  (/NIN on a tank with no shadows...).
* Built on `bcnm.assemble` (already picks by job and level), widened from
  "who's nearby" to "LS members online", and with job changes allowed (the
  member walks to a Mog House to change, as `jobs.apply` does now).

## 5. Activity tiers

| Tier | Content | Size | Built on | First pass |
|---|---|---|---|---|
| 1 | Endgame NMs for gear (King Arthro: Speed Belt; Roc: Dryad Staff; Charybdis...) | 3-12 | `worldbots_nm.lua` camps, as an LS party/alliance | **Yes** |
| 2 | Dynamis | up to 18 (alliance) | new runner, `dynamis.lua` zones | **Yes, scaled** |
| 3 | KSNM (non-Themis: Clotho, Lachesis, Atropos orbs) | 6 | `worldbots_bcnm.lua` + Kindred's Seal orbs | Yes |
| 4 | Open-world HNMs (Fafnir, Adamantoise, Behemoth) | 12-18 | NM camps (timed windows), alliance | Later |
| 5 | KSNM 18 (Themis) | 18 | battlefield runner, alliance | Later |

Unlock order follows what the LS can field: a tier is open when the roster
meets its composition rules and level. With today's numbers, tiers 1 and 3
are reachable for two LSs, and Dynamis only at small scale.

## 6. Dynamis

* **Hourglass**: members called for the run each chip in gil towards a
  Perpetual Hourglass (bought by the leader at the real NPC price); recorded
  as LS bank contributions.
* **Entry**: the leader "uses" it; everyone called goes in through the
  existing path - `Dynamis_Entry` set, `setPos(enterPos)`, the 60-minute
  DYNAMIS effect from `zoneOnZoneIn`. **No rank 6, no missions, no vials** for
  bots (real players unchanged).
* **Who goes**: any LS member 66+, **HNM members first**, then by standing.
* **Inside**: kill waves, time extensions, the megaboss when ready -
  extending the party/NM fighting AI to a moving alliance (the hardest new
  AI work here).
* **Treasure**: currency and relic armour drop into the **LS bank**; armour is
  handed out by priority (section 7), HNM members first.
* **Zone choice**: by what the relic plan needs (each city/beastman zone
  drops different currency/armour) and the alliance size.

## 7. Relics and loot

* **Simulated progress**: each relic job's weapon advances through the
  real stages (Relic -> stage 2 -> Dynamis -> stage 4 -> 75) as LS Dynamis
  currency and runs accumulate - a per-member progress counter, the item
  swapped for the next stage at each threshold (no quests; tuned so a
  relic takes many runs).
* **Who's worked on**: the leader first, then members by standing, with
  **utility first** (a support relic over a fourth damage one).
* **Gjallarhorn**: preferred over other relics, but only for a BRD with
  long standing (e.g. 30+ days in the LS and regular attendance).
* **A relic changes the bot**: whoever holds a relic weapon plays that job
  as its main almost always (`jobs` weights it heavily).
* **Relic armour**: HNM members first, then other members by standing,
  for the jobs among their mains.

## 8. Stories (LS vs LS)

The point is narratives about linkshells competing for the same content:

* **Rivalries already exist** between LSs (`linkshell.addRivalry`): two LSs
  camping the same HNM, a claim lost, a kill stolen - each moves it.
* **Log events** for the website and ticker: an LS calls an event, sets
  out, claims, wins / loses / wipes, relic stage reached, "X's LS took
  Fafnir from Y's LS", first relic on the server...
* **Website**: an LS page section for its roster (HNM marks), bank, relic
  progress, recent events; the ticker gets LS headlines; the Chronicle
  gets an "LS race" story when two LSs chase the same target.

## 9. Decisions needed before building

1. **Population**: with 4 bots at 75, how should the endgame be reached?
   (a) let it come naturally (weeks of play), (b) speed up levelling for
   bots past 50, (c) a one-off "seed" that levels a cohort of existing bots
   to 75 with fitting gear, (d) start endgame at 66+ for tier 1 and 3 so
   the two strongest LSs can start now.
2. **Dynamis size**: allow smaller alliances (6-12) for the first pass, or
   wait until an LS can field 18? Can two friendly LSs ally for it?
3. **Mains migration**: re-roll every bot's jobs into the new cluster model,
   or keep current careers as the first main and add the rest?
4. **Real players**: should a real player in an LS be able to join (or
   lead) bot endgame events, or bots only for now?
5. **Relic pace**: how many Dynamis runs should a 75 relic take (retail was
   months; a few weeks of server time?).

### Decided (2026-11-16)

1. **Population**: no seeding. Tiers 1 and 3 open at **66+**; Dynamis at 66+
   too, any group size (it can be entered solo - small groups just earn less
   and risk more).
2. **Dynamis size**: no minimum. **Two friendly linkshells may join forces**
   (alliance) for any tier.
3. **Mains migration**: **keep each bot's career as its first main** and roll
   the rest of its mains.
4. **Bots only** for now - real players aren't called to LS events.
5. **Relic pace**: currency-driven; aim for **a few weeks** for a bot whose
   LS does Dynamis often (tune once drop rates are seen).

## 10. Build order (first pass)

1. **Mains & supports** (`worldbots_jobs.lua`): main cluster, per-main sub
   menu, the activity-sub hook. Re-uses the job change flow.
2. **LS endgame state** (`worldbots_linkshell.lua` + tables): HNM roster,
   standing, bank, calendar; website LS page section.
3. **Leader + team builder** (new `worldbots_endgame.lua`): pick activity,
   composition rules, assign mains/subs, call members (HNM priority).
4. **Tier 1 - LS NM camps** on `worldbots_nm.lua` (King Arthro, Roc...),
   loot by priority, stories.
5. **Tier 3 - KSNM** on `worldbots_bcnm.lua` (Kindred's Seal orbs, rules).
6. **Tier 2 - Dynamis** (entry bypass, alliance AI, bank, relic simulation).
7. Tiers 4-5 once there are enough 75s.

Each step is playable on its own and shows on the website as it lands.
