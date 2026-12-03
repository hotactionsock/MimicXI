-----------------------------------
-- World bot names (Overhauled multi-archetype MMO generator)
--
-- Produces authentic, diverse, 2000s-era FFXI / MMO player names across five
-- distinct archetypes — with ZERO prefix/suffix hacks ('jr', 'xi', 'ffxi',
-- 'san', 'Sir', 'Kid', 'Neo', 'X', doubled-letter clones) and ZERO duplicate
-- root variants like Interceptor + Kidinterceptor:
--   1. Curated MMO gamer handles & quirky food/nature/craft handles
--   2. Combinatorial two-root fantasy/MMO compounds (2,500+ clean combos)
--   3. Gender-aware classical / real-world / mythic player names
--   4. Authentic Japanese single-word player handles (JP server flavour)
--   5. Structured fantasy phonetic generator (10,000+ natural names)
--
-- Reserved names are always handed out first (in random order) and kept
-- exclusive from random generation. FFXI's own NPC names are left out so
-- a bot is never mistaken for an NPC.
--
-- Names must be ASCII letters only, 3-15 characters (FFXI rules).
-----------------------------------
xi = xi or {}
xi.worldbotsNames = xi.worldbotsNames or {}

-- Reserved names: always handed out first. Whenever bots are generated, any
-- name here that isn't already taken is used before anything random (in random
-- order, so who gets which is a surprise). They're also exclusive - the random
-- generators never produce one of these. Once every reserved name is in use,
-- generation carries on with the archetypes below; deleting a bot frees its
-- reserved name for the next generation.
-- Letters only, 3-15 characters. Each entry is one of:
--   'Mithrandir'                         any look (a gendered name keeps its gender)
--   { 'Mithrandir', gender = 'm' }       any look of that gender ('m' / 'f')
--   { 'Mithrandir', race = 'elvaanmale', face = '4b', size = 'large' }
--                                         always this look, every time it's generated
local RESERVED =
{
    'Fallen',
    'Doomseer',
    'Xerus',
    'Viridescent',
    'Loxley',
    'Astarta',
    'Soren',
    'Lyra',
    'Luka',
    'Milli',
    'Evil',
    'Raven',
    'Hija',
    'Canon',
    'Claude',
    'Aliks',
    'Jupiter',
    'Magmariver',
    'Xenocide',
    'Yasha',
    'Drake',
}

-----------------------------------
-- Archetype 1: Curated MMO Handles (gender-neutral)
-- Single-word gamer handles, nature/mineral/sky/craft words, and lighthearted
-- food/critter handles typical of real FFXI servers.
-----------------------------------
local HANDLES_NEUTRAL =
{
    -- Classic MMO / fantasy handles
    'Aegis', 'Alchemist', 'Anvil', 'Arbiter', 'Ashen', 'Avalon', 'Axiom',
    'Banshee', 'Basalt', 'Bastion', 'Beacon', 'Brimstone', 'Bulwark', 'Cadence',
    'Calyx', 'Cairn', 'Carver', 'Catalyst', 'Chalice', 'Cipher', 'Citadel',
    'Cobalt', 'Comet', 'Compass', 'Corvus', 'Corsair', 'Crest', 'Crimson',
    'Crucible', 'Crusader', 'Drift', 'Drifter', 'Driftwood', 'Dusk', 'Echo',
    'Eclipse', 'Ember', 'Enigma', 'Equinox', 'Fable', 'Falcon', 'Fathom',
    'Flint', 'Flux', 'Forage', 'Forge', 'Fossil', 'Frost', 'Gale', 'Gambit',
    'Gargoyle', 'Glacier', 'Glimmer', 'Glyph', 'Granite', 'Griffin', 'Grit',
    'Halberd', 'Halcyon', 'Harbinger', 'Haven', 'Hawk', 'Herald', 'Horizon',
    'Indigo', 'Ivory', 'Jackal', 'Javelin', 'Jester', 'Jinx', 'Kestrel',
    'Keystone', 'Kinetix', 'Lancer', 'Lantern', 'Ledger', 'Legacy', 'Lichen',
    'Lodestar', 'Loom', 'Lynx', 'Maelstrom', 'Mantra', 'Marrow', 'Maverick',
    'Meridian', 'Mirage', 'Monolith', 'Myriad', 'Nebula', 'Nexus', 'Nomad',
    'Nova', 'Nox', 'Oath', 'Obelisk', 'Obsidian', 'Omen', 'Onyx', 'Opal',
    'Oracle', 'Osprey', 'Outlaw', 'Palisade', 'Panther', 'Paradox', 'Paragon',
    'Pendulum', 'Phantom', 'Pilgrim', 'Pinnacle', 'Prowler', 'Pulse', 'Pyre',
    'Quarry', 'Quartz', 'Quill', 'Quiver', 'Raptor', 'Relic', 'Revenant',
    'Riddle', 'Rift', 'Riptide', 'Rook', 'Ruckus', 'Rune', 'Sable', 'Saffron',
    'Sage', 'Scepter', 'Scythe', 'Sentinel', 'Shale', 'Shard', 'Sirocco',
    'Sledge', 'Solace', 'Solstice', 'Specter', 'Spire', 'Squall', 'Starling',
    'Strider', 'Summit', 'Talon', 'Tempest', 'Tether', 'Thistle', 'Timber',
    'Tinker', 'Titan', 'Torrent', 'Trident', 'Tundra', 'Umbra', 'Valor',
    'Vanguard', 'Vector', 'Velvet', 'Verdict', 'Vesper', 'Vex', 'Vigil',
    'Vortex', 'Warden', 'Wayfarer', 'Whisper', 'Wisp', 'Wraith', 'Wren',
    'Wyvern', 'Zephyr', 'Zenith', 'Zircon',
    -- Nature, trees, gems & seasons
    'Acorn', 'Alder', 'Amber', 'Amethyst', 'Aspen', 'Azure', 'Banyan',
    'Birch', 'Bramble', 'Briar', 'Brook', 'Cedar', 'Cinder', 'Clover',
    'Copper', 'Coral', 'Cypress', 'Fern', 'Garnet', 'Hawthorn', 'Hazel',
    'Heather', 'Hemlock', 'Holly', 'Jade', 'Jasper', 'Juniper', 'Larch',
    'Laurel', 'Linden', 'Lotus', 'Maple', 'Marigold', 'Meadow', 'Moss',
    'Nettle', 'Ochre', 'Orchid', 'Pebble', 'Pine', 'Poplar', 'Prairie',
    'Rain', 'Redwood', 'Reed', 'River', 'Rowan', 'Ruby', 'Sapphire',
    'Scarlet', 'Sequoia', 'Silver', 'Slate', 'Sorrel', 'Spruce', 'Storm',
    'Sumac', 'Tansy', 'Thorn', 'Topaz', 'Vale', 'Verdant', 'Willow', 'Winter',
    -- Quirky / lighthearted real-MMO handles
    'Bento', 'Biscuit', 'Boba', 'Chili', 'Churro', 'Cinnamon', 'Crumb',
    'Dango', 'Fennel', 'Ginger', 'Gizmo', 'Gumbo', 'Gyoza', 'Kiwi',
    'Mango', 'Matcha', 'Miso', 'Mochi', 'Muffin', 'Nacho', 'Noodle',
    'Nugget', 'Nutmeg', 'Pancake', 'Paprika', 'Peaches', 'Peanut', 'Pepper',
    'Pickles', 'Pistachio', 'Pocky', 'Pretzel', 'Pudding', 'Puddle', 'Pumpkin',
    'Ramen', 'Sesame', 'Soba', 'Sprocket', 'Sprout', 'Taco', 'Tofu',
    'Toast', 'Truffle', 'Turnip', 'Udon', 'Waffle', 'Walnut', 'Wasabi', 'Yuzu',
}

-----------------------------------
-- Archetype 2: Gendered Classical, Mythic & Modern Player Names
-----------------------------------
local NAMES_FEMALE =
{
    'Adelaide', 'Aisling', 'Alina', 'Alysia', 'Amelia', 'Anika', 'Anya',
    'Aria', 'Ariadne', 'Artemis', 'Astrid', 'Athena', 'Audrey', 'Aurora',
    'Aveline', 'Beatrice', 'Bianca', 'Brielle', 'Brigid', 'Brynhild', 'Calypso',
    'Camille', 'Cassandra', 'Celeste', 'Celestia', 'Chantal', 'Clara', 'Colette',
    'Cordelia', 'Corinne', 'Dahlia', 'Daphne', 'Delilah', 'Diana', 'Eira',
    'Elara', 'Elena', 'Elise', 'Elowen', 'Emmeline', 'Esme', 'Estelle',
    'Evelyn', 'Faye', 'Fiona', 'Flora', 'Freya', 'Freyja', 'Genevieve',
    'Giselle', 'Gwendolyn', 'Hannah', 'Helena', 'Hestia', 'Ilona', 'Imogen',
    'Ingrid', 'Iris', 'Isabella', 'Isolde', 'Ivy', 'Jocelyn', 'Josephine',
    'Juliet', 'Kaela', 'Katarina', 'Kendra', 'Kira', 'Lavinia', 'Leona',
    'Lilia', 'Lillian', 'Linnea', 'Liora', 'Lorelei', 'Lucia', 'Luna',
    'Lydia', 'Madeline', 'Maeve', 'Maire', 'Maren', 'Margot', 'Marina',
    'Matilda', 'Medea', 'Melanie', 'Meredith', 'Mirabel', 'Mira', 'Morgana',
    'Morrigan', 'Nadia', 'Naomi', 'Natalia', 'Niamh', 'Nora', 'Octavia',
    'Odette', 'Olivia', 'Ophelia', 'Orla', 'Paloma', 'Pandora', 'Penelope',
    'Persephone', 'Phoebe', 'Portia', 'Quinn', 'Ramona', 'Rhea', 'Rhiannon',
    'Roisin', 'Rosalind', 'Rosaline', 'Rowena', 'Sabrina', 'Sasha', 'Scarlett',
    'Selene', 'Seraphina', 'Serena', 'Siobhan', 'Simone', 'Sonia', 'Sophia',
    'Sorcha', 'Stella', 'Sylvia', 'Tabitha', 'Talia', 'Tatiana', 'Thalia',
    'Theodora', 'Titania', 'Valeria', 'Valkyrie', 'Vanessa', 'Vera', 'Veronica',
    'Vespera', 'Victoria', 'Violet', 'Vivienne', 'Willa', 'Winona', 'Yara',
    'Yvette', 'Zara', 'Zelda',
}

local NAMES_MALE =
{
    'Achilles', 'Adrian', 'Alaric', 'Alden', 'Aldric', 'Alistair', 'Ansel',
    'Apollo', 'Archer', 'Ares', 'Arthur', 'Atlas', 'Atticus', 'August',
    'Aurelius', 'Baldur', 'Bastian', 'Bedivere', 'Bennett', 'Bjorn', 'Bram',
    'Brennan', 'Caleb', 'Callum', 'Calvin', 'Casper', 'Cassian', 'Cassius',
    'Cedric', 'Ciaran', 'Cillian', 'Cole', 'Conrad', 'Corbin', 'Cyrus',
    'Damien', 'Dante', 'Darian', 'Darius', 'Declan', 'Desmond', 'Dexter',
    'Dominic', 'Dorian', 'Duncan', 'Edmund', 'Elias', 'Elric', 'Emmett',
    'Enoch', 'Evander', 'Ewan', 'Ezra', 'Fabian', 'Felix', 'Fenris',
    'Finn', 'Fionn', 'Fletcher', 'Florian', 'Galahad', 'Gareth', 'Garrick',
    'Gavin', 'Gawain', 'Gideon', 'Godric', 'Graham', 'Grant', 'Griffin',
    'Hector', 'Heimdall', 'Henrik', 'Hermes', 'Holden', 'Horus', 'Hugo',
    'Icarus', 'Ignatius', 'Isaac', 'Ivan', 'Jasper', 'Jett', 'Jonas',
    'Joren', 'Julian', 'Kane', 'Kellan', 'Kieran', 'Knox', 'Lachlan',
    'Lancelot', 'Landon', 'Leander', 'Leif', 'Leoric', 'Liam', 'Loki',
    'Lorenzo', 'Lucian', 'Lucius', 'Magnus', 'Malcolm', 'Marcus', 'Marius',
    'Martin', 'Mateo', 'Matthias', 'Merlin', 'Miles', 'Mordred', 'Nathan',
    'Niall', 'Nolan', 'Oberon', 'Odysseus', 'Oliver', 'Orin', 'Orion',
    'Oscar', 'Osiris', 'Osric', 'Otis', 'Owen', 'Percival', 'Perseus',
    'Pierce', 'Quentin', 'Ragnar', 'Raphael', 'Reuben', 'Roderick', 'Roland',
    'Roman', 'Ronan', 'Rory', 'Rupert', 'Sebastian', 'Sigurd', 'Silas',
    'Simon', 'Stefan', 'Stellan', 'Theo', 'Theron', 'Theseus', 'Thor',
    'Tobias', 'Torin', 'Tristan', 'Tyr', 'Ulric', 'Victor', 'Vincent',
    'Warren', 'Wesley', 'Willem', 'Wulfric', 'Xavier', 'Zane',
}

-----------------------------------
-- Archetype 3: Authentic Japanese / JP-Player Single-Word Handles
-- Clean, real-sounding JP player handles (no Western+suffix hybrids).
-----------------------------------
local JP_FEMALE =
{
    'Aiko', 'Akane', 'Aoi', 'Asuka', 'Ayaka', 'Ayame', 'Chihiro', 'Chika',
    'Emi', 'Fumiko', 'Hana', 'Haruka', 'Hikari', 'Hina', 'Hinata', 'Hotaru',
    'Kaede', 'Kagura', 'Kana', 'Kasumi', 'Keiko', 'Kohaku', 'Koharu', 'Koko',
    'Mai', 'Midori', 'Mika', 'Mina', 'Misaki', 'Miyu', 'Mizuki', 'Momo',
    'Nana', 'Nanami', 'Natsuki', 'Rei', 'Reina', 'Rika', 'Rina', 'Saki',
    'Sakura', 'Sakuya', 'Sayuri', 'Shizuka', 'Tomoe', 'Tsubaki', 'Yoko',
    'Yui', 'Yuki', 'Yumi', 'Yuzuki',
}

local JP_MALE =
{
    'Akira', 'Benkei', 'Daichi', 'Daiki', 'Daisuke', 'Hattori', 'Hayato',
    'Haruki', 'Hiro', 'Hiroshi', 'Ichiro', 'Jiro', 'Kaito', 'Kazuki', 'Kazuma',
    'Kenji', 'Kenshin', 'Kensuke', 'Kenta', 'Kohei', 'Kojiro', 'Makoto',
    'Masaru', 'Musashi', 'Naoki', 'Raiden', 'Ren', 'Renji', 'Riku', 'Ryo',
    'Ryota', 'Ryuu', 'Satoshi', 'Shinji', 'Shiro', 'Shun', 'Takeshi', 'Takumi',
    'Taro', 'Tatsuya', 'Tetsu', 'Yuta', 'Yuto',
}

local JP_NEUTRAL =
{
    'Akatsuki', 'Arashi', 'Fubuki', 'Hayate', 'Hibiki', 'Hokuto', 'Inazuma',
    'Kagero', 'Kaze', 'Kitsune', 'Kurogane', 'Mikazuki', 'Raikou', 'Ronin',
    'Ryusei', 'Setsuna', 'Shigure', 'Shinobi', 'Sora', 'Tengu', 'Tenshi',
    'Tsubasa',
}

-----------------------------------
-- Archetype 4: Combinatorial Two-Root MMO Compounds (2,500+ unique combos)
-- Produces natural fantasy / MMO compound handles without ever repeating
-- a base name with a tacked-on suffix.
-----------------------------------
local COMP_FIRST =
{
    'Ash', 'Black', 'Blaze', 'Bramble', 'Bright', 'Cinder', 'Clear', 'Cloud',
    'Cold', 'Copper', 'Crow', 'Dark', 'Dawn', 'Deep', 'Dew', 'Dusk',
    'Ember', 'Ever', 'Fair', 'Fern', 'Fire', 'Flame', 'Flint', 'Fox',
    'Frost', 'Gale', 'Gold', 'Grim', 'Grey', 'Hawk', 'High', 'Hollow',
    'Iron', 'Jade', 'Lark', 'Light', 'Mist', 'Moon', 'Moss', 'Night',
    'North', 'Oak', 'Pine', 'Quick', 'Rain', 'Raven', 'Red', 'River',
    'Rose', 'Sage', 'Sea', 'Shade', 'Shadow', 'Silver', 'Sky', 'Snow',
    'South', 'Star', 'Steel', 'Stone', 'Storm', 'Sun', 'Swift', 'Thorn',
    'True', 'West', 'White', 'Wild', 'Wind', 'Winter', 'Wolf',
}

local COMP_SECOND =
{
    'bane', 'bark', 'blade', 'bloom', 'born', 'bough', 'brand', 'breaker',
    'breeze', 'brook', 'caller', 'cliff', 'cloak', 'crest', 'crow', 'drift',
    'fall', 'fang', 'feather', 'fell', 'field', 'fire', 'fist', 'flame',
    'foot', 'ford', 'forge', 'gaze', 'glade', 'grove', 'guard', 'hart',
    'haven', 'heart', 'helm', 'hill', 'hold', 'leaf', 'light', 'mane',
    'mark', 'mere', 'moor', 'peak', 'ridge', 'runner', 'scale', 'shade',
    'shield', 'song', 'spark', 'spear', 'spire', 'step', 'stride', 'strider',
    'sworn', 'thorn', 'tide', 'vale', 'walker', 'ward', 'watch', 'water',
    'weaver', 'wind', 'wing', 'wood',
}

-----------------------------------
-- Archetype 5: Structured Fantasy Phonetic Generator (10,000+ natural names)
-- Uses curated pronounceable onsets, nuclei, medial clusters, and gendered
-- endings so generated names read like real MMO characters, never keyboard mash.
-----------------------------------
local PHON_ONSET =
{
    'B', 'C', 'D', 'F', 'G', 'H', 'J', 'K', 'L', 'M', 'N', 'P', 'R', 'S', 'T', 'V', 'W', 'Z',
    'Br', 'Cr', 'Dr', 'Gr', 'Kr', 'Pr', 'Tr', 'Sh', 'Th', 'Ch', 'Al', 'Ar', 'El', 'Er', 'Il', 'Or',
}
local PHON_VOWEL = { 'a', 'e', 'i', 'o', 'u', 'ae', 'ai', 'ei', 'ia', 'io', 'ou' }
local PHON_MEDIAL =
{
    'l', 'r', 'n', 'm', 's', 't', 'd', 'k', 'v', 'z',
    'ld', 'nd', 'rd', 'rn', 'rk', 'st', 'th', 'll', 'rr', 'nn', 'ss', 'vr', 'dr', 'tr', 'lm', 'lv',
}
local PHON_END_M =
{
    'an', 'en', 'in', 'on', 'ar', 'er', 'ir', 'or', 'us', 'os', 'as', 'is', 'ek', 'ik', 'ak', 'ok', 'el', 'al', 'eth', 'ath', 'orn', 'ric', 'ian', 'ion',
}
local PHON_END_F =
{
    'a', 'ia', 'ra', 'na', 'la', 'sa', 'ta', 'va', 'yn', 'in', 'el', 'elle', 'ine', 'ina', 'ira', 'ara', 'ora', 'isa', 'ena', 'ana', 'lia', 'ria', 'nia',
}
local PHON_END_N =
{
    'en', 'is', 'el', 'ar', 'in', 'or', 'al', 'yn', 'ai', 'ei', 'ix', 'ex', 'ox', 'an', 'ir',
}

-----------------------------------
-- Gender & race lookup helpers (public API preserved)
-----------------------------------
local function asSet(list)
    local set = {}
    for _, name in ipairs(list) do
        set[name:lower()] = true
    end
    return set
end

local FEMALE = asSet(NAMES_FEMALE)
for _, name in ipairs(JP_FEMALE) do
    FEMALE[name:lower()] = true
end

local MALE = asSet(NAMES_MALE)
for _, name in ipairs(JP_MALE) do
    MALE[name:lower()] = true
end

local function genderOf(name)
    name = name:lower()
    if FEMALE[name] then
        return 'f'
    elseif MALE[name] then
        return 'm'
    end
    return nil
end

xi.worldbotsNames.genderOf = genderOf

-- Race ids (src/map/entities/char_entity.h) and their gender.
local RACE_IDS =
{
    humemale = 1, humefemale = 2, elvaanmale = 3, elvaanfemale = 4,
    tarutarumale = 5, tarutarufemale = 6, mithra = 7, galka = 8,
}
local RACE_GENDER = { 'm', 'f', 'm', 'f', 'm', 'f', 'f', 'm' }
local SIZES       = { small = 0, medium = 1, large = 2 }

xi.worldbotsNames.raceGender = function(race)
    return RACE_GENDER[race]
end

local function parseFace(face)
    if type(face) == 'number' then
        return (face >= 0 and face <= 23) and face or nil
    end

    local n, letter = tostring(face):lower():match('^(%d)([ab])$')
    n = tonumber(n)
    if n and n >= 1 and n <= 8 then
        return (n - 1) * 2 + (letter == 'b' and 1 or 0)
    end

    return nil
end

-- Reserved entries: name -> { gender, race, face, size } (any may be nil).
local reservedLook  = {}
local reservedNames = {}
for _, entry in ipairs(RESERVED) do
    local name, look = entry, {}
    if type(entry) == 'table' then
        name = entry[1]
        look.race = type(entry.race) == 'number' and entry.race or RACE_IDS[tostring(entry.race or ''):lower()]
        look.face = entry.face ~= nil and parseFace(entry.face) or nil
        look.size = type(entry.size) == 'number' and entry.size or SIZES[tostring(entry.size or ''):lower()]
        look.gender = look.race and RACE_GENDER[look.race] or entry.gender
    end

    if type(name) == 'string' then
        look.gender = look.gender or genderOf(name)
        reservedLook[name:lower()] = look
        table.insert(reservedNames, name)
    end
end

xi.worldbotsNames.look = function(name)
    local look = reservedLook[name:lower()]
    if look and (look.race or look.face or look.size) then
        return look
    end
    return nil
end

local reservedSet = {}
for _, name in ipairs(reservedNames) do
    reservedSet[name:lower()] = true
end

local function withoutReserved(pool)
    local kept = {}
    for _, name in ipairs(pool) do
        if not reservedSet[name:lower()] then
            table.insert(kept, name)
        end
    end
    return kept
end

HANDLES_NEUTRAL = withoutReserved(HANDLES_NEUTRAL)
NAMES_FEMALE    = withoutReserved(NAMES_FEMALE)
NAMES_MALE      = withoutReserved(NAMES_MALE)
JP_FEMALE       = withoutReserved(JP_FEMALE)
JP_MALE         = withoutReserved(JP_MALE)
JP_NEUTRAL      = withoutReserved(JP_NEUTRAL)

local function validName(name)
    if #name < 3 or #name > 15 or name:match('^%a+$') == nil then
        return false
    end
    -- Reject awkward triple identical letters (e.g. 'lll', 'aaa').
    if name:lower():match('(.)%1%1') ~= nil then
        return false
    end
    return true
end

local function capitalise(name)
    return name:sub(1, 1):upper() .. name:sub(2):lower()
end

-----------------------------------
-- Archetype generators
-----------------------------------
local function compoundName()
    for _ = 1, 8 do
        local a = COMP_FIRST[math.random(#COMP_FIRST)]
        local b = COMP_SECOND[math.random(#COMP_SECOND)]
        if a:lower() ~= b:lower() and a:sub(-1):lower() ~= b:sub(1, 1):lower() then
            local combined = capitalise(a .. b)
            if #combined >= 6 and #combined <= 14 and validName(combined) then
                return combined
            end
        end
    end
    return capitalise(COMP_FIRST[math.random(#COMP_FIRST)] .. COMP_SECOND[math.random(#COMP_SECOND)])
end

local function phoneticName(gender)
    local endings = gender == 'f' and PHON_END_F or (gender == 'm' and PHON_END_M or PHON_END_N)
    for _ = 1, 8 do
        local onset = PHON_ONSET[math.random(#PHON_ONSET)]
        local tail  = endings[math.random(#endings)]
        local mid   = PHON_MEDIAL[math.random(#PHON_MEDIAL)]
        local raw
        -- If onset already ends in a vowel (e.g. 'Al'/'El' end in consonant; single letters don't),
        -- build onset + vowel + medial + ending (2-3 syllables, 5-9 chars).
        local lastCh = onset:sub(-1):lower()
        if lastCh == 'a' or lastCh == 'e' or lastCh == 'i' or lastCh == 'o' or lastCh == 'u' then
            raw = onset .. mid .. tail
        elseif #onset == 2 and (onset:sub(1, 1):lower() == 'a' or onset:sub(1, 1):lower() == 'e' or onset:sub(1, 1):lower() == 'i' or onset:sub(1, 1):lower() == 'o') then
            -- Vowel-led onset like 'Al', 'Ar', 'El', 'Or' -> 'Al' + vowel + medial + ending or 'Al' + ending
            if math.random() < 0.45 then
                raw = onset .. tail
            else
                raw = onset .. PHON_VOWEL[math.random(1, 5)] .. mid .. tail
            end
        else
            local v = PHON_VOWEL[math.random(#PHON_VOWEL)]
            raw = onset .. v .. mid .. tail
        end
        local name = capitalise(raw)
        if #name >= 5 and #name <= 10 and validName(name) then
            return name
        end
    end
    return capitalise('Kael' .. endings[math.random(#endings)])
end

local function pickArchetypeName(gender)
    local roll = math.random(100)
    if roll <= 22 then
        -- Archetype 1: Curated MMO / nature / quirky handle
        return HANDLES_NEUTRAL[math.random(#HANDLES_NEUTRAL)]
    elseif roll <= 50 then
        -- Archetype 2: Combinatorial two-root MMO compound
        return compoundName()
    elseif roll <= 68 then
        -- Archetype 3: Classical / mythic / given name (gender-matched)
        if gender == 'f' then
            return NAMES_FEMALE[math.random(#NAMES_FEMALE)]
        elseif gender == 'm' then
            return NAMES_MALE[math.random(#NAMES_MALE)]
        end
        local pool = math.random() < 0.5 and NAMES_FEMALE or NAMES_MALE
        return pool[math.random(#pool)]
    elseif roll <= 80 then
        -- Archetype 4: Authentic single-word Japanese player handle
        if math.random() < 0.35 then
            return JP_NEUTRAL[math.random(#JP_NEUTRAL)]
        elseif gender == 'f' then
            return JP_FEMALE[math.random(#JP_FEMALE)]
        elseif gender == 'm' then
            return JP_MALE[math.random(#JP_MALE)]
        end
        local pool = math.random() < 0.5 and JP_FEMALE or JP_MALE
        return pool[math.random(#pool)]
    else
        -- Archetype 5: Structured fantasy phonetic name
        return phoneticName(gender)
    end
end

-- Candidate names for one bot, in the order to try them: every reserved name
-- (shuffled) that suits it, followed by `count` unique, non-variant MMO names
-- drawn across all five archetypes (always finishing with combinatorial +
-- phonetic names so generation never runs dry even with 2,000+ bots).
xi.worldbotsNames.candidates = function(count, gender)
    count = count or 12

    local list = {}
    local seen = {}

    local reserved = {}
    for _, name in ipairs(reservedNames) do
        local look = reservedLook[name:lower()]
        name = capitalise(name)
        if
            validName(name) and
            (look.race ~= nil or gender == nil or look.gender == nil or look.gender == gender)
        then
            table.insert(reserved, math.random(#reserved + 1), name)
        end
    end

    for _, name in ipairs(reserved) do
        local key = name:lower()
        if not seen[key] then
            seen[key] = true
            table.insert(list, name)
        end
    end

    local function add(name)
        if type(name) ~= 'string' then
            return false
        end
        name = capitalise(name)
        local key = name:lower()
        if validName(name) and not reservedSet[key] and not seen[key] then
            seen[key] = true
            table.insert(list, name)
            return true
        end
        return false
    end

    local target = #list + count
    local tries  = 0
    -- Fill first count - 4 slots from the weighted 5-archetype mix.
    while #list < target - 4 and tries < count * 6 do
        tries = tries + 1
        add(pickArchetypeName(gender))
    end
    -- Guarantee the last 4 slots are high-entropy compound + phonetic names so
    -- even a densely populated server never falls back to collisions.
    for _ = 1, 6 do
        if #list >= target - 2 then break end
        add(compoundName())
    end
    for _ = 1, 6 do
        if #list >= target then break end
        add(phoneticName(gender))
    end

    return list
end
