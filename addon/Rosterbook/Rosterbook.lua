--[[
  RosterBook — exporter add-on

  Records what the RosterBook companion app shows (gold, XP, rested XP,
  location, bags, bank, equipped gear, professions, reputations, mail) into
  the RosterbookDB saved variable. WoW writes it to disk when you log out or
  /reload; the companion app reads it from there.

  Everything is stored as plain, readable values — no bit packing — so the
  file format is easy to read from any language. Bump SCHEMA if it changes.

  Free and open source (MIT). This add-on never asks for anything in game.
]]

local ADDON = ...
local SCHEMA = 1

-- ---------------------------------------------------------------------------
-- Compatibility shims (Forever is a modern client with classic-style systems)
-- ---------------------------------------------------------------------------
local C_Container = C_Container
local GetContainerNumSlots = C_Container and C_Container.GetContainerNumSlots or GetContainerNumSlots
local GetContainerItemInfo = C_Container and C_Container.GetContainerItemInfo
local GetContainerItemLink = C_Container and C_Container.GetContainerItemLink or GetContainerItemLink
local GetContainerNumFreeSlots = C_Container and C_Container.GetContainerNumFreeSlots or GetContainerNumFreeSlots
local ContainerIDToInventoryID = C_Container and C_Container.ContainerIDToInventoryID or ContainerIDToInventoryID

local BagIndex = Enum and Enum.BagIndex or {}
local BACKPACK = BagIndex.Backpack or 0
local NUM_BAGS = NUM_BAG_SLOTS or 4
local REAGENT_BAG = BagIndex.ReagentBag or 5              -- profession bag slot in Forever
local BANK_MAIN = BagIndex.Bank or -1                     -- old-style main bank slots
local BANK_FIRST = BagIndex.CharacterBankTab_1 or 6       -- bank tabs / bank bags
local BANK_LAST = BagIndex.CharacterBankTab_6 or 12
local WARBAND_FIRST = BagIndex.AccountBankTab_1            -- Retail only: account-wide bank
local WARBAND_LAST = BagIndex.AccountBankTab_5

local IS_RETAIL = WOW_PROJECT_ID and WOW_PROJECT_MAINLINE and WOW_PROJECT_ID == WOW_PROJECT_MAINLINE
local GetItemInfoCompat = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetItemIconCompat = (C_Item and C_Item.GetItemIconByID) or GetItemIcon

-- Retail names its bank tabs; returns { [bagId] = "Tab name" }.
local function bankTabNames(bankType)
  local names = {}
  if C_Bank and C_Bank.FetchPurchasedBankTabData and Enum.BankType and bankType then
    local ok, tabs = pcall(C_Bank.FetchPurchasedBankTabData, bankType)
    if ok and tabs then
      for _, t in ipairs(tabs) do
        if t.ID and t.name and t.name ~= "" then names[t.ID] = t.name end
      end
    end
  end
  return names
end

-- Item category (class / subclass / equip slot) lets the companion app draw
-- its own generic icon for each item instead of using Blizzard's artwork.
local GetItemInfoInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local function itemCategory(itemId)
  if not (GetItemInfoInstant and itemId) then return nil end
  local ok, _, _, _, equipLoc, _, _, classId, subclassId = pcall(GetItemInfoInstant, itemId)
  if not ok then return nil end
  return classId, subclassId, (equipLoc and equipLoc ~= "") and equipLoc or nil
end

-- bindType: 1 = binds on pickup (soulbound already), 2 = binds on equip (still
-- sellable on the AH until worn). sellPrice is what a vendor pays. Both come
-- back nil until the client has cached this item's data locally.
local function itemBindVendor(itemId)
  if not (GetItemInfoCompat and itemId) then return nil, nil end
  local ok, sellPrice, bindType = pcall(function()
    local info = { GetItemInfoCompat(itemId) }
    return info[11], info[14]
  end)
  if not ok then return nil, nil end
  return sellPrice, bindType
end

local function itemFromLink(link)
  if not link then return nil end
  local id = tonumber(link:match("item:(%d+)"))
  local name = link:match("|h%[(.-)%]|h")
  return id, name
end

-- Full display name. Forever adds an optional surname — UnitName()'s normal
-- second return value is the realm name, which is always nil for "player"
-- (you're always on your own realm), so Forever repurposes that same slot
-- to carry the surname instead (confirmed live: UnitName("player") returns
-- "Roster", "Book" there). Safe on every other realm too, since that slot
-- genuinely is always nil for the "player" unit everywhere else.
local function playerName()
  local first, second = UnitName("player")
  if second and second ~= "" then
    return first .. " " .. second, first, second
  end
  return first, first, nil
end

-- ---------------------------------------------------------------------------
-- Database
-- ---------------------------------------------------------------------------
local db, me

local function ensureDB()
  RosterbookDB = RosterbookDB or {}
  RosterbookDB.schema = SCHEMA
  RosterbookDB.game = IS_RETAIL and "retail" or "classic"
  RosterbookDB.build = select(1, GetBuildInfo())
  RosterbookDB.characters = RosterbookDB.characters or {}
  db = RosterbookDB

  local guid = UnitGUID("player")
  db.characters[guid] = db.characters[guid] or {}
  me = db.characters[guid]
  me.guid = guid
end

-- ---------------------------------------------------------------------------
-- Scanners
-- ---------------------------------------------------------------------------
local function scanBasics()
  local full, first, second = playerName()
  local className, classToken, classId = UnitClass("player")
  local raceName, raceToken, raceId = UnitRace("player")
  local powerType, powerToken = UnitPowerType("player")

  me.name = full
  me.firstName = first
  me.secondName = second
  me.realm = GetRealmName()
  me.level = UnitLevel("player")
  me.class = className
  me.classToken = classToken
  me.classId = classId
  me.race = raceName
  me.raceToken = raceToken
  me.raceId = raceId
  me.sex = UnitSex("player")            -- 2 male, 3 female
  me.faction = UnitFactionGroup("player")
  me.healthMax = UnitHealthMax("player")
  me.powerToken = powerToken
  me.powerMax = UnitPowerMax("player", powerType)
  me.lastUpdate = time()
end

local function scanMoney()
  me.money = GetMoney()
  me.lastUpdate = time()
end

local function scanXP()
  me.level = UnitLevel("player")
  me.xp = UnitXP("player")
  me.xpMax = UnitXPMax("player")
  me.restXP = GetXPExhaustion() or 0
  me.resting = IsResting() and true or false
  me.xpDisabled = (IsXPUserDisabled and IsXPUserDisabled()) and true or false
  me.maxLevel = (IsPlayerAtEffectiveMaxLevel and IsPlayerAtEffectiveMaxLevel()) and true or false
end

local function scanLocation()
  me.zone = GetRealZoneText()
  me.subZone = GetSubZoneText()
  me.bindLocation = GetBindLocation()
  me.resting = IsResting() and true or false
end

local function readBag(bagId)
  local size = GetContainerNumSlots(bagId) or 0
  if size == 0 then return nil end

  local bag = { size = size, free = GetContainerNumFreeSlots(bagId) or 0, items = {} }

  if bagId ~= BACKPACK and bagId ~= BANK_MAIN and ContainerIDToInventoryID then
    local ok, invId = pcall(ContainerIDToInventoryID, bagId)
    if ok and invId then
      local _, name = itemFromLink(GetInventoryItemLink("player", invId))
      bag.name = name
      bag.itemId = GetInventoryItemID("player", invId)
    end
  end

  for slot = 1, size do
    local info = GetContainerItemInfo and GetContainerItemInfo(bagId, slot)
    local link = (info and info.hyperlink) or GetContainerItemLink(bagId, slot)
    if link then
      local id, name = itemFromLink(link)
      id = (info and info.itemID) or id
      local classId, subclassId, equipLoc = itemCategory(id)
      local sellPrice, bindType = itemBindVendor(id)
      bag.items[#bag.items + 1] = {
        slot = slot,
        id = id,
        count = (info and info.stackCount) or 1,
        quality = info and info.quality,
        icon = info and info.iconFileID,
        name = name,
        classId = classId,
        subclassId = subclassId,
        equipLoc = equipLoc,
        bindType = bindType,
        vendorPrice = (sellPrice and sellPrice > 0) and sellPrice or nil,
      }
    end
  end
  return bag
end

local function scanBags()
  if (GetContainerNumSlots(BACKPACK) or 0) == 0 then return end  -- bags not loaded yet
  local bags = {}
  for bagId = BACKPACK, NUM_BAGS do
    local b = readBag(bagId)
    if b then b.id = bagId; bags[#bags + 1] = b end
  end
  if REAGENT_BAG and REAGENT_BAG > NUM_BAGS and REAGENT_BAG < BANK_FIRST then
    local b = readBag(REAGENT_BAG)
    if b then b.id = REAGENT_BAG; b.profession = true; bags[#bags + 1] = b end
  end
  me.bags = bags
  me.lastUpdate = time()
end

local bankOpen = false
local function scanBank()
  if not bankOpen then return end
  local bank = {}
  local tabNames = bankTabNames(Enum.BankType and Enum.BankType.Character)
  local b = readBag(BANK_MAIN)
  if b then b.id = BANK_MAIN; b.name = b.name or "Bank"; bank[#bank + 1] = b end
  for bagId = BANK_FIRST, BANK_LAST do
    b = readBag(bagId)
    if b then
      b.id = bagId
      if tabNames[bagId] then
        b.name = tabNames[bagId]
      elseif not b.name or b.name:find("%(DNT%)") then
        b.name = "Bank tab " .. (bagId - BANK_FIRST + 1)
      end
      bank[#bank + 1] = b
    end
  end
  -- Never overwrite a saved bank with an empty read (e.g. a frame closing mid-scan).
  if #bank > 0 then
    me.bank = bank
    me.bankScanned = time()
  end

  -- Retail's Warband bank is shared by every character on the account.
  if WARBAND_FIRST and WARBAND_LAST then
    local names = bankTabNames(Enum.BankType and Enum.BankType.Account)
    local tabs = {}
    for bagId = WARBAND_FIRST, WARBAND_LAST do
      local w = readBag(bagId)
      if w then
        w.id = bagId
        w.name = names[bagId] or ("Warband tab " .. (bagId - WARBAND_FIRST + 1))
        tabs[#tabs + 1] = w
      end
    end
    if #tabs > 0 then
      db.warband = { tabs = tabs, scanned = time(), money = (C_Bank and C_Bank.FetchDepositedMoney
        and Enum.BankType and C_Bank.FetchDepositedMoney(Enum.BankType.Account)) or nil }
    end
  end
end

local function scanEquipment()
  local gear = {}
  local total, count = 0, 0
  for slot = 1, 19 do
    local link = GetInventoryItemLink("player", slot)
    if link then
      local id, name = itemFromLink(link)
      id = GetInventoryItemID("player", slot) or id
      local classId, subclassId, equipLoc = itemCategory(id)
      gear[#gear + 1] = {
        slot = slot,
        id = id,
        name = name,
        classId = classId,
        subclassId = subclassId,
        equipLoc = equipLoc,
        quality = GetInventoryItemQuality("player", slot),
        icon = GetInventoryItemTexture("player", slot),
      }
      if slot ~= 4 and slot ~= 19 then   -- shirt and tabard don't count
        local ilvl = (C_Item and C_Item.GetDetailedItemLevelInfo and C_Item.GetDetailedItemLevelInfo(link))
          or (GetItemInfoCompat and select(4, GetItemInfoCompat(link)))
        if ilvl then total = total + ilvl; count = count + 1 end
      end
    end
  end
  me.equipment = gear
  if GetAverageItemLevel then
    me.itemLevel = select(2, GetAverageItemLevel())
  elseif count > 0 then
    me.itemLevel = total / 16
  end
end

-- Walks a header/row list, temporarily expanding collapsed headers so nothing
-- is missed, then puts the player's UI back the way it was. Repeats the
-- expand pass until nothing new turns up, so a header nested inside another
-- collapsed header (retail's currency list has these) gets caught too, once
-- its parent's expansion makes it visible — not just one level deep.
local function withExpandedHeaders(getNum, getInfo, expand, collapse, visit)
  local collapsed = {}
  for _ = 1, 10 do -- a few passes covers any realistic nesting depth
    local foundCollapsed = false
    for i = getNum(), 1, -1 do
      local name, isHeader, isExpanded = getInfo(i)
      if isHeader and not isExpanded then
        collapsed[name] = true
        expand(i)
        foundCollapsed = true
      end
    end
    if not foundCollapsed then break end
  end
  for i = 1, getNum() do visit(i) end
  for i = getNum(), 1, -1 do
    local name, isHeader = getInfo(i)
    if isHeader and collapsed[name] then collapse(i) end
  end
end

-- Retail: professions come from GetProfessions(), not the skill list.
local function scanProfessionsRetail()
  local profs = {}
  local p1, p2, arch, fish, cook = GetProfessions()
  local function add(index, kind)
    if not index then return end
    local name, _, rank, maxRank, _, _, _, _, _, _, lineName = GetProfessionInfo(index)
    if name then
      profs[#profs + 1] = { name = name, rank = rank, max = maxRank, kind = kind,
                            expansion = (lineName and lineName ~= name) and lineName or nil }
    end
  end
  add(p1, "primary"); add(p2, "primary")
  add(cook, "secondary"); add(fish, "secondary"); add(arch, "secondary")
  me.professions = profs
end

local function scanSkills()
  if not GetNumSkillLines then
    if GetProfessions then scanProfessionsRetail() end
    return
  end
  local profs, header = {}, nil
  local wanted = { [TRADE_SKILLS or "Professions"] = "primary", [SECONDARY_SKILLS or "Secondary Skills"] = "secondary" }
  withExpandedHeaders(
    GetNumSkillLines,
    function(i) local n, h, e = GetSkillLineInfo(i); return n, h, e end,
    ExpandSkillHeader, CollapseSkillHeader,
    function(i)
      local name, isHeader, _, rank, _, _, maxRank = GetSkillLineInfo(i)
      if isHeader then
        header = wanted[name]
      elseif header then
        profs[#profs + 1] = { name = name, rank = rank, max = maxRank, kind = header }
      end
    end)
  me.professions = profs
end

-- Every known recipe for whichever profession window is currently open,
-- reagents included — captured the same way the bank is: there's no passive
-- "list every recipe" API, only "list the recipes of the profession you have
-- open right now". Open a trainer/profession window once per profession and
-- this fills in; it never goes stale except by revisiting it.
local function scanRecipes()
  local recipes, profName

  if GetNumTradeSkills then
    -- Legacy trade skill window (classic-style clients, e.g. Forever).
    profName = select(1, GetTradeSkillLine())
    recipes = {}
    withExpandedHeaders(
      GetNumTradeSkills,
      function(i) local n, t, _, e = GetTradeSkillInfo(i); return n, t == "header" or t == "subheader", e end,
      ExpandTradeSkillSubClass, function() end, -- no legacy collapse API; leave categories expanded
      function(i)
        local name, skillType = GetTradeSkillInfo(i)
        if skillType ~= "header" and skillType ~= "subheader" then
          local outId = itemFromLink(GetTradeSkillRecipeLink(i))
          local reagents = {}
          for r = 1, (GetTradeSkillNumReagents(i) or 0) do
            local reagentName, _, reagentCount = GetTradeSkillReagentInfo(i, r)
            local rid = itemFromLink(GetTradeSkillReagentItemLink(i, r))
            if rid then
              reagents[#reagents + 1] = { id = rid, name = reagentName, count = reagentCount or 1,
                                          icon = GetItemIconCompat and GetItemIconCompat(rid) }
            end
          end
          recipes[#recipes + 1] = { id = outId or i, name = name, output = outId,
                                    icon = outId and GetItemIconCompat and GetItemIconCompat(outId), reagents = reagents,
                                    vendorPrice = outId and GetItemInfoCompat and select(11, GetItemInfoCompat(outId)) }
        end
      end)
  elseif C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs then
    -- Modern unified profession API (retail). GetProfessions() — used
    -- elsewhere to list a character's professions without a window open —
    -- has gone quiet on current retail builds, so this also reads the
    -- profession's own name/rank/cap here and merges it into me.professions;
    -- opening each profession once becomes the only way that data arrives,
    -- same as recipes below it.
    local okB, base = pcall(C_TradeSkillUI.GetBaseProfessionInfo)
    profName = (okB and base and base.professionName) or nil
    if profName then
      local profs = {}
      for _, p in ipairs(me.professions or {}) do if p.name ~= profName then profs[#profs + 1] = p end end
      profs[#profs + 1] = {
        name = profName, rank = base.skillLevel or 0, max = base.maxSkillLevel or 0,
        kind = base.isPrimaryProfession and "primary" or "secondary",
      }
      me.professions = profs
    end
    recipes = {}
    for _, id in ipairs(C_TradeSkillUI.GetAllRecipeIDs()) do
      local ok1, info = pcall(C_TradeSkillUI.GetRecipeInfo, id)
      if ok1 and info and info.learned then
        local reagents = {}
        local ok2, schem = pcall(C_TradeSkillUI.GetRecipeSchematic, id, false)
        if ok2 and schem and schem.reagentSlotSchematics then
          for _, slot in ipairs(schem.reagentSlotSchematics) do
            local choice = slot.reagents and slot.reagents[1]
            if choice and choice.itemID then
              local rname = GetItemInfoCompat and select(1, GetItemInfoCompat(choice.itemID))
              if not rname and C_Item and C_Item.RequestLoadItemDataByID then
                -- Item data wasn't cached locally yet; ask for it and pick the
                -- name up on the next scan (see GET_ITEM_INFO_RECEIVED below).
                C_Item.RequestLoadItemDataByID(choice.itemID)
              end
              reagents[#reagents + 1] = { id = choice.itemID, name = rname, count = slot.quantityRequired or 1,
                                          icon = GetItemIconCompat and GetItemIconCompat(choice.itemID) }
            end
          end
        end
        local outId = ok2 and schem and schem.outputItemID or nil
        recipes[#recipes + 1] = { id = id, name = info.name, icon = info.icon, output = outId, reagents = reagents,
                                  vendorPrice = outId and GetItemInfoCompat and select(11, GetItemInfoCompat(outId)) }
      end
    end
  else
    return
  end

  for _, r in ipairs(recipes) do r.profession = profName end
  -- Keep whatever was recorded for other professions; replace this one.
  local merged = {}
  for _, r in ipairs(me.recipes or {}) do
    if r.profession ~= profName then merged[#merged + 1] = r end
  end
  for _, r in ipairs(recipes) do merged[#merged + 1] = r end
  me.recipes = merged
  me.recipesScanned = time()
end

-- Vendor sell price only comes back from GetItemInfo once the client has
-- that item cached — normally only after seeing it on a vendor or in
-- tooltip text. Rather than making the player visit every vendor, ask the
-- client to load each known recipe's output item; GET_ITEM_INFO_RECEIVED
-- picks the price up once it arrives. Safe to call often: items already
-- priced or already requested cost nothing.
local function primeVendorPrices()
  if not me or not me.recipes then return end
  for _, r in ipairs(me.recipes) do
    if r.output and not r.vendorPrice then
      local sell = GetItemInfoCompat and select(11, GetItemInfoCompat(r.output))
      if sell and sell > 0 then
        r.vendorPrice = sell
      elseif C_Item and C_Item.RequestLoadItemDataByID then
        C_Item.RequestLoadItemDataByID(r.output)
      end
    end
  end
end

local function scanReputations()
  local getNum = GetNumFactions or (C_Reputation and C_Reputation.GetNumFactions)
  if not getNum then return end

  local function info(i)
    if GetFactionInfo then
      local name, _, standing, barMin, barMax, value, _, _, isHeader, isCollapsed, hasRep, _, _, factionId = GetFactionInfo(i)
      return { name = name, standing = standing, min = barMin, max = barMax, value = value,
               isHeader = isHeader, isCollapsed = isCollapsed, hasRep = hasRep, id = factionId }
    end
    local d = C_Reputation.GetFactionDataByIndex(i)
    if not d then return {} end
    return { name = d.name, standing = d.reaction, min = d.currentReactionThreshold, max = d.nextReactionThreshold,
             value = d.currentStanding, isHeader = d.isHeader, isCollapsed = d.isCollapsed,
             hasRep = d.isHeaderWithRep, id = d.factionID }
  end
  local expand = ExpandFactionHeader or C_Reputation.ExpandFactionHeader
  local collapse = CollapseFactionHeader or C_Reputation.CollapseFactionHeader

  local reps, group = {}, nil
  withExpandedHeaders(getNum,
    function(i) local f = info(i); return f.name, f.isHeader, not f.isCollapsed end,
    expand, collapse,
    function(i)
      local f = info(i)
      if f.isHeader then group = f.name end
      if f.id and f.id > 0 and (not f.isHeader or f.hasRep) then
        local rep = {
          id = f.id, name = f.name, group = group,
          kind = "standing",
          standing = f.standing,          -- 1 Hated … 4 Neutral … 8 Exalted
          value = f.value,                -- total earned (can be negative)
          min = f.min, max = f.max,       -- thresholds of the current standing
        }
        -- Retail-only reputation types. "label" replaces Hated…Exalted for these.
        if IS_RETAIL and C_Reputation.IsMajorFaction and C_Reputation.IsMajorFaction(f.id) then
          local m = C_MajorFactions and C_MajorFactions.GetMajorFactionData(f.id)
          if m then
            rep.kind, rep.label = "renown", "Renown " .. (m.renownLevel or 0)
            rep.value, rep.min, rep.max = m.renownReputationEarned or 0, 0, m.renownLevelThreshold or 0
          end
        elseif IS_RETAIL and C_GossipInfo and C_GossipInfo.GetFriendshipReputation then
          local fr = C_GossipInfo.GetFriendshipReputation(f.id)
          if fr and fr.friendshipFactionID and fr.friendshipFactionID > 0 then
            rep.kind, rep.label = "friendship", fr.reaction
            rep.value, rep.min = fr.standing or 0, fr.reactionThreshold or 0
            rep.max = fr.nextThreshold or rep.value
          end
        end
        reps[#reps + 1] = rep
      end
    end)
  me.reputations = reps
end

-- Every currency the character has discovered (Honor, seasonal Darkmoon
-- tokens, renown-rank tokens, etc.) — whatever Blizzard's own Currency tab
-- shows. Headers are walked but not recorded, same treatment as reputations.
local function scanCurrencies()
  local getNum = C_CurrencyInfo and C_CurrencyInfo.GetCurrencyListSize
  local getInfo = C_CurrencyInfo and C_CurrencyInfo.GetCurrencyListInfo
  if not (getNum and getInfo) then return end

  local currencies = {}
  withExpandedHeaders(getNum,
    function(i) local c = getInfo(i); return c and c.name, c and c.isHeader, c and c.isHeaderExpanded end,
    function(i) C_CurrencyInfo.ExpandCurrencyList(i, true) end,
    function(i) C_CurrencyInfo.ExpandCurrencyList(i, false) end,
    function(i)
      local c = getInfo(i)
      if c and not c.isHeader and c.discovered and c.currencyID then
        currencies[#currencies + 1] = {
          id = c.currencyID, name = c.name, icon = c.iconFileID,
          quantity = c.quantity, maxQuantity = (c.maxQuantity or 0) > 0 and c.maxQuantity or nil,
          quality = c.quality,
        }
      end
    end)
  me.currencies = currencies
end

local function scanMail()
  if not GetInboxNumItems then return end
  local num = GetInboxNumItems()
  local soonest
  for i = 1, num do
    local daysLeft = select(7, GetInboxHeaderInfo(i))
    if daysLeft and (not soonest or daysLeft < soonest) then soonest = daysLeft end
  end
  me.mail = { count = num, soonestExpiry = soonest and (time() + math.floor(soonest * 86400)) or nil, scanned = time() }
end

-- Time played arrives via TIME_PLAYED_MSG. We ask once per login and hide the
-- chat line that our own request would otherwise print.
local playedAt
local hidePlayedMessage = false
local function requestPlayed()
  if not RequestTimePlayed then return end
  hidePlayedMessage = true
  RequestTimePlayed()
end
-- Retail's chat code is stricter about add-ons replacing its functions, so we
-- only hide the line on classic-style clients (Forever). On Retail, the
-- "Total time played" line simply shows once at login.
if not IS_RETAIL and ChatFrame_DisplayTimePlayed then
  local original = ChatFrame_DisplayTimePlayed
  ChatFrame_DisplayTimePlayed = function(...)
    if hidePlayedMessage then hidePlayedMessage = false; return end
    return original(...)
  end
end

local function scanAll()
  scanBasics(); scanMoney(); scanXP(); scanLocation(); primeVendorPrices()
  scanBags(); scanEquipment(); scanSkills(); scanReputations(); scanCurrencies()
end

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------
local frame = CreateFrame("Frame")
local handlers = {}
local pending = {}

-- Coalesce bursts of events (looting, vendoring) into one scan per second.
local function soon(key, fn)
  if pending[key] then return end
  pending[key] = true
  C_Timer.After(1, function() pending[key] = nil; if me then fn() end end)
end

handlers.PLAYER_LOGIN = function()
  ensureDB()
  scanAll()
  requestPlayed()
end
handlers.PLAYER_ENTERING_WORLD = function() if me then scanLocation(); soon("all", scanAll) end end
handlers.BAG_UPDATE_DELAYED = function() soon("bags", function() scanBags(); scanBank() end) end
handlers.PLAYER_MONEY = function() if me then scanMoney() end end
handlers.PLAYER_XP_UPDATE = function() if me then scanXP() end end
handlers.UPDATE_EXHAUSTION = handlers.PLAYER_XP_UPDATE
handlers.PLAYER_LEVEL_UP = function() soon("all", scanAll) end
handlers.PLAYER_UPDATE_RESTING = function() if me then scanXP(); scanLocation() end end
handlers.ZONE_CHANGED = function() if me then scanLocation() end end
handlers.ZONE_CHANGED_NEW_AREA = handlers.ZONE_CHANGED
handlers.ZONE_CHANGED_INDOORS = handlers.ZONE_CHANGED
handlers.PLAYER_EQUIPMENT_CHANGED = function() soon("gear", scanEquipment) end
handlers.SKILL_LINES_CHANGED = function() soon("skills", scanSkills) end
handlers.UPDATE_FACTION = function() soon("reps", scanReputations) end
handlers.TRADE_SKILL_SHOW = function() if me then soon("recipes", scanRecipes) end end
handlers.TRADE_SKILL_LIST_UPDATE = handlers.TRADE_SKILL_SHOW
-- Reagent item data a scan just asked for (see RequestLoadItemDataByID
-- above) arrives async; pick the name up once it does. The TRADE_SKILL_SHOW
-- half is a no-op while no profession window is open, since that scan then
-- simply finds nothing; primeVendorPrices works either way.
handlers.GET_ITEM_INFO_RECEIVED = function(...)
  if me then primeVendorPrices() end
  handlers.TRADE_SKILL_SHOW(...)
end
handlers.CURRENCY_DISPLAY_UPDATE = function() soon("currency", scanCurrencies) end
handlers.MAIL_INBOX_UPDATE = function() soon("mail", scanMail) end
handlers.BANKFRAME_OPENED = function() bankOpen = true; soon("bank", scanBank) end
handlers.BANKFRAME_CLOSED = function() bankOpen = false end
handlers.PLAYERBANKSLOTS_CHANGED = function() soon("bank", scanBank) end
handlers.TIME_PLAYED_MSG = function(total, thisLevel)
  if not me then return end
  me.played, me.playedThisLevel = total, thisLevel
  playedAt = GetTime()
  -- Only ever hide the reply to our own request, never a later /played.
  C_Timer.After(0, function() hidePlayedMessage = false end)
end
handlers.PLAYER_LOGOUT = function()
  if not me then return end
  -- Money and XP are already kept current by the PLAYER_MONEY/PLAYER_XP_UPDATE/
  -- PLAYER_UPDATE_RESTING events; don't re-read GetMoney()/scanXP() here —
  -- UnitXPMax() can come back 0 this late in logout, clobbering the correct
  -- saved value (xpMax = 0, confirmed in a live SavedVariables dump) with
  -- nothing to gain.
  scanLocation()
  if playedAt and me.played then
    local extra = math.floor(GetTime() - playedAt)
    me.played = me.played + extra
    me.playedThisLevel = (me.playedThisLevel or 0) + extra
  end
  me.lastLogout = time()
end

for event in pairs(handlers) do
  pcall(frame.RegisterEvent, frame, event)   -- skip events this client doesn't have
end
-- ---------------------------------------------------------------------------
-- Public API for the optional in-game panel (Rosterbook_UI) and other add-ons
-- ---------------------------------------------------------------------------
local UI_ADDON = "Rosterbook_UI"
local ICON = "Interface\\Icons\\inv_misc_note_05"
local AddOns = C_AddOns or {}
local GetAddOnInfoCompat = AddOns.GetAddOnInfo or GetAddOnInfo
local LoadAddOnCompat = AddOns.LoadAddOn or LoadAddOn
local IsAddOnLoadedCompat = AddOns.IsAddOnLoaded or IsAddOnLoaded

local API = {}
Rosterbook = API
API.SCHEMA = SCHEMA
API.IS_RETAIL = IS_RETAIL and true or false

function API.GetDB() return db end
function API.GetCurrentGUID() return me and me.guid end
function API.Rescan()
  if not me then return end
  scanAll(); scanBank()
end

-- Removes a character (deleted, transferred) from the saved data. The
-- character you're logged in on can't be removed; it would come straight back.
function API.ForgetCharacter(guid)
  if db and guid and guid ~= API.GetCurrentGUID() then
    db.characters[guid] = nil
    return true
  end
  return false
end

-- Listeners run shortly after a burst of scans, never more than once a second.
local listeners = {}
function API.RegisterCallback(fn) listeners[#listeners + 1] = fn end
local notifyPending = false
local function notify()
  if notifyPending or #listeners == 0 then return end
  notifyPending = true
  C_Timer.After(1.5, function()
    notifyPending = false
    for _, fn in ipairs(listeners) do pcall(fn) end
  end)
end

-- Is the optional panel installed and enabled?
function API.HasPanel()
  if not GetAddOnInfoCompat then return false end
  local ok, name, _, _, _, reason = pcall(GetAddOnInfoCompat, UI_ADDON)
  return ok and name ~= nil and reason ~= "MISSING" and reason ~= "DISABLED"
end

-- Loads the panel on first use (it costs no memory until then) and toggles it.
function API.Toggle()
  if not me then return end
  if not IsAddOnLoadedCompat(UI_ADDON) then
    local loaded, reason = LoadAddOnCompat(UI_ADDON)
    if not loaded then
      print(("|cffd9a441RosterBook|r: the in-game panel isn't available (%s). Enable \"RosterBook - In-game panel\" in the AddOns list.")
        :format(_G["ADDON_" .. tostring(reason)] or tostring(reason)))
      return
    end
  end
  if API.Panel then API.Panel.Toggle() end
end

-- Retail's add-on compartment (the button under the minimap) calls this by name.
function Rosterbook_OnAddonCompartmentClick() API.Toggle() end

frame:SetScript("OnEvent", function(_, event, ...)
  handlers[event](...)
  if me then notify() end
end)

-- ---------------------------------------------------------------------------
-- Launchers: LibDataBroker (Titan, ChocolateBar, ElvUI…) when another add-on
-- provides it, otherwise a small minimap button. Only when the panel exists.
-- ---------------------------------------------------------------------------
local settings

local function tooltipLines(tt)
  tt:AddLine("RosterBook")
  tt:AddLine("|cffffffffClick|r to open your characters.", 0.8, 0.8, 0.8)
  tt:AddLine("|cffffffffDrag|r to move this button.", 0.8, 0.8, 0.8)
end

local function createMinimapButton()
  if not Minimap or settings.minimap.hide or API.minimapButton then return end
  local b = CreateFrame("Button", "RosterbookMinimapButton", Minimap)
  API.minimapButton = b
  b:SetSize(31, 31)
  b:SetFrameStrata("MEDIUM")
  b:SetFrameLevel(8)
  b:RegisterForClicks("AnyUp")
  b:RegisterForDrag("LeftButton")
  b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
  local bg = b:CreateTexture(nil, "BACKGROUND")
  bg:SetSize(20, 20); bg:SetPoint("TOPLEFT", 7, -5)
  bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
  local icon = b:CreateTexture(nil, "ARTWORK")
  icon:SetSize(18, 18); icon:SetPoint("TOPLEFT", 7, -6)
  icon:SetTexture(ICON)
  icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  local border = b:CreateTexture(nil, "OVERLAY")
  border:SetSize(53, 53); border:SetPoint("TOPLEFT")
  border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")

  local function place()
    local a = math.rad(settings.minimap.angle)
    local r = (Minimap:GetWidth() or 140) / 2 + 10
    b:ClearAllPoints()
    b:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * r, math.sin(a) * r)
  end
  local function follow()
    local mx, my = Minimap:GetCenter()
    local px, py = GetCursorPosition()
    local scale = Minimap:GetEffectiveScale()
    settings.minimap.angle = math.deg(math.atan2(py / scale - my, px / scale - mx)) % 360
    place()
  end
  b:SetScript("OnDragStart", function(self) self:SetScript("OnUpdate", follow) end)
  b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
  b:SetScript("OnClick", function() API.Toggle() end)
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT"); tooltipLines(GameTooltip); GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  place()
end

function API.SetMinimapButtonShown(show)
  settings.minimap.hide = not show
  if show then
    createMinimapButton()
    if API.minimapButton then API.minimapButton:Show() end
  elseif API.minimapButton then
    API.minimapButton:Hide()
  end
end
function API.IsMinimapButtonShown() return settings and not settings.minimap.hide end

local function setupLaunchers()
  RosterbookSettings = RosterbookSettings or {}
  settings = RosterbookSettings
  settings.minimap = settings.minimap or { angle = 200, hide = false }
  if not API.HasPanel() then return end

  local LDB = LibStub and LibStub("LibDataBroker-1.1", true)
  if LDB and not API.broker then
    API.broker = LDB:NewDataObject("RosterBook", {
      type = "launcher", label = "RosterBook", icon = ICON,
      OnClick = function() API.Toggle() end,
      OnTooltipShow = function(tt) tt:AddLine("RosterBook"); tt:AddLine("|cffffffffClick|r to open your characters.", 0.8, 0.8, 0.8) end,
    })
  end
  createMinimapButton()
end

local onLogin = handlers.PLAYER_LOGIN
handlers.PLAYER_LOGIN = function()
  onLogin()
  setupLaunchers()
end

-- ---------------------------------------------------------------------------
-- /rosterbook
-- ---------------------------------------------------------------------------
local function printStatus()
  local n = 0
  for _ in pairs(db.characters) do n = n + 1 end
  local bank = me.bankScanned and date("%b %d %H:%M", me.bankScanned) or "never — visit a banker once"
  print(("|cffd9a441RosterBook|r: tracking %d character%s. This character's bank last saved: %s.")
    :format(n, n == 1 and "" or "s", bank))
  print("Data reaches the companion app when you log out or /reload. |cffaaaaaa/rosterbook scan|r rescans now.")
end

SLASH_ROSTERBOOK1 = "/rosterbook"
SLASH_ROSTERBOOK2 = "/rb"
SlashCmdList.ROSTERBOOK = function(msg)
  if not me then return end
  msg = (msg or ""):lower():match("^%s*(.-)%s*$")
  if msg == "scan" then
    API.Rescan()
    print("|cffd9a441RosterBook|r: rescanned. Type /reload to save it for the companion app.")
  elseif msg == "status" or (msg == "" and not API.HasPanel()) then
    printStatus()
  elseif msg == "minimap" then
    API.SetMinimapButtonShown(not API.IsMinimapButtonShown())
    print("|cffd9a441RosterBook|r: minimap button " .. (API.IsMinimapButtonShown() and "shown." or "hidden."))
  elseif msg == "" or msg == "show" then
    API.Toggle()
  else
    print("|cffd9a441RosterBook|r: |cffaaaaaa/rb|r opens the panel, |cffaaaaaa/rb scan|r rescans, |cffaaaaaa/rb status|r, |cffaaaaaa/rb minimap|r.")
  end
end
