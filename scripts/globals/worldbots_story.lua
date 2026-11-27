-----------------------------------
-- xi.worldbots.story - Storylines: memory, desires, threads and beats.
--
-- The world bots already have personalities and feelings for each other
-- (worldbots_relations.lua). Storylines add the rest of a story:
--   memory   - what a bot remembers about someone or something, and how
--              strongly (fades slowly): a mentor, a bad party, a zone it
--              died in, a job it enjoys, an item it was passed over for.
--              Places it died or did well are worldbots_memory.lua's
--              (GetBotMemory) - this is everything else.
--   desires  - what it wants beyond its current goal: a main job, an item,
--              a linkshell, to help a friend, to get even.
--   threads  - a storyline: a kind (mentorship, feud, gear quest...), a
--              cast, a stage, an outcome. Opened, moved on and closed by
--              the systems that drive each kind of story.
--   beats    - the moments of a story, logged to world_bot_log (category
--              'story') with a notability 1-5: the website's chapters and
--              the day's recap ("Today's events") are built from them.
-- Stored by the engine (src/map/utils/botstory.h, sql/world_bot_story.sql).
--
-- This module is the foundation (Phase 0): the API the story systems use,
-- and the upkeep (memories fading). The encounters that make stories come
-- next (worldbots_story_* modules).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.story = xi.worldbots.story or {}

local story = xi.worldbots.story

-- What a memory is about (botutils::BotStoryKind).
story.PERSON    = 1
story.ZONE      = 2
story.JOB       = 3
story.ITEM      = 4
story.LINKSHELL = 5

-- Notability of a beat: 1 a passing moment .. 5 a turning point. The profile
-- and the day's recap show 3+ (and the recap picks the highest first).
story.MINOR   = 1
story.SMALL   = 2
story.NOTABLE = 3
story.BIG     = 4
story.TURNING = 5

local DECAY_EVERY_SEC = 3600   -- memories fade once an hour...
local DECAY_FACTOR    = 0.985  -- ...by this (about a third gone in a day of no reminders)
local FORGET_BELOW    = 0.5    -- forgotten under this
local DESIRE_CACHE_SEC = 120   -- a bot's desires re-read this often (they're asked for a lot)

story.desireCache = story.desireCache or {} -- charId -> { at, list }

local function bound()
    return RememberBotStory ~= nil -- (the engine's side: a build without it does nothing here)
end

-----------------------------------
-- Memory
-----------------------------------

-- Adds to (or takes from) what charId remembers about kind/ref. Returns the
-- new weight (-100 .. 100).
function story.remember(charId, kind, ref, tag, delta)
    if not bound() or charId == nil or ref == nil or tag == nil then
        return 0
    end
    return RememberBotStory(charId, kind, ref, tag, delta or 1)
end

-- What it remembers (kind/ref nil: everything): { { kind, ref, tag, weight, ts } }.
function story.memories(charId, kind, ref)
    if not bound() then
        return {}
    end
    return GetBotStoryMemories(charId, kind or 0, ref or 0) or {}
end

-- How strongly it remembers tag about kind/ref (0 if not at all).
function story.recall(charId, kind, ref, tag)
    for _, m in ipairs(story.memories(charId, kind, ref)) do
        if m.tag == tag then
            return m.weight
        end
    end
    return 0
end

-- Everyone who remembers tag about kind/ref: { { charId, weight } } (who
-- calls X their mentor, who thinks X is a bad partier - gossip reads this).
function story.rememberedBy(kind, ref, tag)
    if not bound() then
        return {}
    end
    return GetBotStoryRememberedBy(kind, ref, tag) or {}
end

-----------------------------------
-- Desires
-----------------------------------

-- Sets a desire's strength (0 .. 100; <= 0 drops it).
function story.want(charId, kind, target, strength)
    if not bound() then
        return
    end
    SetBotDesire(charId, kind, tostring(target), strength)
    story.desireCache[charId] = nil
end

-- Adds to a desire (creating it), returns the new strength.
function story.wantMore(charId, kind, target, delta)
    local now = story.wanting(charId, kind, target)
    local strength = math.max(0, math.min(100, now + delta))
    story.want(charId, kind, target, strength)
    return strength
end

-- Its desires, strongest first: { { kind, target, strength, since } } (cached).
function story.desires(charId)
    if not bound() then
        return {}
    end
    local now = GetSystemTime()
    local c = story.desireCache[charId]
    if c == nil or now - c.at >= DESIRE_CACHE_SEC then
        c = { at = now, list = GetBotDesires(charId) or {} }
        story.desireCache[charId] = c
    end
    return c.list
end

-- How much it wants kind/target (0: not at all).
function story.wanting(charId, kind, target)
    target = tostring(target)
    for _, d in ipairs(story.desires(charId)) do
        if d.kind == kind and d.target == target then
            return d.strength
        end
    end
    return 0
end

-----------------------------------
-- Threads and beats
-----------------------------------

local function castString(cast)
    local ids = {}
    for _, id in ipairs(cast or {}) do
        table.insert(ids, tostring(id))
    end
    return table.concat(ids, ',')
end

-- A thread's data is a flat table of strings and numbers, kept as k=v;k=v.
local function packData(data)
    local parts = {}
    for k, v in pairs(data or {}) do
        local s = tostring(v):gsub('[;=]', ' ')
        table.insert(parts, tostring(k) .. '=' .. s)
    end
    table.sort(parts)
    return table.concat(parts, ';')
end

local function unpackData(s)
    local data = {}
    for k, v in tostring(s or ''):gmatch('([^;=]+)=([^;]*)') do
        data[k] = tonumber(v) or v
    end
    return data
end

-- A beat: one moment of a story, on the bot's log (and so its profile and
-- the day's recap). notability 1-5 (story.MINOR .. story.TURNING); thread
-- and cast optional.
function story.beat(charId, event, message, notability, thread, cast, facts)
    local data = {}
    for k, v in pairs(facts or {}) do
        data[k] = v
    end
    data.note   = notability or story.SMALL
    data.thread = thread
    data.cast   = cast and castString(cast) or nil
    local level = (notability or 0) >= story.NOTABLE and 2 or 3 -- (notable / detail: map.WORLDBOTS_LOG_LEVEL decides what's kept)
    if LogBotEvent then
        LogBotEvent(charId, level, 'story', event, message, data)
    end
end

-- A new storyline. cast: charids in it (the owner first). Returns its id.
function story.open(kind, owner, cast, stage, title, data)
    if not bound() then
        return 0
    end
    local all = { owner }
    for _, id in ipairs(cast or {}) do
        if id ~= owner then
            table.insert(all, id)
        end
    end
    return StartBotThread(kind, owner, castString(all), stage or 'begun', title or '', packData(data))
end

-- Moves a storyline on (stage, title, data - nil: unchanged).
function story.advance(thread, stage, title, data)
    if not bound() or thread == nil or thread.id == nil then
        return
    end
    thread.stage = stage or thread.stage
    thread.title = title or thread.title
    if data then
        for k, v in pairs(data) do
            thread.data[k] = v
        end
    end
    UpdateBotThread(thread.id, thread.stage, thread.title, packData(thread.data), 0, '')
end

-- Ends a storyline with an outcome (a few words: 'graduated', 'fell out').
function story.close(thread, outcome, title)
    if not bound() or thread == nil or thread.id == nil then
        return
    end
    thread.title = title or thread.title
    UpdateBotThread(thread.id, 'ended', thread.title, packData(thread.data), GetSystemTime(), outcome or '')
end

-- Its storylines (owned or in the cast), newest first: { { id, kind, owner,
-- cast = { ids }, stage, title, data = {}, started, updated, ended, outcome } }.
function story.threads(charId, openOnly, limit)
    if not bound() then
        return {}
    end
    local out = {}
    for _, t in ipairs(GetBotThreads(charId, openOnly == true, limit or 20) or {}) do
        local ids = {}
        for id in tostring(t.cast or ''):gmatch('%d+') do
            table.insert(ids, tonumber(id))
        end
        t.cast = ids
        t.data = unpackData(t.data)
        table.insert(out, t)
    end
    return out
end

-- Its open storyline of this kind with this other bot in it (nil if none).
function story.threadWith(charId, kind, otherId)
    for _, t in ipairs(story.threads(charId, true, 30)) do
        if t.kind == kind then
            for _, id in ipairs(t.cast) do
                if id == otherId then
                    return t
                end
            end
        end
    end
    return nil
end

-----------------------------------
-- Upkeep (from each bot's tick: worldbots.lua)
-----------------------------------

-- Memories fade, once an hour for the whole world (whichever bot's tick
-- comes first; a server variable so a reload or a second zone doesn't
-- repeat it).
function story.tick(bot, charId, state, now)
    if not bound() or now < (story.nextDecayAt or 0) then
        return
    end
    story.nextDecayAt = now + 60
    local due = GetServerVariable('WB_STORY_DECAY_AT')
    if now >= due then
        SetServerVariable('WB_STORY_DECAY_AT', now + DECAY_EVERY_SEC)
        DecayBotStoryMemories(DECAY_FACTOR, FORGET_BELOW)
    end
end
