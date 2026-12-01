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

  A mail can only hold 12 attachments at once, so "Send All" fills one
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

-- ---------------------------------------------------------------------------
-- This character's queue, from what the desktop app last computed.
-- ---------------------------------------------------------------------------

local function CurrentJob()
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

-- itemId -> how much of it this session has already queued into a batch,
-- so a sent/queued item isn't re-offered before the next desktop-app sync.
local sentCounts = {}

-- Kind keys (mail::Kind::key()) ticked in the filter row. Empty means no
-- filter is active, so everything shows — same "nothing picked = show all"
-- convention the desktop app's own kind checkboxes use.
local activeKindFilters = {}

local function PassesKindFilter(kind)
  if not next(activeKindFilters) then return true end
  return activeKindFilters[kind] == true
end

local function RemainingItems()
  local job = CurrentJob()
  if not job then return nil, nil end
  local items = {}
  for _, row in ipairs(job.items) do
    local left = row.count - (sentCounts[row.itemId] or 0)
    if left > 0 and PassesKindFilter(row.kind) then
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

local function FindBagSlotsFor(wantedIds)
  local found = {}
  local numBags = _G.NUM_BAG_SLOTS or 4
  for bag = 0, numBags do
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

-- Attaches one bag stack of a single item — what clicking a row does.
local function AttachSingle(itemId)
  RequireAttachApi()
  if not itemId then return end
  local freeSlot = FirstFreeAttachSlot()
  if not freeSlot then
    print("|cffff9900[" .. ADDON .. "]|r All 12 attachment slots are full — send this batch first.")
    return
  end
  local bagSlot = FindBagSlotsFor({ [itemId] = true })[1]
  if not bagSlot then
    print("|cffff9900[" .. ADDON .. "]|r Couldn't find that item in your bags anymore.")
    return
  end
  PickupContainerItemCompat(bagSlot.bag, bagSlot.slot)
  ClickSendMailItemButton(freeSlot)
  ClearCursor()
  sentCounts[itemId] = (sentCounts[itemId] or 0) + bagSlot.count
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
  if not job then return end
  SetEditBoxTextSafely(SendMailNameEditBox, job.recipient)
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
  local myName, myRealm = CharacterName(), RealmName()
  for _, char in pairs(db.characters) do
    if char.name and char.realm and not (char.name == myName and char.realm == myRealm) then
      out[#out + 1] = { name = char.name, realm = char.realm }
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

-- "Send All" — fills recipient/subject too (only if still blank, so it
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
local KIND_FILTERS = {
  { key = "boeGear", label = "BOE" },
  { key = "tradeGoods", label = "Trade" },
  { key = "reagents", label = "Reagent" },
}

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

  local status = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  status:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, -4)
  status:SetPoint("RIGHT", panel, "RIGHT", -10, 0)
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
  sendAll:SetText("Send All")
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
  UIDropDownMenu_SetText(altPicker, "Other alt...")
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
        FillRecipient(MailAddressFor(char))
      end)
      UIDropDownMenu_AddButton(info, level)
    end
  end)
  panel.altPicker = altPicker

  -- Kind filter row — ticking one or more narrows the list (and what "Send
  -- All" attaches) to just those kinds; none ticked shows everything.
  panel.kindChecks = {}
  local prevCheck
  for _, kind in ipairs(KIND_FILTERS) do
    local check = CreateFrame("CheckButton", "RosterbookMailRunnerFilter" .. kind.key, panel, "UICheckButtonTemplate")
    check:SetSize(20, 20)
    if prevCheck then
      check:SetPoint("LEFT", prevCheck, "RIGHT", 56, 0)
    else
      check:SetPoint("TOPLEFT", status, "BOTTOMLEFT", -2, -6)
    end
    check.text = _G[check:GetName() .. "Text"]
    check.text:SetText(kind.label)
    check.text:SetFontObject("GameFontHighlightSmall")
    check:SetScript("OnClick", Guarded(function(self)
      activeKindFilters[kind.key] = self:GetChecked() or nil
      RefreshPanel()
    end))
    panel.kindChecks[kind.key] = check
    prevCheck = check
  end

  scroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", status, "BOTTOMLEFT", 0, -26)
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
  p:SetHeight(SendMailFrame:GetHeight())

  local job, remaining = RemainingItems()
  if not job or #remaining == 0 then
    p.status:SetText(job and "Nothing left to mail." or "Nothing waiting for this character.")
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
