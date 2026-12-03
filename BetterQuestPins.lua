-- BetterQuestPins
-- Puts a pin on the world map for every quest the character can pick up, using the quest
-- givers' positions from QuestieDB.

local ADDON, ns = ...
local BRAND = "|cffcda552Better|rQuestPins"
local DEFAULTS = {
    showPins = true, smallPins = false, maxAbove = 4, holidays = false,
    showGray = false, -- also pin gray (low-level) quests
    tfOnlyMine = false, -- profession trainers only for professions the character has
    -- and every townsfolk type, off until ticked (TOWNSFOLK)
}
local db
local mainCategory, townsCategory -- the settings pages, for /bqp
local RequestRedraw -- defined with the map icons; the builder and the settings use it
local pins = LibStub("HereBeDragons-Pins-2.0")
local pinRef = {} -- keep our registrations separate from the other addons using HBD
local activeIcons = {}
-- /bqp perf: how long the map redraws and the index builds take (ms)
local perf = { last = 0, slowest = 0, count = 0, quests = 0, towns = 0 }

local ZoneDB = LibQuestieDB.Support.Get("ZoneDB")

-- QuestieDB keeps positions per area ID; the map wants UI map IDs.
local areaToMap = {}
do
    local private = ZoneDB and ZoneDB.private or {}
    for _, source in ipairs({ private.areaIdToUiMapId, private.areaIdToUiMapIdOverride }) do
        local chunk = type(source) == "string" and loadstring(source)
        local map = chunk and chunk() or type(source) == "table" and source
        if map then
            for areaID, mapID in pairs(map) do areaToMap[areaID] = mapID end
        end
    end
end

-- uiMapID -> list of spots, each { x, y, questID, questID, ... }: a quest giver's
-- position and the quests it starts. A plain array, since there are thousands: a
-- record with named fields and its own quest list costs three times the memory.
-- Built once, in the background (BuildIndex).
local byMap

-- lookup: mapID -> { ["x:y"] = spot }, so the quests of one giver share a spot; dropped after the build.
local function AddStarter(questID, spawns, lookup)
    for areaID, coords in pairs(spawns) do
        local mapID = areaToMap[areaID]
        if mapID and mapID > 0 then
            local spots, keys = byMap[mapID], lookup[mapID]
            if not spots then
                spots, keys = {}, {}
                byMap[mapID], lookup[mapID] = spots, keys
            end
            for _, coord in ipairs(coords) do
                local x, y = coord[1], coord[2]
                if x and y and x >= 0 and y >= 0 then
                    local key = ("%.1f:%.1f"):format(x, y)
                    local spot = keys[key]
                    if spot then
                        spot[#spot + 1] = questID
                    else
                        spot = { x / 100, y / 100, questID }
                        keys[key] = spot
                        spots[#spots + 1] = spot
                    end
                end
            end
        end
    end
end

-- World events, generic seasonal and temporary quests: never pinned.
local EVENT_SORTS = { [-22] = true, [-368] = true, [-365] = true, [-1000] = true }

-- Holiday quest sorts, and words of the calendar title that names each holiday.
-- Matched on the English title for now, so other client languages see no holiday pins.
local HOLIDAY_SORTS = {
    [-404] = "winter veil", [-402] = "harvest festival", [-378] = "children's week",
    [-376] = "love is in the air", [-375] = "pilgrim", [-374] = "noblegarden",
    [-370] = "brewfest", [-369] = "midsummer", [-366] = "lunar festival",
    [-364] = "darkmoon", [-41] = "day of the dead", [-21] = "hallow's end",
}

local holidaySortOf = {} -- questID -> holiday sort, for holiday quests only
local activeHolidays = {} -- holiday sort -> true while that holiday runs today
local holidayDay -- the day activeHolidays was read for

-- A few calendar calls, once a day; map redraws only read the cached result.
local function ReadHolidays()
    wipe(activeHolidays)
    local now = C_DateAndTime.GetCurrentCalendarTime()
    holidayDay = now.monthDay
    if not (C_Calendar and C_Calendar.GetNumDayEvents) then return end
    for i = 1, C_Calendar.GetNumDayEvents(0, now.monthDay) do
        local event = C_Calendar.GetDayEvent(0, now.monthDay, i)
        local title = event and event.calendarType == "HOLIDAY" and event.title and event.title:lower()
        if title then
            for sort, words in pairs(HOLIDAY_SORTS) do
                if title:find(words, 1, true) then activeHolidays[sort] = true end
            end
        end
    end
end

-- The indexes are built in the background (StartBackground): a builder hands
-- control back every so often, so no frame waits long.
local YIELD_EVERY = 200
local questReady
local function Pause(i)
    if i % YIELD_EVERY == 0 then coroutine.yield() end
end

-- Our own fixes for starter positions QuestieDB has wrong, as players report them:
-- questID -> { [areaID] = { { x, y } } }, used instead of the database's spawns.
-- Drop an entry once QuestieDB has the right position.
local START_CORRECTIONS = {
    [86614] = { [38] = { { 48, 40 } } }, -- Silver of the Waves: the toolbox on the bottom of the loch, Loch Modan
}

local function BuildIndex()
    byMap = {}
    local lookup = {}
    for i, questID in ipairs(QuestDB.GetAllIds()) do
        Pause(i)
        -- Unnamed entries are placeholders the database knows only by ID; blacklisted
        -- ones exist in the data but cannot be taken in game.
        local sort = QuestDB.zoneOrSort(questID) or 0
        if HOLIDAY_SORTS[sort] then holidaySortOf[questID] = sort end
        local starters = not ns.BLACKLIST[questID] and not EVENT_SORTS[sort] and QuestDB.name(questID)
            and QuestDB.startedBy(questID)
        if starters and START_CORRECTIONS[questID] then
            AddStarter(questID, START_CORRECTIONS[questID], lookup)
        elseif starters then
            for _, npcID in ipairs(starters[1] or {}) do
                local spawns = NpcDB.spawns(npcID)
                if spawns then AddStarter(questID, spawns, lookup) end
            end
            for _, objectID in ipairs(starters[2] or {}) do
                local spawns = ObjectDB.spawns(objectID)
                if spawns then AddStarter(questID, spawns, lookup) end
            end
        end
    end
    questReady = true
    ns.BLACKLIST = nil -- only the build reads it: 2,491 entries, about 160 KB
end

---------------------------------------------------------------------------
-- Can this character pick the quest up now?
---------------------------------------------------------------------------
local IsCompleted = C_QuestLog.IsQuestFlaggedCompleted

local function InLog(questID)
    return C_QuestLog.GetLogIndexForQuestID(questID) ~= nil
end

-- What the database says about a quest never changes in a session: the first
-- check keeps it in one record, later ones read that. Fields the quest lacks
-- (the database's 0, or an empty list) are left out.
local static = {}

local function Some(value) return value and value ~= 0 and value or nil end
local function List(list) return list and #list > 0 and list or nil end

local function Static(questID)
    local s = static[questID]
    if s then return s end
    s = { requiredLevel = QuestDB.requiredLevel(questID) or 0 }
    local function keep(key, value) if value then s[key] = value end end
    keep("maxLevel", Some(QuestDB.requiredMaxLevel(questID)))
    keep("level", Some(QuestDB.questLevel(questID)))
    keep("races", Some(QuestDB.requiredRaces(questID)))
    keep("classes", Some(QuestDB.requiredClasses(questID)))
    keep("skill", QuestDB.requiredSkill(questID) and true)
    keep("single", List(QuestDB.preQuestSingle(questID)))
    keep("group", List(QuestDB.preQuestGroup(questID)))
    keep("exclusive", List(QuestDB.exclusiveTo(questID)))
    keep("next", Some(QuestDB.nextQuestInChain(questID)))
    keep("breadcrumbFor", Some(QuestDB.breadcrumbForQuestId(questID)))
    keep("breadcrumbs", List(QuestDB.breadcrumbs(questID)))
    keep("parent", Some(QuestDB.parentQuest(questID)))
    keep("disabledBy", Some(QuestDB.disabledByQuest(questID)))
    keep("untilDone", Some(QuestDB.availableUntilCompleted(questID)))
    keep("startingWith", Some(QuestDB.availableStartingWith(questID)))
    keep("minRep", List(QuestDB.requiredMinRep(questID)))
    keep("maxRep", List(QuestDB.requiredMaxRep(questID)))
    keep("spell", Some(QuestDB.requiredSpell(questID)))
    static[questID] = s
    return s
end

local function Taken(questID)
    return questID ~= nil and (IsCompleted(questID) or InLog(questID))
end

-- Every prerequisite done. Finishing an alternative to one counts as doing it,
-- except for IDs the data marks negative, which must be done themselves.
local function GroupDone(list)
    for _, id in ipairs(list) do
        local done = IsCompleted(math.abs(id))
        local alts = not done and id > 0 and Static(id).exclusive
        if alts then
            for _, alt in ipairs(alts) do
                if IsCompleted(alt) then done = true break end
            end
        end
        if not done then return false end
    end
    return true
end

-- Reputation as a {factionID, value} pair; value is standing in reputation points.
local function Reputation(factionID)
    if C_Reputation and C_Reputation.GetFactionDataByID then
        local data = C_Reputation.GetFactionDataByID(factionID)
        return data and data.currentStanding
    end
    local _, _, _, _, _, value = GetFactionInfoByID(factionID)
    return value
end

local function AnyCompleted(list)
    for _, id in ipairs(list) do
        if IsCompleted(id) then return true end
    end
    return false
end

local function AnyTaken(list)
    for _, id in ipairs(list) do
        if IsCompleted(id) or InLog(id) then return true end
    end
    return false
end

local player = {}       -- level, and the bits that never change; read once per redraw
local availableNow = {} -- questID -> IsAvailable's answer this redraw (a quest giver can have several spawns)
local questNames, questNamesLevel = {}, nil -- questID -> QuestName's text, and the level it was coloured for

local function RefreshPlayer()
    player.level = UnitLevel("player")
    if not player.raceBit then
        player.raceBit = bit.lshift(1, select(3, UnitRace("player")) - 1)
        player.classBit = bit.lshift(1, select(3, UnitClass("player")) - 1)
        player.class = select(2, UnitClass("player"))
    end
    player.grayBelow = player.level - (GetQuestGreenRange and GetQuestGreenRange() or 8)
    if questNamesLevel ~= player.level then
        wipe(questNames)
        questNamesLevel = player.level
    end
end

local function CheckAvailable(questID)
    if IsCompleted(questID) or InLog(questID) then return false end
    local s = Static(questID)
    if s.requiredLevel > player.level then return false end
    if s.maxLevel and player.level > s.maxLevel then return false end
    -- Gray quests give little worth the walk, so they're opt-in; red ones are
    -- allowed, but not something to walk to yet.
    if s.level and ((s.level < player.grayBelow and not db.showGray) or s.level > player.level + db.maxAbove) then return false end
    local holiday = holidaySortOf[questID]
    if holiday and not (db.holidays and activeHolidays[holiday]) then return false end
    if s.races and bit.band(s.races, player.raceBit) == 0 then return false end
    if s.classes and bit.band(s.classes, player.classBit) == 0 then return false end
    -- Profession quests: skill levels aren't checked, so leave them out rather than guess.
    if s.skill then return false end
    if s.single then
        if not AnyCompleted(s.single) then return false end
    elseif s.group and not GroupDone(s.group) then
        return false
    end
    -- Done or in the log: a sibling that rules this one out, the next quest in the chain,
    -- or the quest a breadcrumb leads to. The game often skips flagging the earlier one.
    if s.exclusive and AnyTaken(s.exclusive) then return false end
    if Taken(s.next) or Taken(s.breadcrumbFor) then return false end
    if s.breadcrumbs then
        for _, id in ipairs(s.breadcrumbs) do
            if InLog(id) then return false end
        end
    end
    if s.parent and not InLog(s.parent) then return false end
    if s.disabledBy and InLog(s.disabledBy) then return false end
    if s.untilDone and IsCompleted(s.untilDone) then return false end
    if s.startingWith and not Taken(s.startingWith) then return false end
    if s.minRep and (Reputation(s.minRep[1]) or -math.huge) < s.minRep[2] then return false end
    if s.maxRep and (Reputation(s.maxRep[1]) or -math.huge) >= s.maxRep[2] then return false end
    -- Positive: a spell the player must know; negative: one they must not.
    if s.spell and C_SpellBook and C_SpellBook.IsSpellKnown
        and (C_SpellBook.IsSpellKnown(math.abs(s.spell)) == (s.spell < 0)) then
        return false
    end
    return true
end

-- Once per quest per redraw: a quest giver with several spawns asks about the same quests at each.
local function IsAvailable(questID)
    local available = availableNow[questID]
    if available == nil then
        available = CheckAvailable(questID)
        availableNow[questID] = available
    end
    return available
end

---------------------------------------------------------------------------
-- Townsfolk: NPCs by the service they offer, picked by QuestieDB's NPC flags,
-- by Questie's lists of them or by what they sell; mailboxes; rare mobs.
---------------------------------------------------------------------------
local FLAGS = LibQuestieDB.Enum.npcFlags
local TRACKING = "Interface\\Minimap\\Tracking\\"
local GOSSIP = "Interface\\GossipFrame\\"
local ICONS = "Interface\\Icons\\"

-- What the vendor types sell: Questie's item lists (Townsfolk.lua).
local AMMO = { 2512, 2515, 3030, 11285, 19316, 28053, 28056, 2516, 2519, 3033, 11284, 19317, 28060, 28061 }
local DRINK = { 159, 8766, 1179, 1708, 1645, 1205, 17404, 19300, 19299, 27860, 28399, 29395, 29454, 33042, 32453, 32455 }
local FOOD = {
    8932, 4536, 8952, 19301, 13724, 8953, 3927, 11109, 8957, 4608, 4599, 4593, 4592, 117, 3770, 3771, 4539, 8950, 8948,
    7228, 2287, 4601, 422, 16166, 4537, 4602, 4542, 4594, 1707, 4540, 414, 4538, 4607, 17119, 19225, 2070, 21552, 787,
    4544, 18632, 16167, 4606, 16170, 4541, 4605, 17408, 17406, 11444, 21033, 22324, 18635, 21030, 17407, 19305, 18633,
    4604, 21031, 16168, 19306, 16169, 19304, 17344, 19224, 19223, 27857, 27854, 20857, 27858, 27856, 29448, 27855, 29451,
    30355, 28486, 29450, 29393, 29394, 29449, 29452,
}
local REAGENTS = { 17031, 17032, 17020, 17030, 17029, 17028, 21177, 17033, 5565, 16583, 17034, 17026, 17035, 17021, 17038, 17036, 17037 }
local POISONS = { 5140, 2928, 8924, 5173, 2930, 8923 }
local BAGS = { 4496, 4497, 4498, 4499 }
local POTIONS = {
    118, 858, 929, 1710, 3928, 13446, 18839, -- healing
    2455, 3385, 3827, 6149, 13443, 13444, 18841, -- mana
}
local TRADE_GOODS = {
    14256, 12810, 13463, 8845, 8846, 4234, 3713, 8170, 14341, 4389, 3357, 2453, 13464, 3355, 3356, 3358, 4371, 4304,
    5060, 2319, 18256, 8925, 3857, 10940, 2321, 785, 4404, 2692, 2605, 3372, 2320, 6217, 2449, 4399, 4364, 10938, 18567,
    4382, 4289, 765, 3466, 3371, 2447, 2880, 2928, 4361, 10647, 10648, 4291, 4357, 8924, 8343, 4363, 2678, 5173, 4400,
    2930, 4342, 2325, 4340, 6261, 8923, 2324, 2604, 6260, 4378, 10290, 17194, 4341,
    22012, 21992, 21993, 16084, 16112, 16113, 16085, 19442, 6454, 8547, 23689, -- first aid books
    27532, 16082, 16083, -- fishing books
    27736, 16072, 16073, -- cooking books
}

-- How a type picks its NPCs: flag (an NPC flag), ids (a set of NPC IDs), items (the
-- vendors of those items), petFood (the vendors of any pet food), rare (rare mobs)
-- or mailbox (objects). class: only for that class. byLevel: only vendors of items
-- for your level. anyFaction: also NPCs that aren't friendly. section: starts a
-- settings page of that name, under BetterQuestPins. icon: a texture path or file ID; atlas: one to use first.
local TOWNSFOLK = {
    { key = "tfFlight", section = "Services", flag = FLAGS.FLIGHT_MASTER, icon = TRACKING .. "FlightMaster", name = "Flight masters" },
    { key = "tfInn", flag = FLAGS.INNKEEPER, icon = TRACKING .. "Innkeeper", name = "Innkeepers" },
    { key = "tfRepair", flag = FLAGS.REPAIR, icon = TRACKING .. "Repair", name = "Repair" },
    { key = "tfBanker", flag = FLAGS.BANKER, icon = TRACKING .. "Banker", name = "Bankers" },
    { key = "tfMailbox", mailbox = true, icon = TRACKING .. "Mailbox", name = "Mailboxes" },
    { key = "tfAuction", flag = FLAGS.AUCTIONEER, icon = TRACKING .. "Auctioneer", name = "Auctioneers" },
    { key = "tfStable", flag = FLAGS.STABLEMASTER, icon = TRACKING .. "StableMaster", name = "Stable masters" },
    { key = "tfBattle", flag = FLAGS.BATTLEMASTER, icon = GOSSIP .. "BattleMasterGossipIcon", name = "Battlemasters" },
    { key = "tfGuild", flag = FLAGS.PETITIONER, icon = GOSSIP .. "PetitionGossipIcon", name = "Guild masters" },
    { key = "tfTabard", flag = FLAGS.TABARD_DESIGNER, icon = GOSSIP .. "TabardGossipIcon", name = "Tabard designers" },
    { key = "tfSpirit", flag = FLAGS.SPIRIT_HEALER, anyFaction = true, icon = "Interface\\RaidFrame\\Raid-Icon-Rez", name = "Spirit healers",
        tip = "Pin the spirit healers at the graveyards." },
    { key = "tfClass", section = "Trainers", flag = FLAGS.TRAINER, trainer = "class", icon = TRACKING .. "Class", name = "Class trainers" },
    { key = "tfProfession", flag = FLAGS.TRAINER, trainer = "profession", icon = TRACKING .. "Profession", name = "Profession trainers" },
    { key = "tfWeapon", ids = ns.WEAPON_TRAINER, icon = ICONS .. "INV_Sword_04", name = "Weapon masters" },
    { key = "tfRiding", ids = ns.RIDING_TRAINER, icon = ICONS .. "Spell_Nature_Swiftness", name = "Riding trainers" },
    { key = "tfPetTrainer", ids = ns.PET_TRAINER, class = "HUNTER", icon = ICONS .. "Ability_Hunter_BeastTraining",
        name = "Pet trainers", tip = "Pin friendly pet trainers on the world map. Hunters only." },
    { key = "tfVendor", section = "Vendors", flag = FLAGS.VENDOR, icon = GOSSIP .. "VendorGossipIcon", name = "All vendors",
        tip = "Pin every friendly vendor on the world map." },
    { key = "tfAmmo", items = AMMO, byLevel = true, icon = TRACKING .. "Ammunition", name = "Ammo",
        tip = "Pin friendly vendors of arrows and bullets for your level." },
    { key = "tfFood", items = FOOD, byLevel = true, icon = 133964, name = "Food",
        tip = "Pin friendly vendors of food for your level." },
    { key = "tfDrink", items = DRINK, byLevel = true, icon = 134712, name = "Drink",
        tip = "Pin friendly vendors of drinks for your level." },
    { key = "tfPetFood", petFood = true, class = "HUNTER", icon = 132165, name = "Pet food",
        tip = "Pin friendly vendors of food your pet eats. Hunters only." },
    { key = "tfReagents", items = REAGENTS, icon = TRACKING .. "Reagents", name = "Reagents" },
    { key = "tfPoisons", items = POISONS, icon = TRACKING .. "Poisons", name = "Poisons" },
    { key = "tfBags", items = BAGS, icon = 133634, name = "Bags" },
    { key = "tfPotions", items = POTIONS, icon = 134831, name = "Potions" },
    { key = "tfTradeGoods", items = TRADE_GOODS, icon = 132912, name = "Trade goods" },
    { key = "tfRare", section = "Rare mobs", rare = true, anyFaction = true, atlas = "VignetteKillElite",
        icon = "Interface\\TargetingFrame\\UI-RaidTargetingIcon_8", name = "Rare mobs", tip = "Pin rare and rare elite mobs." },
}
for _, t in ipairs(TOWNSFOLK) do DEFAULTS[t.key] = false end

local RANK = { [2] = "Rare Elite", [4] = "Rare" }
local OTHER_TRAINER = { ns.WEAPON_TRAINER, ns.RIDING_TRAINER, ns.PET_TRAINER } -- not profession trainers

-- A townsfolk entry is an array, { x, y, type, name, sub, class, profession, sold }:
-- a record with named fields would cost more than twice the memory, and there are
-- thousands. These name its slots. sold: what a vendor type's vendor sells of its
-- items (ItemsSold).
local X, Y, TYPE, NAME, SUB, CLASS, PROF, SOLD = 1, 2, 3, 4, 5, 6, 7, 8

-- Trainers share one flag; the subname ("Mage Trainer") tells class from
-- profession. The class names are the client's own, so this works in any language.
local function TrainerClass(npcID, sub)
    if ns.CLASS_TRAINER[npcID] then return ns.CLASS_TRAINER[npcID] end -- portal trainers
    if not sub then return nil end
    for token, name in pairs(LOCALIZED_CLASS_NAMES_MALE) do
        local female = LOCALIZED_CLASS_NAMES_FEMALE[token]
        if sub:find(name, 1, true) or (female and sub:find(female, 1, true)) then return token end
    end
end

-- The mailboxes one faction ("A" or "H") can use, split as Questie does: by the
-- enemy groups of the object's faction template (Horde 12, Alliance 10).
local function Mailboxes(faction)
    local templates = LibQuestieDB.Support.Get("QuestieDB").factionTemplate or {}
    local list = {}
    for _, id in ipairs(ns.MAILBOXES) do
        local enemies = templates[ObjectDB.factionID(id) or 0] or 0
        local hordeOnly = bit.band(enemies, 12) == 0 and bit.band(enemies, 10) ~= 0
        local allianceOnly = bit.band(enemies, 10) == 0 and bit.band(enemies, 12) ~= 0
        if not ((faction == "A" and hordeOnly) or (faction == "H" and allianceOnly)) then
            list[#list + 1] = id
        end
    end
    return list
end

-- uiMapID -> list of entries (X, Y, TYPE, ... above): mailboxes, and NPCs friendly
-- to the character unless their type takes any faction. Built in the background for
-- the ticked types, and again when one more is ticked.
local townsByMap
local townsBuilt = {} -- type key -> true for the types townsByMap holds

local function TownsMissing()
    for _, t in ipairs(TOWNSFOLK) do
        if db[t.key] and not townsBuilt[t.key] then return true end
    end
    return false
end

local function AddTownsfolk(index, spawns, t, name, sub, class, profession, sold)
    for areaID, coords in pairs(spawns) do
        local mapID = areaToMap[areaID]
        if mapID and mapID > 0 then
            local list = index[mapID] or {}
            index[mapID] = list
            for _, c in ipairs(coords) do
                if c[1] and c[2] and c[1] >= 0 and c[2] >= 0 then
                    list[#list + 1] = { c[1] / 100, c[2] / 100, t, name, sub, class, profession, sold }
                end
            end
        end
    end
end

local function FoodTypeBit(foodType) return bit.lshift(1, foodType - 1) end

-- npcID -> what it sells of a vendor type's items: for a byLevel type the items'
-- required levels (-1 for none), for pet food the food types as bits, else true.
local function ItemsSold(t)
    local sold = {}
    local function Sells(itemID, value)
        for _, npcID in ipairs(ItemDB.vendors(itemID) or {}) do
            if type(value) == "number" and t.byLevel then
                local levels = sold[npcID] or {}
                sold[npcID] = levels
                if not tContains(levels, value) then levels[#levels + 1] = value end
            elseif type(value) == "number" then
                sold[npcID] = bit.bor(sold[npcID] or 0, value)
            else
                sold[npcID] = true
            end
        end
    end
    if t.petFood then
        local petFood = LibQuestieDB.Support.Get("PetFood")
        for foodType, items in pairs(petFood and petFood.itemIdsByFoodType or {}) do
            for i, itemID in ipairs(items) do
                Pause(i)
                Sells(itemID, FoodTypeBit(foodType))
            end
        end
    else
        for _, itemID in ipairs(t.items) do
            Sells(itemID, not t.byLevel or ItemDB.requiredLevel(itemID) or -1)
        end
    end
    return sold
end

-- The types of `types` an NPC is of; sold holds ItemsSold's answer per vendor type.
local function NpcTypes(npcID, flags, rank, types, sold)
    local found
    for _, t in ipairs(types) do
        local hit
        if t.flag then
            hit = bit.band(flags, t.flag) ~= 0
        elseif t.ids then
            hit = t.ids[npcID]
        elseif t.rare then
            hit = RANK[rank or 0]
        elseif sold[t] then
            hit = sold[t][npcID] and bit.band(flags, FLAGS.VENDOR) ~= 0
        end
        if hit then
            found = found or {}
            found[#found + 1] = t
        end
    end
    return found
end

-- Trainers share one flag: class trainers have a class, profession trainers have
-- none and are not on the lists of other trainers.
local function TrainerFits(t, npcID, class)
    if t.trainer == "class" then return class ~= nil end
    if t.trainer == "profession" then
        if class then return false end
        for _, list in ipairs(OTHER_TRAINER) do
            if list[npcID] then return false end
        end
    end
    return true
end

local function RareLabel(npcID, rank)
    local low, high = NpcDB.minLevel(npcID), NpcDB.maxLevel(npcID)
    if not low then return RANK[rank] end
    local level = (high and high ~= low) and ("%d-%d"):format(low, high) or tostring(low)
    return ("%s, level %s"):format(RANK[rank], level)
end

local function BuildTownsIndex()
    local index, built, wanted, sold, needRank = {}, {}, {}, {}, false
    for _, t in ipairs(TOWNSFOLK) do
        if db[t.key] then
            built[t.key] = true
            wanted[#wanted + 1] = t
            if t.items or t.petFood then sold[t] = ItemsSold(t) end
            if t.rare then needRank = true end
        end
    end
    local faction = UnitFactionGroup("player") == "Alliance" and "A" or "H"
    for _, t in ipairs(wanted) do
        if t.mailbox then
            for _, id in ipairs(Mailboxes(faction)) do
                local spawns = ObjectDB.spawns(id)
                if spawns then AddTownsfolk(index, spawns, t, ObjectDB.name(id) or MINIMAP_TRACKING_MAILBOX) end
            end
        end
    end
    for i, npcID in ipairs(NpcDB.GetAllIds()) do
        Pause(i)
        local rank = needRank and NpcDB.rank(npcID)
        local types = NpcTypes(npcID, NpcDB.npcFlags(npcID) or 0, rank, wanted, sold)
        local spawns = types and NpcDB.spawns(npcID)
        if spawns then
            local friendly = (NpcDB.friendlyToFaction(npcID) or ""):find(faction, 1, true)
            local name, sub = NpcDB.name(npcID) or "?", NpcDB.subName(npcID)
            local class = TrainerClass(npcID, sub)
            for _, t in ipairs(types) do
                if (friendly or t.anyFaction) and TrainerFits(t, npcID, class) then
                    AddTownsfolk(index, spawns, t, name, t.rare and RareLabel(npcID, rank) or sub, class,
                        ns.TRAINER_PROFESSION[npcID], sold[t] and sold[t][npcID])
                end
            end
        end
    end
    townsByMap, townsBuilt = index, built
end

-- /bqp why <npcID>: walks one NPC through the steps BuildTownsIndex takes.
-- Vendor types picked by what they sell are left out: their lists exist only while the index builds.
local function ExplainNpc(npcID)
    local flags = NpcDB.npcFlags(npcID) or 0
    local sub = NpcDB.subName(npcID)
    print(("%s <%s> flags %d, friendly %s, trainer class %s"):format(NpcDB.name(npcID) or "?", sub or "",
        flags, tostring(NpcDB.friendlyToFaction(npcID)), tostring((TrainerClass(npcID, sub)))))
    for _, t in ipairs(NpcTypes(npcID, flags, NpcDB.rank(npcID), TOWNSFOLK, {}) or {}) do
        print(("  matches %s, ticked %s"):format(t.name, tostring(db[t.key])))
    end
    for areaID in pairs(NpcDB.spawns(npcID) or {}) do
        local mapID = areaToMap[areaID]
        local found = 0
        for _, npc in ipairs(townsByMap and townsByMap[mapID or 0] or {}) do
            if npc[NAME] == NpcDB.name(npcID) then
                found = found + 1
                local t = npc[TYPE]
                print(("  entry: %s (%s, ticked %s), class %s, at %.3f %.3f"):format(t.name, t.key,
                    tostring(db[t.key]), tostring(npc[CLASS]), npc[X], npc[Y]))
            end
        end
        if WorldMapFrame:IsShown() then
            local visible = 0
            for _, icon in ipairs(activeIcons) do
                local npc = icon.info.npc
                if npc and npc[NAME] == NpcDB.name(npcID) and icon:IsVisible() then visible = visible + 1 end
            end
            print(("  open map %d, pins for this NPC: %d"):format(WorldMapFrame:GetMapID() or 0, visible))
        end
        print(("  area %d -> map %s, in index %d time(s)%s"):format(areaID, tostring(mapID), found,
            townsByMap and "" or " (index not built yet)"))
    end
end

-- OpenMap has a townsfolk layer of its own (vendors, trainers, rare mobs, ...),
-- fed from Questie's NPC database or one handed to it. With OpenMap loaded, BQP
-- hands it QuestieDB's and leaves townsfolk to it: one layer, switched in
-- OpenMap's map menu, instead of two drawing the same NPCs.
local townsToOpenMap = false

local function ProvideTownsfolk()
    local api = OpenMapAPI
    if not (api and api.RegisterTownsfolkProvider) then return false end
    local pointers = {}
    for _, npcID in ipairs(NpcDB.GetAllIds()) do pointers[npcID] = true end
    api.RegisterTownsfolkProvider(ADDON, {
        db = {
            NPCPointers = pointers,
            npcFlags = FLAGS,
            QueryNPCSingle = function(npcID, field)
                local get = NpcDB[field]
                return get and get(npcID)
            end,
            QueryObjectSingle = function(objectID, field)
                local get = ObjectDB[field]
                return get and get(objectID)
            end,
            QueryItemSingle = function(itemID, field)
                local get = ItemDB[field]
                return get and get(itemID)
            end,
        },
        zones = { GetUiMapIdByAreaId = function(_, areaID) return areaToMap[areaID] end },
        mailboxes = Mailboxes,
    })
    return true
end

local function AnyTownsfolk()
    if townsToOpenMap then return false end
    for _, t in ipairs(TOWNSFOLK) do
        if db[t.key] then return true end
    end
    return false
end

---------------------------------------------------------------------------
-- Background build: each index takes tens of milliseconds, run at most BUDGET
-- ms a frame from 3 s after login, or when a townsfolk type is first ticked. A
-- map open while one builds gets its pins when it is done.
---------------------------------------------------------------------------
local BUDGET = 4
local jobs = {}   -- waiting or running, in order: { name = "quests" | "towns", run = coroutine }
local failed = {} -- name -> true after an error, so it isn't retried on every redraw
local builder = CreateFrame("Frame")
builder:Hide()

builder:SetScript("OnUpdate", function()
    local stop = debugprofilestop() + BUDGET
    while jobs[1] and debugprofilestop() < stop do
        local job = jobs[1]
        local start = debugprofilestop()
        local ok, err = coroutine.resume(job.run)
        perf[job.name] = perf[job.name] + debugprofilestop() - start
        if not ok or coroutine.status(job.run) == "dead" then
            table.remove(jobs, 1)
            if not ok then
                failed[job.name] = true
                error(err, 0)
            end
            RequestRedraw()
        end
    end
    if not jobs[1] then builder:Hide() end
end)

local function StartBackground()
    local function Queue(name, ready, build)
        if ready or failed[name] then return end
        for _, job in ipairs(jobs) do
            if job.name == name then return end
        end
        jobs[#jobs + 1] = { name = name, run = coroutine.create(build) }
    end
    Queue("quests", questReady, BuildIndex)
    if AnyTownsfolk() then Queue("towns", not TownsMissing(), BuildTownsIndex) end
    if jobs[1] then builder:Show() end
end

---------------------------------------------------------------------------
-- Map pins
---------------------------------------------------------------------------
local MAX_LINES = 10
local iconPool = {}

-- Lists everything under the cursor, since pins at one spot overlap.
local function OnMouseEnter(self)
    if not self.info then return end
    local names, npcs = {}, {}
    for _, pin in ipairs(activeIcons) do
        if pin == self or (pin:IsVisible() and pin:IsMouseOver()) then
            if pin.info.npc then
                npcs[#npcs + 1] = pin.info.npc
            else
                for _, name in ipairs(pin.info.quests) do names[#names + 1] = name end
            end
        end
    end
    local tooltip = GameTooltip
    tooltip:SetOwner(self, "ANCHOR_LEFT")
    if #names > 0 then
        tooltip:AddLine(#names == 1 and AVAILABLE_QUEST or AVAILABLE_QUESTS, 1, 1, 1, true)
        for i = 1, math.min(#names, MAX_LINES) do tooltip:AddLine(names[i]) end
        if #names > MAX_LINES then
            tooltip:AddLine(("+%d more"):format(#names - MAX_LINES), 0.6, 0.6, 0.6)
        end
    end
    for _, npc in ipairs(npcs) do
        tooltip:AddLine(npc[NAME], 1, 1, 1)
        if not npc[TYPE].mailbox then tooltip:AddLine(npc[SUB] or npc[TYPE].name, 0.6, 0.6, 0.6) end
    end
    tooltip:Show()
end

local function OnMouseLeave(self)
    if GameTooltip:IsOwned(self) then GameTooltip:Hide() end
end

-- Use the source zone's point even when the icon is shown on another map.
local function OnClick(self)
    if not self.info then return end
    C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(self.mapID, self.mapX, self.mapY))
    C_SuperTrack.SetSuperTrackedUserWaypoint(true)
end

local function NewIcon()
    local icon = CreateFrame("Button", nil, UIParent)
    icon:Hide()
    icon:SetHitRectInsets(4, 4, 0, 0)
    icon.Texture = icon:CreateTexture(nil, "ARTWORK")
    icon.Texture:SetAllPoints()
    icon:SetScript("OnEnter", OnMouseEnter)
    icon:SetScript("OnLeave", OnMouseLeave)
    icon:SetScript("OnHide", OnMouseLeave)
    icon:SetScript("OnClick", OnClick)
    icon.OnClick = OnClick -- also callable by a controller cursor
    return icon
end

local function RecycleIcon(icon)
    icon:Hide()
    icon:SetParent(UIParent)
    icon:ClearAllPoints()
    -- An alternate map view may still hold the frame until its next scan.
    icon:SetAlpha(0)
    icon:EnableMouse(false)
    icon.info, icon.mapID, icon.mapX, icon.mapY = nil, nil, nil, nil
    iconPool[#iconPool + 1] = icon
end

local function ClearIcons()
    if #activeIcons == 0 then return end
    pins:RemoveAllWorldMapIcons(pinRef)
    for _, icon in ipairs(activeIcons) do
        RecycleIcon(icon)
    end
    wipe(activeIcons)
end

local function AddIcon(mapID, x, y, size, info)
    local icon = table.remove(iconPool) or NewIcon()
    icon:Hide()
    icon.info, icon.mapID, icon.mapX, icon.mapY = info, mapID, x, y
    icon:SetSize(size, size)
    icon:SetAlpha(1)
    icon:EnableMouse(true)
    local t = info.npc and info.npc[TYPE]
    if t and t.atlas and C_Texture and C_Texture.GetAtlasInfo(t.atlas) then
        icon.Texture:SetAtlas(t.atlas)
    elseif t then
        icon.Texture:SetTexture(t.icon)
        -- Item and spell icons have a dark edge; trim it as the game does.
        local trim = type(t.icon) == "number" or t.icon:find(ICONS, 1, true) == 1
        icon.Texture:SetTexCoord(trim and 0.08 or 0, trim and 0.92 or 1, trim and 0.08 or 0, trim and 0.92 or 1)
    else
        icon.Texture:SetAtlas("QuestNormal")
    end
    -- Pins are reused, so set the tint every time.
    icon.Texture:SetDesaturated(info.gray or false)
    icon.Texture:SetAlpha(info.gray and 0.75 or 1)
    if pins:AddWorldMapIconMap(pinRef, icon, mapID, x, y, HBD_PINS_WORLDMAP_SHOW_WORLD,
        "PIN_FRAME_LEVEL_QUEST_PING") then
        activeIcons[#activeIcons + 1] = icon
        return true
    end
    RecycleIcon(icon) -- HBD has no world position for this map
end

local function QuestName(questID)
    local text = questNames[questID]
    if text then return text end
    local name = QuestDB.name(questID) or ("Quest " .. questID)
    local level = Static(questID).level
    if level then
        local color = GetQuestDifficultyColor(level)
        text = ("|cff%02x%02x%02x[%d]|r %s"):format(color.r * 255, color.g * 255, color.b * 255, level, name)
    else
        text = name
    end
    questNames[questID] = text
    return text
end

-- Many townsfolk also give quests, and their quest pin would cover them. A
-- townsfolk pin on a quest pin moves a little down and right and shrinks, so
-- both show; the shared tooltip still lists both. The quest pins drawn go into
-- a grid of NEAR-sized cells (x, y pairs, flat), so a townsfolk pin looks at
-- nine cells rather than at every quest pin.
local NEAR, NUDGE = 0.005, 0.007
local CELLS = 4096 -- cells per row of the grid key; a map and its neighbours span far fewer

local function MarkQuestPin(grid, x, y)
    local key = math.floor(x / NEAR) * CELLS + math.floor(y / NEAR)
    local cell = grid[key]
    if not cell then
        cell = {}
        grid[key] = cell
    end
    cell[#cell + 1] = x
    cell[#cell + 1] = y
end

local function NearQuestPin(grid, x, y)
    local cx, cy = math.floor(x / NEAR), math.floor(y / NEAR)
    for i = cx - 1, cx + 1 do
        for j = cy - 1, cy + 1 do
            local cell = grid[i * CELLS + j]
            if cell then
                for k = 1, #cell, 2 do
                    if math.abs(cell[k] - x) < NEAR and math.abs(cell[k + 1] - y) < NEAR then return true end
                end
            end
        end
    end
    return false
end

-- Skill line IDs of the professions and secondary skills the character has:
-- read when first needed and again after SKILL_LINES_CHANGED; false when this
-- client cannot say (then nothing is filtered).
local knownSkills

local function ReadKnownSkills()
    if not GetProfessions then return false end
    local known = {}
    for _, index in pairs({ GetProfessions() }) do
        local skillLine = select(7, GetProfessionInfo(index))
        if skillLine then known[skillLine] = true end
    end
    return known
end

-- The food types the hunter's pet eats, as bits (FoodTypeBit), or nil when no
-- pet is out or nothing says what it eats.
local function PetDiet()
    local _, hunterPet = HasPetUI()
    local petFood = LibQuestieDB.Support.Get("PetFood")
    if not (hunterPet and petFood) then return nil end
    local _, family = UnitCreatureFamily("pet")
    local diet = 0
    for _, foodType in ipairs(petFood.foodTypesByFamily[family] or {}) do
        diet = bit.bor(diet, FoodTypeBit(foodType))
    end
    return diet ~= 0 and diet or nil
end

-- Food, drink and ammo for your level: items up to 20 levels below it, as Questie picks them.
local function SellsForLevel(levels)
    for _, level in ipairs(levels) do
        if level < 0 or (level <= player.level and level >= player.level - 20) then return true end
    end
    return false
end

local function AddTownsfolkPins(mapID, size, questPins, known, diet)
    for _, npc in ipairs(townsByMap and townsByMap[mapID] or {}) do
        local t, profession = npc[TYPE], npc[PROF]
        -- A trainer Questie's lists don't know stays visible: better too many than missing.
        local wanted = t.trainer ~= "profession" or not known or not profession or known[profession]
        wanted = wanted and (not t.class or t.class == player.class)
            and (not t.byLevel or SellsForLevel(npc[SOLD]))
            and (not t.petFood or not diet or bit.band(npc[SOLD], diet) ~= 0)
        if db[t.key] and wanted and (t.trainer ~= "class" or npc[CLASS] == player.class) then
            local x, y, pinSize = npc[X], npc[Y], size
            if questPins and NearQuestPin(questPins, x, y) then
                x, y, pinSize = x + NUDGE, y + NUDGE, size * 0.75
            end
            AddIcon(mapID, x, y, pinSize, { npc = npc })
        end
    end
end

local function AddQuestPins(mapID, size, grid)
    for _, spot in ipairs(byMap[mapID] or {}) do
        local names, gray = nil, true
        for i = 3, #spot do
            local questID = spot[i]
            if IsAvailable(questID) then
                names = names or {}
                names[#names + 1] = QuestName(questID)
                local level = Static(questID).level
                if not (level and level < player.grayBelow) then gray = false end
            end
        end
        if names then
            local x, y = spot[1], spot[2]
            if AddIcon(mapID, x, y, size, { quests = names, gray = gray }) and grid then
                MarkQuestPin(grid, x, y)
            end
        end
    end
end

local function RegisterIcons()
    local wantTowns = AnyTownsfolk()
    if (db.showPins and not questReady) or (wantTowns and TownsMissing()) then StartBackground() end
    local quests, towns = db.showPins and questReady, wantTowns and townsByMap ~= nil
    if not (quests or towns) then return end
    RefreshPlayer()
    wipe(availableNow)
    if quests and db.holidays and holidayDay ~= C_DateAndTime.GetCurrentCalendarTime().monthDay then ReadHolidays() end
    if towns and db.tfOnlyMine and knownSkills == nil then knownSkills = ReadKnownSkills() end
    local known = db.tfOnlyMine and knownSkills or nil
    local diet = towns and db.tfPetFood and PetDiet()
    local size = db.smallPins and 16 or 22
    local grid = {}

    local function RegisterMap(mapID)
        wipe(grid)
        if quests then AddQuestPins(mapID, size, towns and townsByMap[mapID] and grid) end
        if towns then AddTownsfolkPins(mapID, size, grid, known, diet) end
    end
    if quests then
        for mapID in pairs(byMap) do
            RegisterMap(mapID)
        end
    end
    if towns then
        for mapID in pairs(townsByMap) do
            if not quests or not byMap[mapID] then RegisterMap(mapID) end
        end
    end
end

-- Every icon is registered for the world map once, which also shows it on its
-- continent and zone: HBD places them as the map changes, so zooming or a map
-- switch (OpenMap's, between world and continent) needs nothing from us.
-- Only changed quest/settings data registers them again, while the map shows.
local redrawPending, dirty = false, true
local function Redraw()
    redrawPending = false
    if not db or not WorldMapFrame:IsShown() then return end
    dirty = false
    local start = debugprofilestop()
    ClearIcons()
    RegisterIcons()
    perf.last = debugprofilestop() - start
    perf.slowest = math.max(perf.slowest, perf.last)
    perf.count = perf.count + 1
end

function RequestRedraw()
    dirty = true -- also while closed: opening the map registers them then
    if redrawPending or not WorldMapFrame:IsShown() then return end
    redrawPending = true
    C_Timer.After(0, Redraw)
end

WorldMapFrame:HookScript("OnShow", function()
    if dirty then RequestRedraw() end
end)

---------------------------------------------------------------------------
-- Settings panel (Options > AddOns)
---------------------------------------------------------------------------
local function RegisterSettings()
    local main = Settings.RegisterVerticalLayoutCategory(BRAND)
    local category = main -- the page the helper adds to; switched for the subpage
    local function Checkbox(key, name, tooltip)
        local setting = Settings.RegisterProxySetting(category, "BQP_" .. key, Settings.VarType.Boolean, name,
            DEFAULTS[key], function() return db[key] end, function(value)
                db[key] = value
                StartBackground() -- a townsfolk type ticked with the map closed builds its index now
                RequestRedraw()
            end)
        Settings.CreateCheckbox(category, setting, tooltip)
    end
    Checkbox("showPins", "Show quest pins", "Pin quests you can pick up on the world map.")
    Checkbox("smallPins", "Small pins", "Draw the pins smaller.")
    local above = Settings.RegisterProxySetting(category, "BQP_maxAbove", Settings.VarType.Number,
        "Levels above you", DEFAULTS.maxAbove, function() return db.maxAbove end, function(value)
            db.maxAbove = value
            RequestRedraw()
        end)
    local options = Settings.CreateSliderOptions(0, 10, 1)
    options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right, function(value)
        return ("+%d"):format(value)
    end)
    Settings.CreateSlider(category, above, options, "Hide quests more than this many levels above you.")
    Checkbox("showGray", "Gray quests", "Also pin quests so far below your level that they show gray.")
    Checkbox("holidays", "Holiday quests", "Also pin quests of a holiday that is running today, like the Darkmoon Faire or Hallow's End.")

    mainCategory = main
    if townsToOpenMap then
        local layout
        townsCategory, layout = Settings.RegisterVerticalLayoutSubcategory(main, "Townsfolk")
        layout:AddInitializer(CreateSettingsListSectionHeaderInitializer(
            "With OpenMap, townsfolk are in its map menu: On the map > Townsfolk."))
    else
        for _, t in ipairs(TOWNSFOLK) do
            if t.section then
                category = Settings.RegisterVerticalLayoutSubcategory(main, t.section)
                townsCategory = townsCategory or category -- /bqp town opens the first
            end
            Checkbox(t.key, t.name, t.tip or ("Pin friendly %s on the world map."):format(t.name:lower()))
            if t.key == "tfProfession" then
                Checkbox("tfOnlyMine", "Only my professions", "Profession trainers only for professions and secondary skills you have.")
            end
        end
    end
    Settings.RegisterAddOnCategory(main)
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local function Print(text) print(BRAND .. ": " .. text) end

SLASH_BETTERQUESTPINS1 = "/bqp"
SlashCmdList.BETTERQUESTPINS = function(msg)
    local cmd, arg = (msg or ""):lower():match("^(%S*)%s*(.-)$")
    if cmd == "" or cmd == "config" then
        Settings.OpenToCategory(mainCategory:GetID())
    elseif cmd == "town" or cmd == "townsfolk" then
        Settings.OpenToCategory(townsCategory:GetID())
    elseif cmd == "pins" then
        db.showPins = not db.showPins
        RequestRedraw()
        Print("quest pins " .. (db.showPins and "on" or "off"))
    elseif cmd == "why" and tonumber(arg) then
        ExplainNpc(tonumber(arg))
    elseif cmd == "perf" then
        local visible, spots, spawns = 0, 0, 0
        for _, icon in ipairs(activeIcons) do
            if icon:IsVisible() then visible = visible + 1 end
        end
        for _, list in pairs(byMap or {}) do spots = spots + #list end
        for _, list in pairs(townsByMap or {}) do spawns = spawns + #list end
        collectgarbage("collect") -- what is held, not what is waiting to be freed
        UpdateAddOnMemoryUsage()
        Print(("memory %.1f KB after a collection; %d quest spots and %d townsfolk spawns indexed"):format(
            GetAddOnMemoryUsage(ADDON), spots, spawns))
        Print(("pins: %d visible, %d registered, %d more pooled"):format(visible, #activeIcons, #iconPool))
        Print(("map redraw: last %.1f ms, slowest %.1f ms, %d redraws"):format(perf.last, perf.slowest, perf.count))
        Print(("index, built in the background: quests %.1f ms, townsfolk %.1f ms%s"):format(
            perf.quests, perf.towns, jobs[1] and " (still building)" or ""))
    else
        Print("commands:")
        print("  /bqp - open settings")
        print("  /bqp town - open the townsfolk settings")
        print("  /bqp pins - turn quest pins on or off")
        print("  /bqp why <npcID> - explain why an NPC has a townsfolk pin or not")
        print("  /bqp perf - memory, and how long the map redraws take")
    end
end

-- Quest log, level, skill, reputation and spell changes alter what is available
-- and which trainers are yours; they redraw the map while it is open.
local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:SetScript("OnEvent", function(self, event, name)
    if event == "ADDON_LOADED" then
        if name ~= ADDON then return end
        self:UnregisterEvent("ADDON_LOADED")
        BetterQuestPinsDB = BetterQuestPinsDB or {}
        db = BetterQuestPinsDB
        for k, v in pairs(DEFAULTS) do
            if db[k] == nil then db[k] = v end
        end
        townsToOpenMap = ProvideTownsfolk()
        RegisterSettings()
        C_Timer.After(3, StartBackground)
        RequestRedraw() -- the map may already be open if this addon loaded on demand
        -- Calendar data loads after a request; CALENDAR_UPDATE_EVENT_LIST says it arrived.
        if C_Calendar and C_Calendar.OpenCalendar then
            self:RegisterEvent("CALENDAR_UPDATE_EVENT_LIST")
            C_Calendar.OpenCalendar()
        end
        for _, e in ipairs({ "QUEST_ACCEPTED", "QUEST_TURNED_IN", "QUEST_REMOVED", "PLAYER_LEVEL_UP",
            "SKILL_LINES_CHANGED", "UPDATE_FACTION", "SPELLS_CHANGED" }) do
            self:RegisterEvent(e)
        end
        self:RegisterUnitEvent("UNIT_PET", "player") -- another pet out: other pet food vendors
        return
    end
    if event == "CALENDAR_UPDATE_EVENT_LIST" then ReadHolidays() end
    if event == "SKILL_LINES_CHANGED" then knownSkills = nil end
    RequestRedraw()
end)
