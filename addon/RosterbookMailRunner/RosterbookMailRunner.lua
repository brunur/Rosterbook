--[[
  RosterBook Mail Runner — fills in the real Send Mail window from the
  routing RosterbookMail already computed, and attaches the items. The
  player still clicks Blizzard's own Send button for every batch — same
  rule every other live-action add-on here follows (Disenchant, Snipe):
  nothing consequential happens without a real player click.

  Attaching uses the same PickupContainerItem + ClickSendMailItemButton
  pair every mail-batching add-on on this client uses (Postal and others);
  it's not a protected action, so it needs no hardware-event click of its
  own, only the final Send does.

  A mail can only hold 12 attachments at once, so "Send Usual" fills one
  batch and leaves the rest queued. RosterbookMailDB itself only refreshes
  on the desktop app's own schedule, so what's already been queued this
  session is tracked locally (`sentCounts`) — otherwise a second batch
  would just re-offer items the first batch already attached.

  Verified live: the panel renders and lists correctly. Attaching itself
  is still being verified against a real mailbox — every click is
  pcall-wrapped and reports errors to chat so a failure is visible instead
  of silently doing nothing.
]]

local ADDON = ...

-- Retail moved several bag functions onto C_Container, keeping the old
-- globals only on some clients — same shim RosterbookDisenchant uses for
-- the read side of this, needed here for the write side (picking an item
-- up out of a bag).
local PickupContainerItemCompat = (C_Container and C_Container.PickupContainerItem) or PickupContainerItem

local RefreshPanel
local FillAndAttach
local FillInfo
local ApplyAppearance

-- Every click handler below is wrapped in this, the same way the event
-- handler at the bottom of this file is — attaching is untested across
-- every client this add-on declares support for, and a silent Lua error
-- here (easy to miss with Lua errors off, which is the default) would
-- otherwise look exactly like "nothing happened".
local function Guarded(fn)
  return function(...)
    local ok, err = pcall(fn, ...)
    if not ok then print("|cffff0000[" .. ADDON .. " ERROR]|r", err) end
  end
end

-- Full display name, matching the "First Last" form Rosterbook now stores
-- in job.character on realms (Forever) with a surname — UnitName("player")'s
-- second return is always nil there otherwise, so plain-name realms are
-- unaffected.
local function CharacterName()
  local first, second = UnitName("player")
  if second and second ~= "" then return first .. " " .. second end
  return first
end
local function RealmName() return GetRealmName() end

local function Settings()
  RosterbookMailRunnerDB = RosterbookMailRunnerDB or { bankAltKey = nil, kinds = {} }
  RosterbookMailRunnerDB.kinds = RosterbookMailRunnerDB.kinds or {}
  return RosterbookMailRunnerDB
end

-- The in-game panel's own appearance settings (RosterbookUIDB), shared
-- rather than a second, separate set here — so turning down opacity or
-- bumping text size once covers both windows instead of drifting apart.
-- That saved variable is only guaranteed to exist once Rosterbook_UI itself
-- has loaded (it's load-on-demand); default to its own stock defaults
-- until then, and write straight into the same table either way, so it's
-- already there waiting the first time that panel opens too.
local UI_OPACITY_DEFAULT = 0.95
local UI_FONT_SIZE_DEFAULT = math.floor(select(2, GameFontHighlightSmall:GetFont()) + 0.5)

-- Rosterbook_UI is LoadOnDemand, so until the player actually opens that
-- panel this session, RosterbookUIDB doesn't exist yet. Creating it fresh
-- here instead isn't enough to "share" it: if Rosterbook_UI then loads
-- later in the same session, WoW's own SavedVariables loading overwrites
-- the global wholesale with last session's file content, discarding
-- whatever got set here in the meantime. Force that addon to load (without
-- opening its window) so RosterbookUIDB is always the one real table —
-- loaded once, then shared in memory for the rest of the session, same as
-- any other global.
local AddOns = C_AddOns or {}
local LoadAddOnCompat = AddOns.LoadAddOn or LoadAddOn
local IsAddOnLoadedCompat = AddOns.IsAddOnLoaded or IsAddOnLoaded

local function EnsureUILoaded()
  if IsAddOnLoadedCompat and LoadAddOnCompat and not IsAddOnLoadedCompat("Rosterbook_UI") then
    pcall(LoadAddOnCompat, "Rosterbook_UI")
  end
end

local function SharedAppearance()
  EnsureUILoaded()
  RosterbookUIDB = RosterbookUIDB or {}
  -- Rosterbook_UI nests its own settings under .settings, not top-level —
  -- writing there instead of to RosterbookUIDB directly is what actually
  -- makes this shared with the main panel.
  RosterbookUIDB.settings = RosterbookUIDB.settings or {}
  local s = RosterbookUIDB.settings
  s.opacity = s.opacity or UI_OPACITY_DEFAULT
  s.fontSize = s.fontSize or UI_FONT_SIZE_DEFAULT
  return s
end

-- ---------------------------------------------------------------------------
-- This character's queue — the desktop app's own routing plan when it's
-- running and has one for this character, otherwise worked out here from
-- Rosterbook's own account-wide data (works with the in-game add-on alone,
-- no desktop app needed).
-- ---------------------------------------------------------------------------

-- Mirrors mail::Kind in crates/core/src/mail.rs — same classId/bindType
-- numbers, same three kinds. Keep the two in step by hand; there's no way
-- to share them between a Lua add-on and the Rust core.
local CLASS_TRADE_GOODS, CLASS_REAGENT, CLASS_WEAPON, CLASS_ARMOR = 7, 5, 2, 4
local CLASS_CONSUMABLE, CLASS_CONTAINER, CLASS_GEM, CLASS_RECIPE, CLASS_MISCELLANEOUS = 0, 1, 3, 9, 15
local BIND_ON_EQUIP = 2

-- Enum.ItemSubclass under Trade Goods (classId 7) — mirrors the
-- SUBCLASS_* consts in mail.rs. Stable since Classic (same grouping
-- Auctionator/TSM use), unlike item level's client-specific tables.
local SUBCLASS_CLOTH, SUBCLASS_LEATHER, SUBCLASS_METAL_AND_STONE, SUBCLASS_HERB, SUBCLASS_ELEMENTAL = 5, 6, 7, 9, 10
local TRADE_GOODS_SPLIT_SUBCLASSES = { [SUBCLASS_CLOTH] = true, [SUBCLASS_LEATHER] = true, [SUBCLASS_METAL_AND_STONE] = true, [SUBCLASS_HERB] = true, [SUBCLASS_ELEMENTAL] = true }

local function ItemMatchesKind(kindKey, item)
  if kindKey == "tradeGoods" then return item.classId == CLASS_TRADE_GOODS and not TRADE_GOODS_SPLIT_SUBCLASSES[item.subclassId] end
  if kindKey == "reagents" then return item.classId == CLASS_REAGENT end
  if kindKey == "boeGear" then return item.bindType == BIND_ON_EQUIP and (item.classId == CLASS_WEAPON or item.classId == CLASS_ARMOR) end
  if kindKey == "consumables" then return item.classId == CLASS_CONSUMABLE end
  if kindKey == "gems" then return item.classId == CLASS_GEM end
  if kindKey == "recipes" then return item.classId == CLASS_RECIPE end
  if kindKey == "containers" then return item.classId == CLASS_CONTAINER end
  if kindKey == "miscellaneous" then return item.classId == CLASS_MISCELLANEOUS end
  if kindKey == "cloth" then return item.classId == CLASS_TRADE_GOODS and item.subclassId == SUBCLASS_CLOTH end
  if kindKey == "leather" then return item.classId == CLASS_TRADE_GOODS and item.subclassId == SUBCLASS_LEATHER end
  if kindKey == "oreAndStone" then return item.classId == CLASS_TRADE_GOODS and item.subclassId == SUBCLASS_METAL_AND_STONE end
  if kindKey == "herbs" then return item.classId == CLASS_TRADE_GOODS and item.subclassId == SUBCLASS_HERB end
  if kindKey == "elemental" then return item.classId == CLASS_TRADE_GOODS and item.subclassId == SUBCLASS_ELEMENTAL end
  return false
end

-- Every kind this add-on knows how to route — used both to build the
-- checkbox grid (KIND_FILTERS below, which adds the label) and, here, as
-- the full set a character routes by default when no box is checked.
local KIND_KEYS = {
  "boeGear", "tradeGoods", "reagents", "consumables", "gems", "recipes", "containers", "miscellaneous",
  "cloth", "leather", "oreAndStone", "herbs", "elemental",
}

local function SyncedJob()
  local db = _G.RosterbookMailDB
  if not db or not db.jobs then return nil end
  local name, realm = CharacterName(), RealmName()
  for _, job in ipairs(db.jobs) do
    if job.character == name and job.realm == realm then
      return job
    end
  end
  return nil
end

-- Same routing `mail::plan` does, run locally off Rosterbook's own
-- account-wide RosterbookDB (every alt's bags, kept live while each is
-- logged in) instead of the desktop app's SavedVariables sync.
-- Second return is a human reason for a nil job, shown in the panel's
-- status line instead of a flat "Nothing waiting" so it's clear which of
-- several unrelated causes is actually blocking a given character, rather
-- than guessing from the in-game side alone.
-- Just the bank alt's own name, independent of whether there's anything
-- to mail — the "Bank Alt" button fills the recipient from this even when
-- no items match the current filter, instead of silently doing nothing.
local function BankAltName()
  local settings = Settings()
  if not settings.bankAltKey then return nil end
  local db = _G.RosterbookDB
  if not db or not db.characters then return nil end
  local bankAlt = db.characters[settings.bankAltKey]
  return bankAlt and bankAlt.name or nil
end

local function LocalJob()
  local settings = Settings()
  if not settings.bankAltKey then return nil, "No bank alt chosen (gear icon, then pick one)." end
  local db = _G.RosterbookDB
  if not db or not db.characters then return nil, "RosterBook hasn't recorded any characters yet." end
  local myGuid = UnitGUID("player")
  if myGuid == settings.bankAltKey then return nil, "This is the bank alt -- it doesn't mail itself." end
  local bankAlt = db.characters[settings.bankAltKey]
  if not bankAlt or not bankAlt.name then return nil, "Bank alt hasn't logged in with RosterBook yet." end
  local me = db.characters[myGuid]
  if not me or not me.bags then return nil, "This character's bags haven't been scanned yet." end

  -- No box checked means no filter at all — every item in every bag is a
  -- candidate. Checking one or more boxes narrows it down to just BOE
  -- gear/Trade Goods/Reagents (items that match none of the checked kinds
  -- are left out entirely).
  local anyChecked = next(settings.kinds) ~= nil

  local items = {}
  local function AddItem(item, kind)
    local existing = items[item.id]
    if existing then
      existing.count = existing.count + item.count
    else
      items[item.id] = { itemId = item.id, name = item.name, icon = item.icon, quality = item.quality, count = item.count, kind = kind }
    end
  end

  for _, bag in ipairs(me.bags) do
    for _, item in ipairs(bag.items or {}) do
      local matchedKind
      for _, kindKey in ipairs(KIND_KEYS) do
        if ItemMatchesKind(kindKey, item) then matchedKind = kindKey; break end
      end
      if anyChecked then
        if matchedKind and settings.kinds[matchedKind] then AddItem(item, matchedKind) end
      else
        AddItem(item, matchedKind)
      end
    end
  end

  local list = {}
  for _, v in pairs(items) do list[#list + 1] = v end
  if #list == 0 then
    return nil, (anyChecked and "Nothing in bags matches the checked filter." or "Bags are empty.")
  end
  table.sort(list, function(a, b) return a.name < b.name end)
  return { character = CharacterName(), realm = RealmName(), recipient = bankAlt.name, items = list }
end

-- Local wins whenever it has an answer — it's reading this character's
-- actual bags right now, so it can't go stale the way a desktop-synced job
-- can (last plan() run, however long ago, for whatever kinds were ticked
-- there then). The synced job is only a fallback for a character the
-- desktop app has already worked out a job for but whose current bags
-- RosterbookDB doesn't have a snapshot of yet (e.g. hasn't logged in since
-- Rosterbook's own bag scan last ran).
local function CurrentJob()
  local job, reason = LocalJob()
  if job then return job end
  local synced = SyncedJob()
  if synced and synced.items and #synced.items > 0 then return synced end
  return nil, reason
end

-- itemId -> how much of it this session has already queued into a batch,
-- so a sent/queued item isn't re-offered before the next resync.
local sentCounts = {}

local function RemainingItems()
  local job, reason = CurrentJob()
  if not job then return nil, nil, reason end
  local items = {}
  for _, row in ipairs(job.items) do
    local left = row.count - (sentCounts[row.itemId] or 0)
    if left > 0 then
      items[#items + 1] = { itemId = row.itemId, name = row.name, icon = row.icon, quality = row.quality, count = left, kind = row.kind }
    end
  end
  return job, items
end

-- ---------------------------------------------------------------------------
-- Attaching — one bag stack per attachment slot, up to however many are
-- still free. Only items this job actually wants are touched.
-- ---------------------------------------------------------------------------

local ATTACH_SLOTS = _G.ATTACHMENTS_MAX_SEND or 12

local function FirstFreeAttachSlot()
  for i = 1, ATTACH_SLOTS do
    if not GetSendMailItem(i) then return i end
  end
  return nil
end

-- Checked once per attach attempt rather than once at load, since the real
-- Mail UI is often a load-on-demand add-on (Blizzard_MailInfoUI or
-- similar) that may not have finished loading the instant MAIL_SHOW fires.
local function RequireAttachApi()
  if type(ClickSendMailItemButton) ~= "function" then
    error("ClickSendMailItemButton doesn't exist on this client — attaching isn't supported here, only Fill Info is.")
  end
end

-- Regular bags are 0..NUM_BAG_SLOTS; the dedicated Reagent Bag (profession
-- materials get auto-sorted into it) sits past that range and is otherwise
-- invisible to this loop — same bag Rosterbook's own scanner adds on top of
-- its own NUM_BAGS range for the exact same reason.
local REAGENT_BAG = (Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag) or 5

local function FindBagSlotsFor(wantedIds)
  local found = {}
  local numBags = _G.NUM_BAG_SLOTS or 4
  local bagsToSearch = { }
  for bag = 0, numBags do bagsToSearch[#bagsToSearch + 1] = bag end
  if REAGENT_BAG and REAGENT_BAG > numBags then bagsToSearch[#bagsToSearch + 1] = REAGENT_BAG end
  for _, bag in ipairs(bagsToSearch) do
    local slots = C_Container.GetContainerNumSlots(bag) or 0
    for slot = 1, slots do
      local info = C_Container.GetContainerItemInfo(bag, slot)
      if info and info.itemID and wantedIds[info.itemID] and not info.isLocked then
        found[#found + 1] = { bag = bag, slot = slot, itemId = info.itemID, count = info.stackCount or 1 }
      end
    end
  end
  return found
end

local function AttachBatch()
  RequireAttachApi()
  local job, remaining = RemainingItems()
  if not job or #remaining == 0 then return 0 end

  local wantedIds = {}
  for _, r in ipairs(remaining) do wantedIds[r.itemId] = true end

  local attached = 0
  for _, bagSlot in ipairs(FindBagSlotsFor(wantedIds)) do
    local freeSlot = FirstFreeAttachSlot()
    if not freeSlot then break end
    PickupContainerItemCompat(bagSlot.bag, bagSlot.slot)
    ClickSendMailItemButton(freeSlot)
    ClearCursor()
    sentCounts[bagSlot.itemId] = (sentCounts[bagSlot.itemId] or 0) + bagSlot.count
    attached = attached + 1
  end
  return attached
end

-- Attaches every bag stack of a single item (clicking a row) — bags with
-- "combine stacks" display on can show one count that's really split across
-- several bag slots (e.g. 40 Light Leather as two 20-stacks), so taking only
-- the first match here would silently leave the rest behind. Bounded by
-- free attachment slots, same cap AttachBatch already uses.
local function AttachSingle(itemId)
  RequireAttachApi()
  if not itemId then return end
  local bagSlots = FindBagSlotsFor({ [itemId] = true })
  if #bagSlots == 0 then
    print("|cffff9900[" .. ADDON .. "]|r Couldn't find that item in your bags anymore.")
    return
  end
  local attached = 0
  for _, bagSlot in ipairs(bagSlots) do
    local freeSlot = FirstFreeAttachSlot()
    if not freeSlot then
      if attached == 0 then print("|cffff9900[" .. ADDON .. "]|r All 12 attachment slots are full — send this batch first.") end
      break
    end
    PickupContainerItemCompat(bagSlot.bag, bagSlot.slot)
    ClickSendMailItemButton(freeSlot)
    ClearCursor()
    sentCounts[itemId] = (sentCounts[itemId] or 0) + bagSlot.count
    attached = attached + 1
  end
  RefreshPanel()
end

-- ---------------------------------------------------------------------------
-- Filling the recipient/subject fields — its own button, since sometimes
-- you just want the fields set without attaching anything yet.
-- ---------------------------------------------------------------------------

-- The recipient box has its own OnTextChanged (friend/guild name
-- autocomplete) — a plain SetText fires it mid-call on a two-word name like
-- "Roster Book" and it was overwriting our text down to just the first
-- word, matching only the base name it recognized. Swapping the handler
-- out for the moment of the SetText stops that from firing at all.
local function SetEditBoxTextSafely(box, text)
  local handler = box:GetScript("OnTextChanged")
  if handler then box:SetScript("OnTextChanged", nil) end
  box:SetText(text)
  box:SetCursorPosition(#text)
  if handler then box:SetScript("OnTextChanged", handler) end
end

FillInfo = function()
  local job = CurrentJob()
  local recipient = job and job.recipient or BankAltName()
  if not recipient then
    print("|cffff9900[" .. ADDON .. "]|r No bank alt chosen yet -- click the gear icon and pick one.")
    return
  end
  SetEditBoxTextSafely(SendMailNameEditBox, recipient)
  SetEditBoxTextSafely(SendMailSubjectEditBox, "Transfer from " .. CharacterName())
end

-- ---------------------------------------------------------------------------
-- Picking a different recipient — every other character RosterBook has ever
-- seen on this account, read straight out of RosterbookDB (the exporter's
-- own saved variable, account-wide so it already lists every alt that's
-- logged in with the addon, not just this character's own job).
-- ---------------------------------------------------------------------------

local function OtherCharacters()
  local db = _G.RosterbookDB
  local out = {}
  if not db or not db.characters then return out end
  local myGuid = UnitGUID("player")
  for guid, char in pairs(db.characters) do
    if char.name and char.realm and guid ~= myGuid then
      out[#out + 1] = { guid = guid, name = char.name, realm = char.realm }
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- Same-realm mail just needs the plain name; anything else needs the
-- "Name-Realm" form, realm with spaces stripped, same as the default chat
-- autocomplete produces for a cross-realm whisper target.
local function MailAddressFor(char)
  if char.realm == RealmName() then return char.name end
  return char.name .. "-" .. char.realm:gsub("%s+", "")
end

local function FillRecipient(address)
  SetEditBoxTextSafely(SendMailNameEditBox, address)
  if SendMailSubjectEditBox:GetText() == "" then
    SetEditBoxTextSafely(SendMailSubjectEditBox, "Transfer from " .. CharacterName())
  end
end

-- "Send Usual" — fills recipient/subject too (only if still blank, so it
-- never clobbers something already typed) and attaches one batch.
FillAndAttach = function()
  local job = CurrentJob()
  if not job then return end
  if SendMailNameEditBox:GetText() == "" then
    SetEditBoxTextSafely(SendMailNameEditBox, job.recipient)
  end
  if SendMailSubjectEditBox:GetText() == "" then
    SetEditBoxTextSafely(SendMailSubjectEditBox, "Transfer from " .. CharacterName())
  end
  AttachBatch()
  RefreshPanel()
end

-- ---------------------------------------------------------------------------
-- UI: a scrollable panel beside the real Send Mail frame, the same height
-- as it, with an icon + quality-colored name per item.
-- ---------------------------------------------------------------------------

local ROW_HEIGHT = 20
local PANEL_WIDTH = 300

-- Mirrors mail::Kind — key is what row.kind carries over the wire, label is
-- what the checkbox shows.
local KIND_LABELS = {
  boeGear = "BOE",
  tradeGoods = "Trade",
  reagents = "Reagent",
  consumables = "Consumable",
  gems = "Gem",
  recipes = "Recipe",
  containers = "Bag",
  miscellaneous = "Misc",
  cloth = "Cloth",
  leather = "Leather",
  oreAndStone = "Ore/Stone",
  herbs = "Herb",
  elemental = "Elemental",
}
local KIND_FILTERS = {}
for _, key in ipairs(KIND_KEYS) do KIND_FILTERS[#KIND_FILTERS + 1] = { key = key, label = KIND_LABELS[key] } end

-- Exposed so Rosterbook_UI's Settings tab can offer the same bank-alt and
-- category defaults this panel does, instead of a second copy of the keys
-- and labels drifting out of step with mail::Kind.
RosterbookMailRunner = RosterbookMailRunner or {}
RosterbookMailRunner.KIND_FILTERS = KIND_FILTERS
RosterbookMailRunner.Settings = Settings
RosterbookMailRunner.OtherCharacters = OtherCharacters

local panel, scroll, scrollChild
local itemRows = {}

-- Clicking a row attaches one bag stack of that item — faster than "Send
-- All" when only a couple of specific things are wanted this trip.
local function CreateRow(parent, index)
  local row = CreateFrame("Button", nil, parent)
  row:SetSize(1, ROW_HEIGHT)
  row:SetPoint("TOPLEFT", 0, -(index - 1) * ROW_HEIGHT)
  row:SetPoint("TOPRIGHT", 0, -(index - 1) * ROW_HEIGHT)
  row:SetScript("OnClick", Guarded(function(self) AttachSingle(self.itemId) end))

  local highlight = row:CreateTexture(nil, "HIGHLIGHT")
  highlight:SetAllPoints()
  highlight:SetColorTexture(1, 1, 1, 0.08)

  row.icon = row:CreateTexture(nil, "ARTWORK")
  row.icon:SetSize(ROW_HEIGHT - 4, ROW_HEIGHT - 4)
  row.icon:SetPoint("LEFT", 2, 0)

  row.text = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  row.text:SetPoint("LEFT", row.icon, "RIGHT", 6, 0)
  row.text:SetPoint("RIGHT", row, "RIGHT", -2, 0)
  row.text:SetJustifyH("LEFT")

  return row
end

local function QualityHex(quality)
  local color = _G.ITEM_QUALITY_COLORS and _G.ITEM_QUALITY_COLORS[quality]
  return (color and color.hex) or "|cffffffff"
end

-- ---------------------------------------------------------------------------
-- Appearance (opacity/text size) has no settings UI of its own — the gear
-- just opens the main RosterBook panel's Settings tab, the one place that
-- actually owns SharedAppearance's values, instead of a second control
-- surface that only looked shared.
-- ---------------------------------------------------------------------------

local function OpenMainSettings()
  EnsureUILoaded()
  local main = _G.Rosterbook
  if main and main.Panel and main.Panel.ShowSettings then
    main.Panel.ShowSettings()
  end
end

-- Live sync while both windows are open: the main panel calls this (via
-- Panel.OnAppearanceChanged) whenever its own opacity/text-size slider
-- moves, instead of this window only picking the change up on its next
-- RefreshPanel/OnShow.
local appearanceSyncHooked = false
local function HookAppearanceSync()
  if appearanceSyncHooked then return end
  EnsureUILoaded()
  local main = _G.Rosterbook
  if not (main and main.Panel and main.Panel.OnAppearanceChanged) then return end
  main.Panel.OnAppearanceChanged(function() ApplyAppearance() end)
  appearanceSyncHooked = true
end

ApplyAppearance = function()
  if not panel then return end
  local a = SharedAppearance()
  panel:SetBackdropColor(0, 0, 0, a.opacity)
  local function resize(fontString, base, delta)
    local path, _, flags = base:GetFont()
    fontString:SetFont(path, a.fontSize + delta, flags or "")
  end
  resize(panel.header, GameFontNormal, 2)
  resize(panel.status, GameFontDisableSmall, 0)
  for _, row in ipairs(itemRows) do
    resize(row.text, GameFontHighlightSmall, 0)
  end
end

local function EnsurePanel()
  if panel then return panel end
  panel = CreateFrame("Frame", "RosterbookMailRunnerFrame", SendMailFrame, "BackdropTemplate")
  panel:SetSize(PANEL_WIDTH, SendMailFrame:GetHeight())
  panel:SetPoint("TOPLEFT", SendMailFrame, "TOPRIGHT", 4, 0)
  panel:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    edgeSize = 12,
    insets = { left = 3, right = 3, top = 3, bottom = 3 },
  })
  panel:SetBackdropColor(0, 0, 0, 0.85)

  local header = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  header:SetPoint("TOPLEFT", 10, -10)
  header:SetText("RosterBook Mail")
  panel.header = header

  local settingsCog = CreateFrame("Button", nil, panel)
  settingsCog:SetSize(16, 16)
  settingsCog:SetPoint("TOPRIGHT", -8, -8)
  settingsCog:SetNormalTexture("Interface/Buttons/UI-OptionsButton")
  settingsCog:SetHighlightTexture("Interface/Buttons/UI-Common-MouseHilight", "ADD")
  settingsCog:SetScript("OnClick", Guarded(function() OpenMainSettings() end))
  panel.settingsCog = settingsCog

  local status = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  status:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, -4)
  status:SetPoint("RIGHT", settingsCog, "LEFT", -6, 0)
  status:SetJustifyH("LEFT")
  status:SetWordWrap(true)
  panel.status = status

  local bankAlt = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
  bankAlt:SetSize(80, 22)
  bankAlt:SetText("Bank Alt")
  bankAlt:SetPoint("BOTTOMLEFT", 10, 10)
  bankAlt:SetScript("OnClick", Guarded(FillInfo))
  panel.bankAlt = bankAlt

  local sendAll = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
  sendAll:SetSize(80, 22)
  sendAll:SetText("Send Usual")
  sendAll:SetPoint("LEFT", bankAlt, "RIGHT", 6, 0)
  sendAll:SetScript("OnClick", Guarded(FillAndAttach))
  panel.sendAll = sendAll

  -- Picks a different recipient from every other alt RosterBook knows about;
  -- choosing one fills the name box immediately, same as clicking a row.
  -- Dropdowns carry ~30px of chrome beyond the width you give them, so this
  -- stays modest to fit on the same row as the two buttons.
  local altPicker = CreateFrame("Frame", "RosterbookMailRunnerAltPicker", panel, "UIDropDownMenuTemplate")
  altPicker:SetPoint("LEFT", sendAll, "RIGHT", 6, -2)
  UIDropDownMenu_SetWidth(altPicker, 70)
  do
    local settings = Settings()
    local db = _G.RosterbookDB
    local current = settings.bankAltKey and db and db.characters and db.characters[settings.bankAltKey]
    UIDropDownMenu_SetText(altPicker, current and current.name or "Other alt...")
  end
  UIDropDownMenu_Initialize(altPicker, function(self, level)
    for _, char in ipairs(OtherCharacters()) do
      local info = UIDropDownMenu_CreateInfo()
      -- char.name already includes the surname when RosterBook knows it
      -- (Forever); the realm isn't shown here, or anywhere else — everyone
      -- in this list is this account's own alt, so it's just noise.
      info.text = char.name
      info.notCheckable = true
      info.func = Guarded(function()
        UIDropDownMenu_SetText(altPicker, char.name)
        -- Also makes them the default bank alt for the standalone (no
        -- desktop app) routing, same as picking one in the desktop app's
        -- own Mail settings does for the synced job.
        Settings().bankAltKey = char.guid
        FillRecipient(MailAddressFor(char))
        RefreshPanel()
      end)
      UIDropDownMenu_AddButton(info, level)
    end
  end)
  panel.altPicker = altPicker

  -- Kind row — narrows what gets routed when working this out locally.
  -- Unchecked means unfiltered (every kind routes); ticking one or more
  -- restricts it to just those. Only applies to that standalone case: once
  -- the desktop app has a job for this character, its own kind choice
  -- already decided this.
  -- Two-column grid now that there are 8 kinds — a single row stopped
  -- fitting once BoeGear/TradeGoods/Reagents grew to include Consumables,
  -- Gems, Recipes, Containers and Miscellaneous.
  panel.kindChecks = {}
  local kindSettings = Settings().kinds
  local KIND_COLS = 2
  local KIND_COL_WIDTH = 140
  local KIND_ROW_HEIGHT = 18
  local lastCheck
  for i, kind in ipairs(KIND_FILTERS) do
    local col = (i - 1) % KIND_COLS
    local row = math.floor((i - 1) / KIND_COLS)
    local check = CreateFrame("CheckButton", "RosterbookMailRunnerFilter" .. kind.key, panel, "UICheckButtonTemplate")
    check:SetSize(20, 20)
    check:SetPoint("TOPLEFT", status, "BOTTOMLEFT", -2 + col * KIND_COL_WIDTH, -6 - row * KIND_ROW_HEIGHT)
    check:SetChecked(kindSettings[kind.key] or false)
    check.text = _G[check:GetName() .. "Text"]
    check.text:SetText(kind.label)
    check.text:SetFontObject("GameFontHighlightSmall")
    check:SetScript("OnClick", Guarded(function(self)
      Settings().kinds[kind.key] = self:GetChecked() or nil
      RefreshPanel()
    end))
    panel.kindChecks[kind.key] = check
    lastCheck = check
  end
  panel.kindGridRows = math.ceil(#KIND_FILTERS / KIND_COLS)

  scroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", status, "BOTTOMLEFT", 0, -6 - panel.kindGridRows * KIND_ROW_HEIGHT - 6)
  scroll:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -26, 40)

  scrollChild = CreateFrame("Frame", nil, scroll)
  scrollChild:SetSize(1, 1)
  scroll:SetScrollChild(scrollChild)
  -- A ScrollFrame doesn't stretch its child's width on its own, same gotcha
  -- RosterbookSnipe's AH tab works around the same way.
  scroll:SetScript("OnSizeChanged", function(self, width) scrollChild:SetWidth(width) end)
  scrollChild:SetWidth(math.max(1, scroll:GetWidth()))

  return panel
end

RefreshPanel = function()
  local p = EnsurePanel()
  HookAppearanceSync()
  p:SetHeight(SendMailFrame:GetHeight())
  ApplyAppearance()

  local job, remaining, reason = RemainingItems()
  if not job or #remaining == 0 then
    p.status:SetText(job and "Nothing left to mail." or reason or "Nothing waiting for this character.")
    p.sendAll:SetEnabled(false)
    for _, row in ipairs(itemRows) do row:Hide() end
    scrollChild:SetHeight(1)
    p:Show()
    return
  end

  p.status:SetText(("To %s - %d item%s waiting"):format(job.recipient, #remaining, #remaining == 1 and "" or "s"))
  p.sendAll:SetEnabled(true)

  for i, item in ipairs(remaining) do
    local row = itemRows[i]
    if not row then
      row = CreateRow(scrollChild, i)
      itemRows[i] = row
    else
      row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)
      row:SetPoint("TOPRIGHT", 0, -(i - 1) * ROW_HEIGHT)
    end
    row.itemId = item.itemId
    if item.icon then row.icon:SetTexture(item.icon) end
    row.text:SetText(("%s%s|r x%d"):format(QualityHex(item.quality), item.name, item.count))
    row:Show()
  end
  for i = #remaining + 1, #itemRows do
    itemRows[i]:Hide()
  end
  ApplyAppearance() -- covers any row just created above, sized before this pass's call
  scrollChild:SetHeight(math.max(1, #remaining * ROW_HEIGHT))
  p:Show()
end

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------

local hookedSendMailFrame = false

local function HookSendMailFrameOnce()
  if hookedSendMailFrame or not SendMailFrame then return end
  hookedSendMailFrame = true
  SendMailFrame:HookScript("OnShow", RefreshPanel)
  SendMailFrame:HookScript("OnHide", function() if panel then panel:Hide() end end)
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("MAIL_SHOW")
frame:RegisterEvent("MAIL_CLOSED")
frame:RegisterEvent("MAIL_SEND_SUCCESS")

local function OnEvent(_, event)
  if event == "MAIL_SHOW" then
    HookSendMailFrameOnce()
    if SendMailFrame and SendMailFrame:IsShown() then
      RefreshPanel()
    end
  elseif event == "MAIL_CLOSED" then
    sentCounts = {}
    if panel then panel:Hide() end
  elseif event == "MAIL_SEND_SUCCESS" then
    RefreshPanel()
  end
end

frame:SetScript("OnEvent", function(self, event, ...)
  local ok, err = pcall(OnEvent, self, event, ...)
  if not ok then print("|cffff0000[" .. ADDON .. " ERROR]|r", err) end
end)
