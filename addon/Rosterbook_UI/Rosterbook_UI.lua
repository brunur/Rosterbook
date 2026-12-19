--[[
  RosterBook — in-game panel

  An optional window over the data the RosterBook add-on records. It's
  load-on-demand: nothing here runs, or uses memory, until you open it with
  /rb, the minimap button or the add-on compartment.

  It only ever reads RosterbookDB (through the RosterBook API), with one
  exception: "Forget character" removes a character the player chose.
  Its own settings (window position, sort, last tab) live in RosterbookUIDB.

  Free and open source (MIT), like the add-on it belongs to.
]]

local API = Rosterbook
if not API then return end

local Panel = {}
API.Panel = Panel

-- Other add-ons (RosterbookMailRunner) share this panel's opacity/fontSize
-- settings rather than keeping their own copy; this is how they hear about
-- a change made here while their own window is already open, instead of
-- only picking it up the next time they happen to refresh.
local appearanceListeners = {}
function Panel.OnAppearanceChanged(fn) appearanceListeners[#appearanceListeners + 1] = fn end
local function notifyAppearanceChanged()
  for _, fn in ipairs(appearanceListeners) do pcall(fn) end
end

-- Shared media (fonts/borders) other add-ons register, e.g. ElvUI, Ellesmere
-- UI or a standalone LibSharedMedia-3.0 media pack. Optional: nil if nothing
-- in the load order provides it, and every call below falls back cleanly.
local LSM = LibStub and LibStub:GetLibrary("LibSharedMedia-3.0", true)

-- The EllesmereUI skin table, set once build() registers with it. Nil until
-- then (or always, if EUI isn't installed or skinning is turned off), and
-- every call site below checks it, falling back to our own flat look.
local EUI_Skin

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
local cfg

-- Text size the game uses for small text (varies by client and locale).
local BASE_FONT_SIZE = math.floor(select(2, GameFontHighlightSmall:GetFont()) + 0.5)

-- Default and minimum window size. Dragging the resize grip can grow it
-- past WIDTH/HEIGHT, down to MIN_WIDTH/MIN_HEIGHT; the chosen size is saved
-- in cfg.size and restored next time.
-- HEIGHT grew from 480 once the Settings tab's Appearance column picked up
-- a Mail section (bank alt + usual categories) below the existing controls
-- — the view isn't scrollable, so the default has to be tall enough to show
-- all of it without resizing. Grows again as RosterbookMailRunner.KIND_FILTERS
-- grows (it drives the checkbox grid's row count here too), and again for
-- the Theme dropdown above Border/Font/Status bar.
local WIDTH, HEIGHT = 800, 788
local MIN_WIDTH, MIN_HEIGHT = 620, 360
-- The character-list column isn't user-draggable — it's a fixed fraction of
-- the frame's own width, between MIN_LIST_W and whatever leaves the
-- right-hand pane at least MIN_DETAIL_W (recalculated, see
-- recalcDetailMinWidth, since the tab labels it has to fit can change
-- width). Resizing the whole window (the bottom-right grip) is what grows
-- or shrinks both sides, proportionally, same as text size does.
local LIST_RATIO = 0.42
-- MIN_LIST_W has to fit the character list's own 7-column grid (see
-- CHAR_COL_FIXED/CHAR_COL_WEIGHT) legibly — below this, columns got so
-- narrow that headers and values started truncating/overlapping instead
-- of just scaling down with the rest of the window.
local MIN_LIST_W, MIN_DETAIL_W = 380, 260

local DEFAULTS = {
  opacity = 1,           -- background only; text and borders stay solid
  scale = 1.0,
  fontSize = BASE_FONT_SIZE,
  locked = false,
  clamp = true,          -- keep the window on screen
  escape = true,         -- Escape closes the window
  strata = "HIGH",
  thisRealmOnly = false,
  borderStyle = "None",  -- LibSharedMedia border name, or "None" for the flat built-in look
  fontStyle = "Default", -- LibSharedMedia font name, or "Default" for the game's own font
  statusbarStyle = "Default", -- LibSharedMedia statusbar name, or "Default" for the stock Blizzard texture
  useEUISkin = true,     -- match EllesmereUI's look when that add-on is installed
  theme = "Default",     -- colour preset; see THEMES below. "Default" is this window's own flat look
  itemViewMode = "list", -- "list" (icon+name+qty) or "compact" (icon-only) for the gear/bags/bank grids
}

local function loadSettings()
  RosterbookUIDB = RosterbookUIDB or {}
  cfg = RosterbookUIDB
  cfg.sort = cfg.sort or "level"
  cfg.tab = cfg.tab or "overview"
  cfg.size = cfg.size or { WIDTH, HEIGHT }
  -- "settings" is a popover, not a tab; "find" was folded into a standalone
  -- search bar in a later version. "professions" used to be folded into
  -- Overview too, but it's back as its own tab (with recipes).
  if cfg.tab == "settings" or cfg.tab == "find" then cfg.tab = "overview" end
  cfg.settings = cfg.settings or {}
  for k, v in pairs(DEFAULTS) do
    if cfg.settings[k] == nil then cfg.settings[k] = v end
  end
end

-- ---------------------------------------------------------------------------
-- Fonts: the panel's own font objects, so one setting resizes every line.
-- ---------------------------------------------------------------------------
local Fonts = {
  row = CreateFont("RosterbookFontRow"),
  header = CreateFont("RosterbookFontHeader"),
  title = CreateFont("RosterbookFontTitle"),
}
Fonts.row:CopyFontObject(GameFontHighlightSmall)
Fonts.header:CopyFontObject(GameFontNormal)
Fonts.title:CopyFontObject(GameFontNormalLarge)

local PROF_ICON_SIZE, PROF_MAX = 14, 4

-- The character list's 7 columns (class icon, name, Level, profession
-- icons, RXP, Gold, Mail) as a left-to-right grid spanning the full row
-- width, recomputed whenever that width changes (see recalcCharCols,
-- called from both positionColumns and SetRows) so the whole list is used
-- and every row and header lines up. Class and Mail are icon-only, so
-- they get a small fixed width instead of a share of the grid (a
-- proportional share would just balloon into empty space as the window
-- grows); everything else splits the rest by weight, Name getting the most
-- since it holds the longest text.
local CHAR_COL_ORDER = { "class", "name", "lvl", "prof", "rxp", "gold", "mail" }
local CHAR_COL_FIXED = { class = 46, mail = 40 }
local CHAR_COL_WEIGHT = { name = 2.2, lvl = 1, prof = 2.4, rxp = 1.2, gold = 1.2 }
-- Extra left padding opening up a clearer gap after the class icon (before
-- Name) and after Level (before the profession icons/header).
local NAME_LEFT_PAD = 8
local PROF_LEFT_PAD = 60
-- Right-hand slack left out of the grid entirely, so the rightmost column
-- (Mail) stops short of the list's own scrollbar instead of running under it.
local CHAR_GRID_RIGHT_PAD = 20
local CHAR_COL = {} -- CHAR_COL[name] = { left = x, right = x }, x relative to the row's own left edge
local charColWidth -- the row width CHAR_COL was last computed for

local function recalcCharCols(width)
  if charColWidth == width then return end
  charColWidth = width
  local fixedTotal = 0
  for _, w in pairs(CHAR_COL_FIXED) do fixedTotal = fixedTotal + w end
  local flexWidth = width - fixedTotal
  local totalWeight = 0
  for _, w in pairs(CHAR_COL_WEIGHT) do totalWeight = totalWeight + w end
  local x = 0
  for _, name in ipairs(CHAR_COL_ORDER) do
    local w = CHAR_COL_FIXED[name] or (flexWidth * (CHAR_COL_WEIGHT[name] / totalWeight))
    CHAR_COL[name] = { left = x, right = x + w }
    x = x + w
  end
end

-- Fixed right edge for a row's optional action label (e.g. "Sell AH" /
-- "Disenchant" on the Deals tab) — anchoring it here, not to `right`'s own
-- width, keeps the value column flush regardless of label length.
local RIGHT_LABEL_COL_X = -100

-- Per-class whole-icon files, one plain texture each — no texcoord grid
-- math, the same kind of icon (and the same default 0.07-0.93 crop set on
-- row.icon at creation) item rows already use and render fine, to rule that
-- out as a cause if the circle+texcoord version was ever the real problem.
local CLASS_ICON_FILE = {
  WARRIOR = "Interface\\Icons\\ClassIcon_Warrior", MAGE = "Interface\\Icons\\ClassIcon_Mage",
  ROGUE = "Interface\\Icons\\ClassIcon_Rogue", DRUID = "Interface\\Icons\\ClassIcon_Druid",
  HUNTER = "Interface\\Icons\\ClassIcon_Hunter", SHAMAN = "Interface\\Icons\\ClassIcon_Shaman",
  PRIEST = "Interface\\Icons\\ClassIcon_Priest", WARLOCK = "Interface\\Icons\\ClassIcon_Warlock",
  PALADIN = "Interface\\Icons\\ClassIcon_Paladin", DEATHKNIGHT = "Interface\\Icons\\ClassIcon_DeathKnight",
  MONK = "Interface\\Icons\\ClassIcon_Monk", DEMONHUNTER = "Interface\\Icons\\ClassIcon_DemonHunter",
  EVOKER = "Interface\\Icons\\ClassIcon_Evoker",
}

-- Row geometry follows the text size (these are the sizes at 10pt).
local Metrics = {}
local function applyFonts(size, fontPath)
  local function set(font, from, delta)
    local path, _, flags = from:GetFont()
    font:SetFont(fontPath or path, size + delta, flags or "")
  end
  set(Fonts.row, GameFontHighlightSmall, 0)
  set(Fonts.header, GameFontNormal, 2)
  -- A serif display face for the big character-name heading, closer to the
  -- desktop app's branding than the game's default UI font — unless a
  -- shared-media font was picked, which then wins everywhere for consistency.
  Fonts.title:SetFont(fontPath or "Fonts\\MORPHEUS.ttf", size + 10, "")
  local d = size - 10
  Metrics.header, Metrics.text, Metrics.item, Metrics.bar, Metrics.space = 24 + d, 18 + d, 20 + d, 22 + d, 8
  Metrics.icon, Metrics.barHeight, Metrics.barLeft = 16 + d, 14 + d, 150 + d * 8
  -- Single reading line now (icon, name, level, RXP, gold, mail all on one
  -- row) rather than a two-line card, so this only needs to fit the icon.
  Metrics.character = 26 + d
end
applyFonts(BASE_FONT_SIZE)

-- ---------------------------------------------------------------------------
-- Status bars: unlike fonts, there's no single shared object to repoint, so
-- each bar created via `registerStatusBar` is tracked here and re-textured
-- individually whenever the setting changes (see `applySettings`).
-- ---------------------------------------------------------------------------
local StatusBars = {}
local function statusBarTexture()
  return (LSM and cfg.settings.statusbarStyle ~= "Default" and LSM:Fetch("statusbar", cfg.settings.statusbarStyle))
    or "Interface\\TargetingFrame\\UI-StatusBar"
end
local function registerStatusBar(bar)
  StatusBars[#StatusBars + 1] = bar
  bar:SetStatusBarTexture(statusBarTexture())
end

-- ---------------------------------------------------------------------------
-- Formatting helpers
-- ---------------------------------------------------------------------------
local GOLD = "|cffd9a441"
local GREY = "|cff9d9d9d"
local WHITE = "|cffffffff"
local ACCENT_HEX = "|cff9d8cff"
local QUESTION_MARK = "Interface\\Icons\\INV_Misc_QuestionMark"

-- Colour presets, picked in Settings > Appearance > Theme. "Default" is this
-- window's own flat look, matching the desktop app; others recolour it to
-- taste without changing any layout. THEME is reassigned (not mutated) by
-- applySettings() below, so every function here that reads THEME.bg/border/
-- accent at call time picks up the active preset automatically.
-- "Match current UI" isn't a colour preset of its own — picking it instead
-- hands the window over to whichever supported skinning add-on is installed
-- (today: EllesmereUI, via its public RegisterSkin API). With none installed
-- it behaves like "Default".
local THEME_ORDER = { "Default", "Blizzard", "Match current UI" }
local THEMES = {
  Default = {
    bg = { 0.067, 0.078, 0.102 },      -- window background
    border = { 0.16, 0.18, 0.22 },     -- window border / divider
    accent = { 0.62, 0.55, 0.95 },     -- lavender accent (selection, active tab)
  },
  Blizzard = {
    bg = { 0.086, 0.09, 0.11 },        -- dark slate-blue, like a Blizzard dialog's own backdrop
    border = { 0.788, 0.675, 0.416 },  -- tan/gold window trim
    accent = { 1, 0.82, 0 },           -- Blizzard's own gold (NORMAL_FONT_COLOR)
    tabActiveBg = { 0.32, 0.26, 0.14 },   -- darker tan fill for the active tab
    tabActiveText = { 1, 0.9, 0.55 },     -- lighter gold text on that fill
  },
}
-- The game's own base UI font, used by the Blizzard theme in place of this
-- window's usual script-style heading font.
local BLIZZARD_FONT = "Fonts\\FRIZQT__.ttf"
local THEME = THEMES.Default

-- Real Blizzard dialog art (the same backdrop table Blizzard's own
-- BACKDROP_DIALOG_32_32 constant uses) — the fallback for the Blizzard
-- theme's window border on a client old enough that DialogBorderDarkTemplate
-- (a Dragonflight-era addition) doesn't exist, e.g. an older WoW Forever
-- interface version. Plain texture paths, not a template, so they work on
-- any client that has the base Interface\DialogFrame art at all.
local BLIZZARD_DIALOG_BACKDROP = {
  bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
  edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
  tile = true, tileSize = 32, edgeSize = 32,
  insets = { left = 11, right = 12, top = 12, bottom = 11 },
}

local GetItemIconCompat = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
local GetItemInfoCompat = (C_Item and C_Item.GetItemInfo) or GetItemInfo

local function money(copper)
  copper = math.floor(copper or 0)
  if GetCoinTextureString then return GetCoinTextureString(copper) end
  return ("%dg %ds %dc"):format(copper / 10000, (copper / 100) % 100, copper % 100)
end

-- Short money for the narrow character list: gold when there's at least
-- one, else silver, else copper — so a character under 1g doesn't just
-- read "0g" (the full money() breakdown is still shown once selected).
local function commas(n)
  return tostring(math.floor(n or 0)):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
end
local function goldShort(copper)
  copper = math.floor(copper or 0)
  local gold = math.floor(copper / 10000)
  if gold > 0 then return commas(gold) .. "|cffffd700g|r" end
  local silver = math.floor(copper / 100)
  if silver > 0 then return silver .. "|cffc7c7cfs|r" end
  return copper .. "|cffeda55fc|r"
end

local function duration(seconds)
  seconds = math.floor(seconds or 0)
  local d, h, m = math.floor(seconds / 86400), math.floor(seconds / 3600) % 24, math.floor(seconds / 60) % 60
  if d > 0 then return ("%dd %dh"):format(d, h) end
  if h > 0 then return ("%dh %dm"):format(h, m) end
  return ("%dm"):format(m)
end

local function ago(t)
  if not t then return "never" end
  local s = time() - t
  if s < 120 then return "just now" end
  if s < 3600 then return ("%d min ago"):format(s / 60) end
  if s < 86400 then return ("%d h ago"):format(s / 3600) end
  return ("%d days ago"):format(s / 86400)
end

local function classColor(token)
  local c = token and RAID_CLASS_COLORS and RAID_CLASS_COLORS[token]
  if not c then return 1, 1, 1, "ffffffff" end
  local hex = c.colorStr or ("ff%02x%02x%02x"):format(c.r * 255, c.g * 255, c.b * 255)
  return c.r, c.g, c.b, hex
end

local function qualityColor(q)
  local c = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
  if c then return c.r, c.g, c.b end
  return 1, 1, 1
end

local function itemIcon(item)
  if item.icon then return item.icon end
  return (item.id and GetItemIconCompat and GetItemIconCompat(item.id)) or QUESTION_MARK
end

local SLOT_KEYS = {
  "HEADSLOT", "NECKSLOT", "SHOULDERSLOT", "SHIRTSLOT", "CHESTSLOT", "WAISTSLOT", "LEGSSLOT", "FEETSLOT",
  "WRISTSLOT", "HANDSSLOT", "FINGER0SLOT", "FINGER1SLOT", "TRINKET0SLOT", "TRINKET1SLOT", "BACKSLOT",
  "MAINHANDSLOT", "SECONDARYHANDSLOT", "RANGEDSLOT", "TABARDSLOT",
}
local SLOT_FALLBACK = {
  "Head", "Neck", "Shoulder", "Shirt", "Chest", "Waist", "Legs", "Feet", "Wrist", "Hands", "Finger", "Finger",
  "Trinket", "Trinket", "Back", "Main Hand", "Off Hand", "Ranged", "Tabard",
}
local function slotName(slot) return _G[SLOT_KEYS[slot] or ""] or SLOT_FALLBACK[slot] or ("Slot " .. slot) end

local function lastPlayed(c)
  if c.guid == API.GetCurrentGUID() then return time() end
  return c.lastLogout or c.lastUpdate or 0
end

-- Rested XP accrues while logged out too (8 h in an inn = 5 % of a level,
-- a quarter of that rate elsewhere), capped at 150 % of a level. The saved
-- value is only as fresh as a character's last logout, so this estimates
-- what it's grown to by now — the roster list keeps climbing for every
-- alt, not just whichever one you're actually playing.
local REST_TICK = 28800
local function restNow(c)
  local max = c.xpMax or 0
  if c.maxLevel or c.xpDisabled or max <= 0 then return 0 end
  local cap = max * 1.5
  local since = math.max(0, time() - lastPlayed(c))
  local earned = since / REST_TICK * (max / 20)
  if not c.resting then earned = earned / 4 end
  return math.min(cap, (c.restXP or 0) + earned)
end

local function hasRestBonus(c) return restNow(c) > 0 end

local function hasMail(c) return c.mail and (c.mail.count or 0) > 0 end

-- Standard Blizzard trade icons, keyed by the profession name GetProfessionInfo
-- returns (locale-dependent like everything else scanned, but these are the
-- game's own English skill-line names, which is what's actually saved).
local PROFESSION_ICON = {
  Alchemy = "Interface\\Icons\\Trade_Alchemy", Blacksmithing = "Interface\\Icons\\Trade_BlackSmithing",
  Enchanting = "Interface\\Icons\\Trade_Engraving", Engineering = "Interface\\Icons\\Trade_Engineering",
  Herbalism = "Interface\\Icons\\Trade_Herbalism", Inscription = "Interface\\Icons\\INV_Inscription_Tradeskill01",
  Jewelcrafting = "Interface\\Icons\\INV_Misc_Gem_01", Leatherworking = "Interface\\Icons\\Trade_LeatherWorking",
  Mining = "Interface\\Icons\\Trade_Mining", Skinning = "Interface\\Icons\\INV_Misc_Pelt_Wolf_01",
  Tailoring = "Interface\\Icons\\Trade_Tailoring",
  -- Secondary.
  Cooking = "Interface\\Icons\\INV_Misc_Food_15", Fishing = "Interface\\Icons\\Trade_Fishing",
  ["First Aid"] = "Interface\\Icons\\Spell_Holy_SealOfSacrifice",
  Archaeology = "Interface\\Icons\\INV_Misc_Archaeology_75",
}

-- Up to PROF_MAX profession icons, primary professions first (there are at
-- most two) then secondary, in the order they're stored — short by however
-- many the character hasn't picked up (or this build doesn't have an icon
-- for) of PROF_MAX.
local function profIcons(c)
  local primary, secondary = {}, {}
  for _, p in ipairs(c.professions or {}) do
    local tex = PROFESSION_ICON[p.name]
    if tex then
      local bucket = p.kind == "primary" and primary or secondary
      bucket[#bucket + 1] = tex
    end
  end
  local icons = {}
  for _, tex in ipairs(primary) do icons[#icons + 1] = tex end
  for _, tex in ipairs(secondary) do icons[#icons + 1] = tex end
  return icons
end

-- Rested XP as a percentage of the XP needed for the next level (what the
-- in-game rested bar itself measures against) — "—" when there's no rest
-- bonus (including a max-level or XP-disabled character).
local function restPctText(c)
  local now = restNow(c)
  if now <= 0 then return "—" end
  return math.floor(now / c.xpMax * 100 + 0.5) .. "%"
end

-- Used/total bag slots across every carried bag (for the Bags tab label).
local function bagUsedTotal(c)
  local used, total = 0, 0
  for _, bag in ipairs(c.bags or {}) do
    total = total + (bag.size or 0)
    used = used + (bag.size or 0) - (bag.free or 0)
  end
  return used, total
end

-- ---------------------------------------------------------------------------
-- Characters
-- ---------------------------------------------------------------------------
local SORTS = {
  { key = "level", label = "Level", value = function(c) return (c.level or 0) * 1e6 + (c.xp or 0) end, desc = true },
  { key = "name", label = "Name", value = function(c) return (c.name or ""):lower() end },
  { key = "gold", label = "Gold", value = function(c) return c.money or 0 end, desc = true },
  { key = "ilvl", label = "Item level", value = function(c) return c.itemLevel or 0 end, desc = true },
  { key = "played", label = "Last played", value = lastPlayed, desc = true },
}
local function sortSpec()
  for i, s in ipairs(SORTS) do if s.key == cfg.sort then return s, i end end
  return SORTS[1], 1
end

local function characters()
  local list = {}
  local db = API.GetDB()
  local realm = cfg.settings.thisRealmOnly and GetRealmName()
  for guid, c in pairs(db and db.characters or {}) do
    if c.name and (not realm or c.realm == realm or guid == API.GetCurrentGUID()) then
      c.guid = c.guid or guid
      list[#list + 1] = c
    end
  end
  local s = sortSpec()
  table.sort(list, function(a, b)
    local va, vb = s.value(a), s.value(b)
    if va == vb then return (a.name or "") < (b.name or "") end
    if s.desc then return va > vb end
    return va < vb
  end)
  return list
end

-- ---------------------------------------------------------------------------
-- Widgets
-- ---------------------------------------------------------------------------
-- Second return is whether `template` actually applied — a template unknown
-- on this client (an older WoW Forever interface version, say) doesn't
-- error here, it just falls back to a bare untemplated frame, and a caller
-- that assumes the fallback IS the template would show a blank/transparent
-- frame instead of recognizing the template never took.
local function tryCreate(kind, name, parent, template)
  if template then
    local ok, f = pcall(CreateFrame, kind, name, parent, template)
    if ok and f then return f, true end
  end
  return CreateFrame(kind, name, parent), false
end

local function setBackdrop(f, alpha)
  if not f.SetBackdrop then return end
  f:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8",
    edgeSize = 1,
  })
  f:SetBackdropColor(THEME.bg[1], THEME.bg[2], THEME.bg[3], alpha or 0.96)
  f:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
end

-- A read-only, single-line text field the player can click into and
-- Ctrl+C — the standard add-on idiom for "here's a link", since there's no
-- clipboard API and chat can't reliably hold an arbitrary URL as a link.
local function urlBox(parent, text)
  local b = tryCreate("EditBox", nil, parent, "InputBoxTemplate")
  b:SetHeight(26)
  b:SetAutoFocus(false)
  b:SetText(text)
  b:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
  b:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  b:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  -- Typing would just corrupt the one thing this box exists to show.
  b:SetScript("OnChar", function(self) self:SetText(text); self:HighlightText() end)
  if EUI_Skin then EUI_Skin.EditBox(b, { padInput = true }) end
  return b
end

-- Every button() below, so refitButtons() (called from applySettings, see
-- autoFontDelta) can widen any of them whose label no longer fits once the
-- shared row font grows — the button frame's own width doesn't follow its
-- font size automatically the way the label's FontString does.
local AUTO_FIT_BUTTONS = {}
local function refitButtons()
  for _, b in ipairs(AUTO_FIT_BUTTONS) do
    b:SetWidth(math.max(b._minWidth, math.ceil(b.fs:GetStringWidth()) + 16))
  end
end

-- A flat, borderless-background button — built by hand instead of from
-- UIPanelButtonTemplate, so a global button-reskinning add-on (common ones
-- recolour every Blizzard-template button, e.g. red) has no stock texture of
-- ours to recolour.
local function button(parent, text, width, onClick)
  local b = tryCreate("Button", nil, parent, "BackdropTemplate")
  b._minWidth = width
  b:SetSize(width, 22)
  if b.SetBackdrop then
    b:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
    b:SetBackdropColor(1, 1, 1, 0.04)
    b:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
  end
  b.fs = b:CreateFontString(nil, "OVERLAY")
  b.fs:SetFontObject(Fonts.row)
  b.fs:SetPoint("CENTER")
  b.hl = b:CreateTexture(nil, "HIGHLIGHT")
  b.hl:SetAllPoints()
  b.hl:SetColorTexture(1, 1, 1, 0.08)
  b.SetText = function(self, t) self._text = t or ""; self.fs:SetText(self._text) end
  b:SetText(text)
  b:SetScript("OnClick", onClick)
  if EUI_Skin then EUI_Skin.Button(b) end
  table.insert(AUTO_FIT_BUTTONS, b)
  return b
end

-- A scrolling list of simple rows. Each refresh hands it an array of row specs:
--   { kind = "header"|"text"|"item"|"bar"|"space", text, right, icon,
--     r, g, b, indent, itemId, bar = { value, min, max, r, g, b, label },
--     onClick, tooltip }
local function rowList(parent, rowWidth)
  local scroll = tryCreate("ScrollFrame", nil, parent, "UIPanelScrollFrameTemplate")
  local child = CreateFrame("Frame", nil, scroll)
  child:SetSize(rowWidth, 1)
  scroll:SetScrollChild(child)
  scroll:EnableMouseWheel(true)
  scroll:SetScript("OnMouseWheel", function(self, delta)
    local max = math.max(0, child:GetHeight() - self:GetHeight())
    self:SetVerticalScroll(math.min(max, math.max(0, self:GetVerticalScroll() - delta * 40)))
  end)

  local rows = {}

  -- Scrolling a long list past a stationary cursor fires OnEnter once per
  -- row that slides under it — on a fast scroll (e.g. the Deals tab with a
  -- hundred-plus rows) that's many GameTooltip:SetItemByID calls per second,
  -- each one a real hit for an item the client hasn't cached yet. Debounced
  -- so only a genuine pause-to-read triggers a tooltip build, not every row
  -- that happened to pass under the mouse.
  local tooltipTimer
  local function cancelTooltipTimer()
    if tooltipTimer then tooltipTimer:Cancel(); tooltipTimer = nil end
  end
  local function showTooltipFor(row, spec)
    if spec.itemId then
      GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
      if GameTooltip.SetItemByID then GameTooltip:SetItemByID(spec.itemId)
      else GameTooltip:SetHyperlink("item:" .. spec.itemId) end
      GameTooltip:Show()
    elseif spec.tooltip then
      GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
      for i, line in ipairs(spec.tooltip) do
        if i == 1 then GameTooltip:AddLine(line) else GameTooltip:AddLine(line, 0.85, 0.85, 0.85, true) end
      end
      GameTooltip:Show()
    end
  end
  local function rowOnEnter(row)
    cancelTooltipTimer()
    local spec = row.spec
    if not spec or not (spec.itemId or spec.tooltip) then return end
    tooltipTimer = C_Timer.NewTimer(0.1, function()
      tooltipTimer = nil
      if row:IsMouseOver() then showTooltipFor(row, spec) end
    end)
  end
  local function rowOnLeave()
    cancelTooltipTimer()
    GameTooltip:Hide()
  end

  local function rowOnClick(row)
    local spec = row.spec
    if not spec then return end
    if spec.itemId and IsModifiedClick and IsModifiedClick() then
      local link = GetItemInfoCompat and select(2, GetItemInfoCompat(spec.itemId))
      if link and HandleModifiedItemClick then HandleModifiedItemClick(link) end
      return
    end
    if spec.onClick then spec.onClick() end
  end

  local function makeRow()
    local row = CreateFrame("Button", nil, child)
    row:SetWidth(rowWidth)
    row:RegisterForClicks("AnyUp")
    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(16, 16)
    row.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    row.text = row:CreateFontString(nil, "OVERLAY")
    row.text:SetFontObject(Fonts.row)
    row.text:SetJustifyH("LEFT")
    row.text:SetWordWrap(false)
    row.right = row:CreateFontString(nil, "OVERLAY")
    row.right:SetFontObject(Fonts.row)
    row.right:SetJustifyH("RIGHT")
    row.right:SetPoint("RIGHT", -4, 0)

    -- A second right-aligned field anchored off `right`'s own left edge, for
    -- rows like the Deals tab's "Sell AH"/"Disenchant" label — its right
    -- edge, not `right`'s, stays in a straight column regardless of each
    -- row's value width.
    row.rightLabel = row:CreateFontString(nil, "OVERLAY")
    row.rightLabel:SetFontObject(Fonts.row)
    row.rightLabel:SetJustifyH("RIGHT")

    row.subtitle = row:CreateFontString(nil, "OVERLAY")
    row.subtitle:SetFontObject(Fonts.row)
    row.subtitle:SetJustifyH("LEFT")
    row.subtitle:SetWordWrap(false)
    row.rightBottom = row:CreateFontString(nil, "OVERLAY")
    row.rightBottom:SetFontObject(Fonts.row)
    row.rightBottom:SetJustifyH("RIGHT")
    row.rxp = row:CreateFontString(nil, "OVERLAY")
    row.rxp:SetFontObject(Fonts.row)
    row.rxp:SetJustifyH("RIGHT")

    row.profIcons = {}
    for i = 1, PROF_MAX do
      local t = row:CreateTexture(nil, "ARTWORK")
      t:SetSize(PROF_ICON_SIZE, PROF_ICON_SIZE)
      t:SetTexCoord(0.08, 0.92, 0.08, 0.92)
      t:Hide()
      row.profIcons[i] = t
    end

    row.restIcon = row:CreateTexture(nil, "OVERLAY")
    row.restIcon:SetSize(14, 14)
    row.restIcon:SetTexture("Interface\\Icons\\Spell_Nature_Sleep")
    row.restIcon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    row.restIcon:Hide()
    row.mailIcon = row:CreateTexture(nil, "OVERLAY")
    row.mailIcon:SetSize(14, 14)
    row.mailIcon:SetTexture("Interface\\Icons\\INV_Letter_15")
    row.mailIcon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    row.mailIcon:Hide()

    row.bar = CreateFrame("StatusBar", nil, row)
    registerStatusBar(row.bar)
    row.bar:SetHeight(14)
    row.bar.bg = row.bar:CreateTexture(nil, "BACKGROUND")
    row.bar.bg:SetAllPoints()
    row.bar.bg:SetColorTexture(0, 0, 0, 0.5)
    row.bar.label = row.bar:CreateFontString(nil, "OVERLAY")
    row.bar.label:SetFontObject(Fonts.row)
    row.bar.label:SetPoint("CENTER")

    row.sel = row:CreateTexture(nil, "BACKGROUND")
    row.sel:SetAllPoints()
    row.sel:SetColorTexture(THEME.accent[1], THEME.accent[2], THEME.accent[3], 0.12)

    -- Coloured left strip (class colour on the character list).
    row.accent = row:CreateTexture(nil, "ARTWORK")
    row.accent:SetWidth(3)
    row.accent:SetPoint("TOPLEFT", 0, 0)
    row.accent:SetPoint("BOTTOMLEFT", 0, 0)
    row.accent:Hide()

    row.hl = row:CreateTexture(nil, "HIGHLIGHT")
    row.hl:SetAllPoints()
    row.hl:SetColorTexture(1, 1, 1, 0.06)

    row:SetScript("OnEnter", rowOnEnter)
    row:SetScript("OnLeave", rowOnLeave)
    row:SetScript("OnClick", rowOnClick)
    return row
  end

  local api = {}
  function api.SetRows(specs, keepScroll)
    local y = 0
    for i, spec in ipairs(specs) do
      local row = rows[i] or makeRow()
      rows[i] = row
      row.spec = spec
      local kind = spec.kind or "text"
      local h = Metrics[kind] or Metrics.text
      local indent = (spec.indent or 0) * 14 + 4 + (spec.barColor and 6 or 0)
      row:SetHeight(h)
      row:ClearAllPoints()
      row:SetPoint("TOPLEFT", 0, -y)
      y = y + h

      row.text:SetFontObject(kind == "header" and Fonts.header or Fonts.row)
      row.icon:SetSize(Metrics.icon, Metrics.icon)
      row.bar:SetHeight(Metrics.barHeight)
      row.text:ClearAllPoints()
      row.icon:ClearAllPoints()
      row.subtitle:ClearAllPoints()
      row.rightBottom:ClearAllPoints()
      row.rxp:ClearAllPoints()

      if kind == "character" then
        -- A 7-column grid spanning the row's full width, left to right:
        -- class icon, name, level, profession icons, RXP, gold, mail. All
        -- columns are shared with the header labels via CHAR_COL/
        -- recalcCharCols so everything lines up and the full list width
        -- is used, regardless of any one column's text width.
        recalcCharCols(rowWidth)
        local iconSize = Metrics.character - 2
        row.icon:SetSize(iconSize, iconSize)
        row.icon:SetPoint("LEFT", indent + CHAR_COL.class.left, 0)
        local tex = spec.classToken and CLASS_ICON_FILE[spec.classToken]
        if tex then
          row.icon:SetTexture(tex)
          row.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
          row.icon:Show()
        else
          row.icon:Hide()
        end
        row.text:SetPoint("LEFT", indent + CHAR_COL.name.left + NAME_LEFT_PAD, 0)
        row.text:SetPoint("RIGHT", row, "LEFT", CHAR_COL.name.right - 6, 0)
        row.subtitle:Hide()
        row.right:ClearAllPoints()
        row.right:SetPoint("RIGHT", row, "LEFT", CHAR_COL.lvl.right - 6, 0)
        row.rightBottom:ClearAllPoints()
        row.rightBottom:SetPoint("RIGHT", row, "LEFT", CHAR_COL.gold.right - 6, 0)
        row.rightBottom:SetText(spec.rightBottom or "")
        row.rightBottom:Show()
        row.rxp:SetPoint("RIGHT", row, "LEFT", CHAR_COL.rxp.right - 6, 0)
        row.rxp:SetText(spec.rxp or "")
        row.rxp:SetTextColor(0.55, 0.75, 1)
        row.rxp:Show()
        row.rightLabel:Hide()
        row.mailIcon:ClearAllPoints()
        row.mailIcon:SetPoint("CENTER", row, "LEFT", (CHAR_COL.mail.left + CHAR_COL.mail.right) / 2, 0)
        if spec.mail then row.mailIcon:Show() else row.mailIcon:Hide() end
        for i = 1, PROF_MAX do
          local t, tex2 = row.profIcons[i], spec.profIcons and spec.profIcons[i]
          t:ClearAllPoints()
          if tex2 then
            t:SetPoint("LEFT", row, "LEFT", CHAR_COL.prof.left + PROF_LEFT_PAD + (i - 1) * (PROF_ICON_SIZE + 2), 0)
            t:SetTexture(tex2)
            t:Show()
          else
            t:Hide()
          end
        end
      else
        row.subtitle:Hide()
        row.rightBottom:Hide()
        row.rxp:Hide()
        for i = 1, PROF_MAX do row.profIcons[i]:Hide() end
        if spec.icon then
          row.icon:SetTexture(spec.icon)
          if spec.iconCoords then row.icon:SetTexCoord(unpack(spec.iconCoords))
          else row.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93) end
          row.icon:SetPoint("LEFT", indent, 0)
          row.icon:Show()
          row.text:SetPoint("LEFT", row.icon, "RIGHT", 5, 0)
        else
          row.icon:Hide()
          row.text:SetPoint("LEFT", indent, 0)
        end
        row.right:ClearAllPoints()
        row.right:SetPoint("RIGHT", -4, 0)
        row.rightLabel:ClearAllPoints()
        if spec.rightLabel then
          row.rightLabel:SetPoint("RIGHT", RIGHT_LABEL_COL_X, 0)
          row.rightLabel:SetText(spec.rightLabel)
          row.rightLabel:SetTextColor(0.6, 0.64, 0.72)
          row.rightLabel:Show()
        else
          row.rightLabel:Hide()
        end
      end
      row.text:SetText(spec.text or "")
      row.text:SetTextColor(spec.r or 1, spec.g or 1, spec.b or 1)
      row.right:SetText(spec.right or "")

      local badgeAnchor = row.right
      local function placeBadge(tex, show)
        if not show then tex:Hide(); return end
        tex:ClearAllPoints()
        tex:SetPoint("RIGHT", badgeAnchor, "LEFT", -4, 0)
        tex:Show()
        badgeAnchor = tex
      end
      -- Character rows already anchored row.mailIcon to its own fixed
      -- column above; everywhere else it still chains off row.right.
      if kind ~= "character" then placeBadge(row.mailIcon, spec.mail) end
      if kind ~= "character" then placeBadge(row.restIcon, spec.rested) else row.restIcon:Hide() end

      if kind == "bar" and spec.bar then
        local b = spec.bar
        local lo, hi = b.min or 0, b.max or 1
        if hi <= lo then hi = lo + 1 end
        row.bar:ClearAllPoints()
        row.bar:SetPoint("LEFT", Metrics.barLeft, 0)
        row.bar:SetPoint("RIGHT", -4, 0)
        row.bar:SetMinMaxValues(lo, hi)
        row.bar:SetValue(math.min(hi, math.max(lo, b.value or lo)))
        row.bar:SetStatusBarColor(b.r or 0.3, b.g or 0.5, b.b or 0.9)
        row.bar.label:SetText(b.label or "")
        row.bar:Show()
        row.right:Hide()
        row.text:SetPoint("RIGHT", row, "LEFT", Metrics.barLeft - 4, 0)
      else
        row.bar:Hide()
        row.right:Show()
        if kind ~= "character" then
          row.text:SetPoint("RIGHT", spec.rightLabel and row.rightLabel or row.right, "LEFT", -8, 0)
        end
      end
      if spec.selected then
        row.sel:SetColorTexture(THEME.accent[1], THEME.accent[2], THEME.accent[3], 0.12)
        row.sel:Show()
      else
        row.sel:Hide()
      end
      if spec.barColor then
        row.accent:SetColorTexture(spec.barColor[1], spec.barColor[2], spec.barColor[3], 0.9)
        row.accent:Show()
      else
        row.accent:Hide()
      end

      local interactive = spec.itemId or spec.onClick or spec.tooltip
      if interactive then row.hl:Show() else row.hl:Hide() end
      row:Show()
    end
    for i = #specs + 1, #rows do rows[i]:Hide(); rows[i].spec = nil end
    child:SetHeight(math.max(1, y))
    if not keepScroll then scroll:SetVerticalScroll(0) end
  end

  function api.SetWidth(w)
    rowWidth = w
    child:SetWidth(w)
    for _, row in ipairs(rows) do row:SetWidth(w) end
  end

  api.scroll = scroll
  return api
end

-- A flat bordered "stat card", the overview tab's label-over-value tile.
local function makeTile(parent)
  local t = tryCreate("Frame", nil, parent, "BackdropTemplate")
  if t.SetBackdrop then
    t:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
    t:SetBackdropColor(1, 1, 1, 0.03)
    t:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
  end
  t.label = t:CreateFontString(nil, "OVERLAY")
  t.label:SetFontObject(GameFontDisableSmall)
  t.label:SetPoint("TOPLEFT", 10, -8)
  t.label:SetPoint("RIGHT", -10, 0)
  t.label:SetJustifyH("LEFT")
  t.value = t:CreateFontString(nil, "OVERLAY")
  t.value:SetFontObject(Fonts.row)
  t.value:SetPoint("TOPLEFT", t.label, "BOTTOMLEFT", 0, -4)
  t.value:SetPoint("RIGHT", -10, 0)
  t.value:SetJustifyH("LEFT")
  t.value:SetWordWrap(false)
  return t
end

-- A wrapping grid of stat tiles ({label, value} specs), 4 per row.
local function tileGrid(parent)
  local holder = CreateFrame("Frame", nil, parent)
  local tiles = {}
  local api = {}
  function api.SetTiles(items, width)
    -- Reflows column count by width (same technique as itemGrid), instead
    -- of a fixed 4 that gets cramped in a narrow window or leaves wasted
    -- space in a wide one.
    local gap, minW, th = 8, 150, 46
    local cols = math.max(1, math.floor((width + gap) / (minW + gap)))
    local tw = math.floor((width - gap * (cols - 1)) / cols)
    for i, it in ipairs(items) do
      local tile = tiles[i] or makeTile(holder)
      tiles[i] = tile
      tile:SetSize(tw, th)
      local col, row = (i - 1) % cols, math.floor((i - 1) / cols)
      tile:ClearAllPoints()
      tile:SetPoint("TOPLEFT", col * (tw + gap), -row * (th + gap))
      tile.label:SetText(it.label)
      tile.value:SetText(it.value)
      tile:Show()
    end
    for i = #items + 1, #tiles do tiles[i]:Hide() end
    local rowCount = math.max(1, math.ceil(#items / cols))
    holder:SetSize(width, rowCount * th + (rowCount - 1) * gap)
  end
  api.frame = holder
  return api
end

-- An item card: icon + name + quantity, quality-coloured border. Used by the
-- gear/bags/bank grids. `spec` is an itemRow()-shaped table (icon, text,
-- right, r/g/b, itemId).
local function makeItemTile(parent)
  local t = tryCreate("Button", nil, parent, "BackdropTemplate")
  t:RegisterForClicks("AnyUp")
  if t.SetBackdrop then
    t:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
    if cfg.settings.theme == "Blizzard" then
      t:SetBackdropColor(THEME.bg[1], THEME.bg[2], THEME.bg[3], 0.6)
    else
      t:SetBackdropColor(1, 1, 1, 0.03)
    end
    t:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
  end
  t.icon = t:CreateTexture(nil, "ARTWORK")
  t.icon:SetSize(34, 34)
  t.icon:SetPoint("LEFT", 5, 0)
  t.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  t.qty = t:CreateFontString(nil, "OVERLAY")
  t.qty:SetFontObject(Fonts.row)
  t.qty:SetTextColor(1, 1, 1)
  t.qty:SetPoint("BOTTOMRIGHT", t.icon, "BOTTOMRIGHT", 1, -1)
  t.name = t:CreateFontString(nil, "OVERLAY")
  t.name:SetFontObject(Fonts.row)
  t.name:SetPoint("TOPLEFT", t.icon, "TOPRIGHT", 8, -2)
  t.name:SetPoint("RIGHT", -6, 0)
  t.name:SetJustifyH("LEFT")
  t.name:SetWordWrap(false)
  t.hl = t:CreateTexture(nil, "HIGHLIGHT")
  t.hl:SetAllPoints()
  t.hl:SetColorTexture(1, 1, 1, 0.06)
  t:SetScript("OnEnter", function(self)
    local spec = self.spec
    if not spec or not spec.itemId then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if GameTooltip.SetItemByID then GameTooltip:SetItemByID(spec.itemId) else GameTooltip:SetHyperlink("item:" .. spec.itemId) end
    GameTooltip:Show()
  end)
  t:SetScript("OnLeave", function() GameTooltip:Hide() end)
  t:SetScript("OnClick", function(self)
    local spec = self.spec
    if not spec or not spec.itemId or not (IsModifiedClick and IsModifiedClick()) then return end
    local link = GetItemInfoCompat and select(2, GetItemInfoCompat(spec.itemId))
    if link and HandleModifiedItemClick then HandleModifiedItemClick(link) end
  end)
  return t
end

-- A wrapping grid of item cards, column count fit to width. In "compact"
-- mode (cfg.settings.itemViewMode) tiles shrink to icon-only squares, like
-- the in-game bag/bank grid; "list" keeps the icon+name+qty card.
local function itemGrid(parent)
  local holder = CreateFrame("Frame", nil, parent)
  local tiles = {}
  local api = {}
  function api.SetItems(items, width)
    local compact = cfg.settings.itemViewMode == "compact"
    local gap, minW, th = 8, 140, 40
    if compact then gap, minW = 4, 36 end
    local cols = math.max(1, math.floor((width + gap) / (minW + gap)))
    local tw = math.floor((width - gap * (cols - 1)) / cols)
    if compact then tw = math.min(tw, 50); th = tw end
    for i, it in ipairs(items) do
      local tile = tiles[i] or makeItemTile(holder)
      tiles[i] = tile
      tile.spec = it
      tile:SetSize(tw, th)
      local col, row = (i - 1) % cols, math.floor((i - 1) / cols)
      tile:ClearAllPoints()
      tile:SetPoint("TOPLEFT", col * (tw + gap), -row * (th + gap))
      tile.icon:ClearAllPoints()
      if compact then
        tile.icon:SetSize(tw - 4, tw - 4)
        tile.icon:SetPoint("CENTER", 0, 0)
      else
        tile.icon:SetSize(34, 34)
        tile.icon:SetPoint("LEFT", 5, 0)
      end
      tile.icon:SetTexture(it.icon)
      local r, g, b = it.r or 1, it.g or 1, it.b or 1
      -- A common/no-quality item's border is plain white by default; under
      -- the Blizzard theme that clashes, so it borrows the theme's own tan
      -- instead. An actual rarity colour (green, blue, purple, ...) is never
      -- exactly white, so it always wins over this and is left alone.
      local br, bgr, bb = r, g, b
      if cfg.settings.theme == "Blizzard" and r == 1 and g == 1 and b == 1 then
        br, bgr, bb = THEME.border[1], THEME.border[2], THEME.border[3]
      end
      if tile.SetBackdropBorderColor then tile:SetBackdropBorderColor(br, bgr, bb, 1) end
      tile.name:SetShown(not compact)
      tile.name:SetText(it.text or "")
      tile.name:SetTextColor(r, g, b)
      tile.qty:ClearAllPoints()
      if compact then
        tile.qty:SetPoint("BOTTOMRIGHT", tile.icon, "BOTTOMRIGHT", -1, 1)
      else
        tile.qty:SetPoint("BOTTOMRIGHT", tile.icon, "BOTTOMRIGHT", 1, -1)
      end
      tile.qty:SetText(it.right or "")
      tile:Show()
    end
    for i = #items + 1, #tiles do tiles[i]:Hide() end
    local rows = math.max(1, math.ceil(#items / cols))
    holder:SetSize(width, rows * th + (rows - 1) * gap)
    return holder:GetHeight()
  end
  api.frame = holder
  return api
end

-- The list/compact view toggle shown above the detail pane's XP bar: two
-- small square buttons, drawn (not game icons) — three bars for the list
-- card, a 2x2 grid for the icon-only compact grid — the active one tinted
-- with the theme accent colour.
local function makeViewToggle(parent)
  local holder = CreateFrame("Frame", nil, parent)

  local function makeBtn(drawIcon, tooltipText)
    local b = tryCreate("Button", nil, holder, "BackdropTemplate")
    b:SetSize(18, 18)
    if b.SetBackdrop then
      b:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
      b:SetBackdropColor(1, 1, 1, 0.03)
      b:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
    end
    b.hl = b:CreateTexture(nil, "HIGHLIGHT")
    b.hl:SetAllPoints()
    b.hl:SetColorTexture(1, 1, 1, 0.08)
    b:SetScript("OnEnter", function(self)
      GameTooltip:SetOwner(self, "ANCHOR_TOP")
      GameTooltip:SetText(tooltipText)
      GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    drawIcon(b)
    return b
  end

  holder.list = makeBtn(function(b)
    b.bars = {}
    for i = 1, 3 do
      local t = b:CreateTexture(nil, "ARTWORK")
      t:SetHeight(2)
      t:SetPoint("LEFT", 4, 0)
      t:SetPoint("RIGHT", -4, 0)
      t:SetPoint("TOP", 0, -3 - (i - 1) * 5)
      b.bars[i] = t
    end
  end, "List view")
  holder.list:SetPoint("LEFT", 0, 0)

  holder.compact = makeBtn(function(b)
    b.squares = {}
    for i = 1, 4 do
      local t = b:CreateTexture(nil, "ARTWORK")
      t:SetSize(6, 6)
      local col, row = (i - 1) % 2, math.floor((i - 1) / 2)
      t:SetPoint("TOPLEFT", 4 + col * 8, -3 - row * 8)
      b.squares[i] = t
    end
  end, "Compact view")
  holder.compact:SetPoint("LEFT", holder.list, "RIGHT", 4, 0)

  holder.list:SetScript("OnClick", function() cfg.settings.itemViewMode = "list"; Panel.Refresh() end)
  holder.compact:SetScript("OnClick", function() cfg.settings.itemViewMode = "compact"; Panel.Refresh() end)

  function holder.Paint()
    local mode = cfg.settings.itemViewMode
    for key, b in pairs({ list = holder.list, compact = holder.compact }) do
      local active = mode == key
      local tint = active and THEME.accent or THEME.border
      for _, t in ipairs(b.bars or b.squares) do t:SetColorTexture(tint[1], tint[2], tint[3], 1) end
      if b.SetBackdropBorderColor then
        if active then b:SetBackdropBorderColor(THEME.accent[1], THEME.accent[2], THEME.accent[3], 1)
        else b:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1) end
      end
    end
  end

  holder:SetSize(18 * 2 + 4, 18)
  return holder
end

-- The Gear tab's own layout: a fixed two-column paperdoll (left: Head, Neck,
-- Shoulder, Back, Chest, Shirt, Tabard, Wrist; right: Hands, Waist, Legs,
-- Feet, the two Finger slots, the two Trinket slots) with the two weapon
-- slots and Ranged centred in a row underneath — the same slot order and
-- grouping as Blizzard's own character pane — instead of the free-flowing
-- wrap grid bags/bank use (see itemGrid/sectionList). Every slot always
-- shows its label, filled or not, so gear's shape reads at a glance.
local GEAR_LEFT = { 1, 2, 3, 15, 5, 4, 19, 9 }     -- Head, Neck, Shoulder, Back, Chest, Shirt, Tabard, Wrist
local GEAR_RIGHT = { 10, 6, 7, 8, 11, 12, 13, 14 } -- Hands, Waist, Legs, Feet, Finger x2, Trinket x2
local GEAR_BOTTOM = { 16, 17, 18 }                 -- Main Hand, Off Hand, Ranged

local function makeGearSlotRow(parent)
  local row = CreateFrame("Frame", nil, parent)
  row.label = row:CreateFontString(nil, "OVERLAY")
  row.label:SetFontObject(Fonts.row)
  row.label:SetJustifyH("LEFT")
  row.label:SetTextColor(0.6, 0.64, 0.72)
  row.label:SetWidth(64)
  row.label:SetWordWrap(false)
  row.label:SetPoint("LEFT", 0, 0)
  row.tile = makeItemTile(parent)
  row.tile:SetParent(row)
  row.tile:SetPoint("LEFT", row.label, "RIGHT", 4, 0)
  return row
end

local function gearPaperdoll(parent)
  local holder = CreateFrame("Frame", nil, parent)
  holder.itemLevel = holder:CreateFontString(nil, "OVERLAY")
  holder.itemLevel:SetFontObject(Fonts.row)
  holder.itemLevel:SetJustifyH("CENTER")
  holder.itemLevel:SetTextColor(1, 0.82, 0)
  local rows = { left = {}, right = {}, bottom = {} }
  local api = {}

  local function layColumn(list, slots, colX, width, compact)
    local tw = compact and 32 or math.max(90, width - 68)
    local th = compact and 32 or 36
    local step = th + 6
    for i, slot in ipairs(slots) do
      local row = list[i] or makeGearSlotRow(holder)
      list[i] = row
      row:SetSize(width, step - 6)
      row:ClearAllPoints()
      row:SetPoint("TOPLEFT", colX, -(i - 1) * step)
      row.label:SetText(slotName(slot))
      local tile = row.tile
      tile:SetSize(tw, th)
      tile.icon:ClearAllPoints()
      if compact then
        tile.icon:SetSize(tw - 4, tw - 4)
        tile.icon:SetPoint("CENTER", 0, 0)
      else
        tile.icon:SetSize(30, 30)
        tile.icon:SetPoint("LEFT", 4, 0)
      end
      tile.name:SetShown(not compact)
      row:Show()
      row.__slot = slot
    end
    return #slots * step - 6
  end

  function api.SetGear(c, width)
    local compact = cfg.settings.itemViewMode == "compact"
    local colGap = 24
    local colWidth = math.floor((width - colGap) / 2)
    local leftH = layColumn(rows.left, GEAR_LEFT, 0, colWidth, compact)
    local rightH = layColumn(rows.right, GEAR_RIGHT, colWidth + colGap, colWidth, compact)
    local colsH = math.max(leftH, rightH)

    -- The three weapon slots, centred as one group under both columns.
    local bw = compact and 32 or math.min(170, colWidth)
    local bGap = 10
    local bottomY = -(colsH + 20)
    local totalW = #GEAR_BOTTOM * bw + (#GEAR_BOTTOM - 1) * bGap
    local startX = math.floor((width - totalW) / 2)
    for i, slot in ipairs(GEAR_BOTTOM) do
      local row = rows.bottom[i] or makeGearSlotRow(holder)
      rows.bottom[i] = row
      row.label:Hide() -- weapon row reads fine from the icon/name alone, centred
      row:SetSize(bw, 36)
      row:ClearAllPoints()
      row:SetPoint("TOPLEFT", startX + (i - 1) * (bw + bGap), bottomY)
      local tile = row.tile
      tile:ClearAllPoints()
      tile:SetPoint("LEFT", 0, 0)
      tile:SetSize(bw, 36)
      tile.icon:ClearAllPoints()
      if compact then
        tile.icon:SetSize(bw - 4, bw - 4)
        tile.icon:SetPoint("CENTER", 0, 0)
      else
        tile.icon:SetSize(30, 30)
        tile.icon:SetPoint("LEFT", 4, 0)
      end
      tile.name:SetShown(not compact)
      row:Show()
      row.__slot = slot
    end

    local bySlot = {}
    for _, it in ipairs(c.equipment or {}) do bySlot[it.slot] = it end
    for _, list in pairs(rows) do
      for _, row in ipairs(list) do
        local it = bySlot[row.__slot]
        local tile = row.tile
        if it then
          tile.spec = { itemId = it.id, icon = itemIcon(it) }
          tile.icon:SetTexture(itemIcon(it))
          local r, g, b = qualityColor(it.quality)
          if tile.SetBackdropBorderColor then tile:SetBackdropBorderColor(r, g, b, 1) end
          tile.name:SetText(it.name or ("Item " .. tostring(it.id)))
          tile.name:SetTextColor(r, g, b)
        else
          tile.spec = nil
          tile.icon:SetTexture(nil)
          if tile.SetBackdropBorderColor then tile:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1) end
          tile.name:SetText(GREY .. "Empty|r")
        end
      end
    end

    holder.itemLevel:SetText(c.itemLevel and ("item level %.1f"):format(c.itemLevel) or "")
    holder.itemLevel:ClearAllPoints()
    holder.itemLevel:SetPoint("TOP", 0, bottomY - 36 - 10)
    holder.itemLevel:SetPoint("LEFT", 0, 0)
    holder.itemLevel:SetPoint("RIGHT", 0, 0)

    holder:SetSize(width, colsH + 20 + 36 + 26)
    return holder:GetHeight()
  end

  api.frame = holder
  return api
end

-- A scrolling stack of sections ({title, right, items, empty}), each an item
-- grid under its own header — the gear/bags/bank tabs.
local function sectionList(parent, width)
  local scroll = tryCreate("ScrollFrame", nil, parent, "UIPanelScrollFrameTemplate")
  local child = CreateFrame("Frame", nil, scroll)
  child:SetSize(width, 1)
  scroll:SetScrollChild(child)
  scroll:EnableMouseWheel(true)
  scroll:SetScript("OnMouseWheel", function(self, delta)
    local max = math.max(0, child:GetHeight() - self:GetHeight())
    self:SetVerticalScroll(math.min(max, math.max(0, self:GetVerticalScroll() - delta * 40)))
  end)

  local blocks = {}
  local function makeBlock()
    local b = {}
    b.header = child:CreateFontString(nil, "OVERLAY")
    b.header:SetFontObject(Fonts.header)
    b.header:SetJustifyH("LEFT")
    b.header:SetTextColor(1, 0.82, 0)
    b.right = child:CreateFontString(nil, "OVERLAY")
    b.right:SetFontObject(Fonts.row)
    b.right:SetJustifyH("RIGHT")
    b.right:SetTextColor(0.6, 0.64, 0.72)
    b.empty = child:CreateFontString(nil, "OVERLAY")
    b.empty:SetFontObject(Fonts.row)
    b.empty:SetJustifyH("LEFT")
    b.grid = itemGrid(child)
    return b
  end

  local api = {}
  function api.SetSections(sections, keepScroll)
    local y = 0
    for i, sec in ipairs(sections) do
      local b = blocks[i] or makeBlock()
      blocks[i] = b
      b.header:ClearAllPoints()
      b.header:SetPoint("TOPLEFT", 4, -y)
      b.header:SetText(sec.title or "")
      b.right:ClearAllPoints()
      b.right:SetPoint("TOPRIGHT", -4, -y)
      b.right:SetText(sec.right or "")
      b.header:Show()
      b.right:Show()
      y = y + Metrics.header

      if sec.items and #sec.items > 0 then
        b.empty:Hide()
        b.grid.frame:ClearAllPoints()
        b.grid.frame:SetPoint("TOPLEFT", 4, -y)
        local h = b.grid.SetItems(sec.items, width - 8)
        b.grid.frame:Show()
        y = y + h + 16
      else
        b.grid.frame:Hide()
        b.empty:ClearAllPoints()
        b.empty:SetPoint("TOPLEFT", 8, -y)
        b.empty:SetText(GREY .. (sec.empty or "empty") .. "|r")
        b.empty:Show()
        y = y + Metrics.text + 10
      end
    end
    for i = #sections + 1, #blocks do
      blocks[i].header:Hide(); blocks[i].right:Hide(); blocks[i].empty:Hide(); blocks[i].grid.frame:Hide()
    end
    child:SetHeight(math.max(1, y))
    if not keepScroll then scroll:SetVerticalScroll(0) end
  end

  function api.SetWidth(w)
    width = w
    child:SetWidth(w)
  end

  api.scroll = scroll
  return api
end

-- ---------------------------------------------------------------------------
-- Tabs: each returns row specs for the selected character
-- ---------------------------------------------------------------------------
local Tabs = {}

local function header(text, right) return { kind = "header", text = text, right = right, r = 1, g = 0.82, b = 0 } end
local function line(label, value, tooltip)
  return { kind = "text", text = GREY .. label .. "|r", right = value, tooltip = tooltip }
end
local function bar(label, value, lo, hi, text, r, g, b, tooltip)
  return { kind = "bar", text = label, bar = { value = value, min = lo, max = hi, label = text, r = r, g = g, b = b }, tooltip = tooltip }
end
local function itemRow(item, right, indent, rightLabel)
  local r, g, b = qualityColor(item.quality)
  return { kind = "item", icon = itemIcon(item), text = item.name or ("Item " .. tostring(item.id)),
           right = right, rightLabel = rightLabel, r = r, g = g, b = b, itemId = item.id, indent = indent }
end

-- Stat-card grid shown above the overview tab's row list.
local function overviewTiles(c)
  local used, total = 0, 0
  for _, bag in ipairs(c.bags or {}) do total = total + (bag.size or 0); used = used + (bag.size or 0) - (bag.free or 0) end
  local bagText = GREY .. "—|r"
  if total > 0 then
    local free = total - used
    local col = free == 0 and "|cffff4040" or free < 6 and "|cffffa040" or WHITE
    bagText = ("%s%d|r free of %d"):format(col, free, total)
  end
  local mailText = GREY .. "—|r"
  if c.mail then
    mailText = c.mail.count == 0 and (GREY .. "None|r") or (WHITE .. c.mail.count .. " item" .. (c.mail.count == 1 and "" or "s") .. "|r")
  end
  return {
    { label = "Location", value = c.zone and (c.zone .. ((c.subZone and c.subZone ~= "") and (", " .. c.subZone) or "")) or GREY .. "Unknown|r" },
    { label = "Hearthstone", value = c.bindLocation or GREY .. "—|r" },
    { label = "Time played", value = c.played and duration(c.played) or GREY .. "—|r" },
    { label = "Item level", value = c.itemLevel and ("%.1f"):format(c.itemLevel) or GREY .. "—|r" },
    { label = "Gold", value = money(c.money) },
    { label = "Bag space", value = bagText },
    { label = "Bank", value = c.bankScanned and ("saved " .. ago(c.bankScanned)) or (GREY .. "not recorded|r") },
    { label = "Mail", value = mailText },
  }
end

-- The name/level/XP header is drawn once above the tabs (see progressBar in
-- build()); the overview tab itself starts with the mailbox row.
Tabs.overview = function(c)
  local rows = {}
  local isMe = c.guid == API.GetCurrentGUID()
  if c.mail and c.mail.soonestExpiry and c.mail.count > 0 then
    local left = c.mail.soonestExpiry - time()
    local col = left < 3 * 86400 and "|cffff4040" or GREY
    local text = left > 0 and ("first expires in " .. duration(left)) or "expired"
    rows[#rows + 1] = line("Mailbox", col .. text .. "|r",
      { "Mailbox", "As of the last time this character opened the mailbox (" .. ago(c.mail.scanned) .. ")." })
  end

  if not isMe then
    rows[#rows + 1] = { kind = "space" }
    rows[#rows + 1] = { kind = "text", text = GREY .. "Forget this character…|r",
      tooltip = { "Forget this character", "Removes it from RosterBook, e.g. after deleting or transferring it. Logging in on it records it again." },
      onClick = function() StaticPopup_Show("ROSTERBOOK_FORGET", c.name, nil, c.guid) end }
  end
  return rows
end

-- Tree: profession → (click) its recipes → (click a recipe) its reagents.
-- Expand state is per character + per profession/recipe, and not saved —
-- it's view state, not a setting, and resets to all-collapsed next time the
-- panel opens.
local openProfessions, openRecipes = {}, {}
Tabs.professions = function(c)
  local rows = {}
  local groups = { { "primary", "Professions" }, { "secondary", "Secondary skills" } }
  for _, g in ipairs(groups) do
    local first = true
    for _, p in ipairs(c.professions or {}) do
      if p.kind == g[1] then
        if first then rows[#rows + 1] = header(g[2]); first = false else rows[#rows + 1] = { kind = "space" } end
        local profKey = c.guid .. "|" .. p.name
        local profOpen = openProfessions[profKey]
        rows[#rows + 1] = bar((profOpen and "v  " or ">  ") .. p.name, p.rank or 0, 0, p.max or 1,
          ("%d / %d"):format(p.rank or 0, p.max or 0), 0.2, 0.55, 0.9, p.expansion and { p.name, p.expansion } or nil)
        rows[#rows].onClick = function() openProfessions[profKey] = not profOpen; Panel.Refresh(true) end

        if profOpen then
          local recipes = {}
          for _, r in ipairs(c.recipes or {}) do if r.profession == p.name then recipes[#recipes + 1] = r end end
          table.sort(recipes, function(a, b) return (a.name or "") < (b.name or "") end)
          if #recipes > 0 then
            for _, r in ipairs(recipes) do
              local recipeKey = c.guid .. "|" .. r.id
              local recipeOpen = openRecipes[recipeKey]
              local n = #(r.reagents or {})
              rows[#rows + 1] = {
                kind = "item", icon = itemIcon({ id = r.output }), itemId = r.output,
                text = (recipeOpen and "v  " or ">  ") .. r.name,
                right = GREY .. n .. " reagent" .. (n == 1 and "" or "s") .. "|r", indent = 1,
                onClick = function() openRecipes[recipeKey] = not recipeOpen; Panel.Refresh(true) end,
              }
              if recipeOpen then
                if n > 0 then
                  for _, rg in ipairs(r.reagents) do
                    rows[#rows + 1] = itemRow({ id = rg.id, name = rg.name or ("Item #" .. rg.id), quality = 1 },
                      WHITE .. rg.count .. "x|r", 2)
                  end
                else
                  rows[#rows + 1] = { kind = "text", text = GREY .. "No reagents.|r", indent = 2 }
                end
              end
            end
          else
            rows[#rows + 1] = { kind = "text", text = GREY .. "Open this profession once to record its recipes.|r", indent = 1 }
          end
        end
      end
    end
  end
  if #rows == 0 then rows[1] = line("No professions learned yet.", "") end
  return rows
end

-- Gear now has its own paperdoll layout (see gearPaperdoll), not the flat
-- sectionList grid bags/bank use — Tabs.gear is gone; gearPaperdoll.SetGear
-- reads c.equipment directly.

-- One section per bag, with stacks of the same item added together.
local function bagSections(sections, bags)
  for _, bag in ipairs(bags) do
    local free = bag.free or 0
    local name = bag.name or (bag.id == 0 and (BACKPACK_TOOLTIP or "Backpack")) or "Bag"
    local merged, order = {}, {}
    for _, it in ipairs(bag.items or {}) do
      local key = it.id or it.name
      if merged[key] then merged[key].count = merged[key].count + (it.count or 1)
      else
        merged[key] = { id = it.id, name = it.name, quality = it.quality, icon = it.icon, count = it.count or 1 }
        order[#order + 1] = key
      end
    end
    local items = {}
    for _, key in ipairs(order) do
      local it = merged[key]
      items[#items + 1] = itemRow(it, it.count > 1 and ("x" .. it.count) or nil)
    end
    sections[#sections + 1] = { title = name, right = GREY .. (bag.size - free) .. "/" .. bag.size .. "|r",
                                 items = items, empty = "empty" }
  end
end

Tabs.bags = function(c)
  local bags = c.bags or {}
  if #bags == 0 then return { { title = "Bags", empty = "Nothing recorded yet." } } end
  local sections = {}
  bagSections(sections, bags)
  return sections
end

Tabs.bank = function(c)
  local sections = {}
  if c.bank and #c.bank > 0 then
    bagSections(sections, c.bank)
  else
    sections[1] = { title = "Bank", empty = "Visit a banker on this character to record the bank." }
  end
  local wb = API.GetDB().warband
  if wb and wb.tabs and #wb.tabs > 0 then
    sections[#sections + 1] = { title = "Warband bank", right = wb.money and money(wb.money) or nil, empty = "" }
    bagSections(sections, wb.tabs)
  end
  return sections
end

Tabs.reputation = function(c)
  local rows, group = {}, nil
  for _, rep in ipairs(c.reputations or {}) do
    if rep.group ~= group then
      group = rep.group
      -- A header that has its own reputation (e.g. "Alliance") is shown as
      -- that bar instead of a separate heading.
      if rep.name ~= group then rows[#rows + 1] = header(group or "Other") end
    end
    local label, r, g, b
    if rep.kind == "renown" or rep.kind == "friendship" then
      label, r, g, b = rep.label or "", 0.0, 0.6, 0.85
    else
      label = _G["FACTION_STANDING_LABEL" .. (rep.standing or 4)] or ""
      local col = FACTION_BAR_COLORS and FACTION_BAR_COLORS[rep.standing or 4]
      r, g, b = col and col.r or 0.4, col and col.g or 0.6, col and col.b or 0.2
    end
    local lo, hi, v = rep.min or 0, rep.max or 0, rep.value or 0
    local maxed = rep.kind == "standing" and (rep.standing or 0) >= 8
    local text = (hi > lo and not maxed) and ("%s  %d / %d"):format(label, v - lo, hi - lo) or label
    rows[#rows + 1] = bar(rep.name, v, lo, hi > lo and hi or v + 1, text, r, g, b)
    rows[#rows].indent = rep.name == group and 0 or 1
  end
  if #rows == 0 then rows[1] = line("No reputations recorded.", "") end
  return rows
end

Tabs.currency = function(c)
  local rows = {}
  for _, cur in ipairs(c.currencies or {}) do
    local right = WHITE .. commas(cur.quantity) .. "|r"
    if cur.maxQuantity and cur.maxQuantity > 0 then
      right = right .. GREY .. " / " .. commas(cur.maxQuantity) .. "|r"
    end
    rows[#rows + 1] = itemRow(cur, right)
  end
  if #rows == 0 then rows[1] = line("No currencies recorded.", "") end
  return rows
end

-- Account-wide, not per-character like the other tabs — the desktop app's
-- own ranking already spans every character, and a copy filtered to just
-- whichever one is selected would be a strictly worse view of the same
-- data. `RosterbookOpportunities` is nil until the companion add-on is
-- installed; its SavedVariables table is empty until the desktop app has
-- synced at least once — `Panel.Refresh` shows the "install it" message
-- for that case instead of calling this.
-- Matches `opportunities::SYNC_ROW_LIMIT` in the desktop app — defensive,
-- not load-bearing (the synced SavedVariable is already bounded there), but
-- a hard cap here means this tab's render/scroll cost never depends on
-- trusting that the sync stayed within its own limit.
local OPPORTUNITIES_ROW_LIMIT = 150

Tabs.opportunities = function()
  local rows = {}
  local allRows = RosterbookOpportunities.GetRows()
  for i, r in ipairs(allRows) do
    if i > OPPORTUNITIES_ROW_LIMIT then
      rows[#rows + 1] = line((#allRows - OPPORTUNITIES_ROW_LIMIT) .. " more — re-sync from the desktop app to refresh this list.", "")
      break
    end
    local actionLabel = r.bestAction == "disenchant" and "Disenchant" or (r.bestAction == "vendor" and "Sell Vendor" or "Sell AH")
    local tooltip = { r.itemName, r.character }
    if r.priceTrendPct then
      local pct = math.floor(math.abs(r.priceTrendPct) + 0.5)
      if pct >= 5 then tooltip[#tooltip + 1] = pct .. "% " .. (r.priceTrendPct < 0 and "below" or "above") .. " its recent average" end
    end
    local row = itemRow({ id = r.itemId, name = r.itemName, icon = r.icon, quality = r.quality },
      money(r.bestValue), nil, actionLabel)
    row.tooltip = tooltip
    rows[#rows + 1] = row
  end
  if #rows == 0 then rows[1] = line("Nothing worth selling found yet.", "") end
  return rows
end

-- Cross-character item search: every character's gear, bags and bank, plus
-- the Warband bank, matched by item name.
local function findItems(query)
  local rows = {}
  query = (query or ""):lower():match("^%s*(.-)%s*$")
  if #query < 2 then
    return { { kind = "text", text = GREY .. "Type at least two letters of an item name.|r" } }
  end
  local found, order = {}, {}
  local function add(item, owner, where)
    if not item.name or not item.name:lower():find(query, 1, true) then return end
    local key = item.id or item.name
    local f = found[key]
    if not f then
      f = { item = item, total = 0, owners = {}, ownerOrder = {} }
      found[key] = f
      order[#order + 1] = key
    end
    local o = f.owners[owner.key]
    if not o then
      o = { owner = owner, places = {}, placeOrder = {} }
      f.owners[owner.key] = o
      f.ownerOrder[#f.ownerOrder + 1] = owner.key
    end
    if not o.places[where] then o.placeOrder[#o.placeOrder + 1] = where end
    o.places[where] = (o.places[where] or 0) + (item.count or 1)
    f.total = f.total + (item.count or 1)
  end

  for _, c in ipairs(characters()) do
    local _, _, _, hex = classColor(c.classToken)
    local owner = { key = c.guid, label = "|c" .. hex .. (c.name or "?") .. "|r" }
    for _, it in ipairs(c.equipment or {}) do add(it, owner, "equipped") end
    for _, bag in ipairs(c.bags or {}) do for _, it in ipairs(bag.items or {}) do add(it, owner, "bags") end end
    for _, bag in ipairs(c.bank or {}) do for _, it in ipairs(bag.items or {}) do add(it, owner, "bank") end end
  end
  local wb = API.GetDB().warband
  if wb and wb.tabs then
    local owner = { key = "warband", label = "|cff66ccffWarband bank|r" }
    for _, tab in ipairs(wb.tabs) do for _, it in ipairs(tab.items or {}) do add(it, owner, "bank") end end
  end

  table.sort(order, function(a, b) return (found[a].item.name or "") < (found[b].item.name or "") end)
  for i, key in ipairs(order) do
    if i > 60 then
      rows[#rows + 1] = { kind = "text", text = GREY .. (#order - 60) .. " more — type more of the name to narrow it down.|r" }
      break
    end
    local f = found[key]
    rows[#rows + 1] = itemRow(f.item, WHITE .. f.total .. "|r")
    for _, ok in ipairs(f.ownerOrder) do
      local o = f.owners[ok]
      local parts = {}
      for _, where in ipairs(o.placeOrder) do parts[#parts + 1] = where .. " " .. o.places[where] end
      rows[#rows + 1] = { kind = "text", text = o.owner.label, right = GREY .. table.concat(parts, ", ") .. "|r", indent = 2 }
    end
  end
  if #order == 0 then rows[1] = { kind = "text", text = GREY .. "No items match \"" .. query:gsub("|", "||") .. "\".|r" } end
  return rows
end

local TAB_ORDER = {
  { key = "overview", label = "Overview" },
  { key = "bags", label = "Bags" },
  { key = "bank", label = "Bank" },
  { key = "gear", label = "Gear" },
  { key = "professions", label = "Professions" },
  { key = "reputation", label = "Reputation" },
  { key = "currency", label = "Currency" },
  { key = "opportunities", label = "Deals" },
}

-- ---------------------------------------------------------------------------
-- Window
-- ---------------------------------------------------------------------------
-- Right-pane vertical layout: name/gold, then subtitle/last-seen, then the
-- level/XP bar, then the tab row, then each tab's content — same order as
-- the desktop app.
-- Under the Blizzard theme's native header (portrait + centered title +
-- search bar below it, instead of our own thin title bar) everything in
-- the right-hand pane shifts down by this much extra — see setHeaderExtra,
-- called from applySettings whenever the theme changes.
-- TABS_TOP/CONTENT_TOP sit further down than before, opening a gap below
-- the XP bar for the list/compact view toggle (see makeViewToggle) — the
-- tabs-to-content gap itself is unchanged (both shifted by the same amount).
local BASE_TITLE_TOP, BASE_TABS_TOP, BASE_CONTENT_TOP, BASE_TOTALTEXT_TOP, BASE_SETTINGSVIEW_TOP
  = -44, -150, -184, -40, -110
local TITLE_TOP, TABS_TOP, CONTENT_TOP = BASE_TITLE_TOP, BASE_TABS_TOP, BASE_CONTENT_TOP
local TOTALTEXT_TOP = BASE_TOTALTEXT_TOP
local SETTINGSVIEW_TOP = BASE_SETTINGSVIEW_TOP
local function setHeaderExtra(extra)
  TITLE_TOP = BASE_TITLE_TOP - extra
  TABS_TOP = BASE_TABS_TOP - extra
  CONTENT_TOP = BASE_CONTENT_TOP - extra
  TOTALTEXT_TOP = BASE_TOTALTEXT_TOP - extra
  SETTINGSVIEW_TOP = BASE_SETTINGSVIEW_TOP - extra
end
local frame, charList, detail, detailGrid, detailTitle, detailSub, detailGold, detailLastSeen, progressBar,
      tabButtons, findBox, findHint, sortButton, totalText, overviewGrid
local settingsView, settingsButton
local oppInstallMsg
-- Set by applySettings, read by positionColumns: under the native header
-- the search bar centers on the right-hand (detail) pane instead of
-- sitting beside our own title, and has to stay centered there across
-- resizes too — same reason listW-dependent anchors live in positionColumns.
local searchBarCentered = false
-- Forward-declared: applySettings (defined next) calls this to reflow
-- everything after setHeaderExtra changes the header's height; the real
-- definition further down assigns into this same local instead of
-- shadowing it with its own.
local positionColumns
-- Bundled into one table (one upvalue) rather than five separate locals —
-- build() is already a very large closure, and Lua 5.1 caps a function at
-- 60 upvalues; each extra top-level local referenced inside it counts.
local listCol = {}
local listW = 0
-- Floor for the right-hand pane's width, raised past MIN_DETAIL_W to
-- whatever the tab row currently measures (its labels change width, e.g.
-- the Bags tab's "x/y" suffix, so this is recalculated on every refresh).
local detailMinWidth = MIN_DETAIL_W
-- Forward-declared: Panel.Refresh and reflow (both defined above where
-- these are built) call them, so they have to exist as locals already, not
-- just get one assigned further down — otherwise those calls resolve to a
-- nil global.
local recalcDetailMinWidth, updateListWidth
local selected
local lastTab = "overview"

local function selectedCharacter(list)
  for _, c in ipairs(list) do if c.guid == selected then return c end end
  selected = API.GetCurrentGUID()
  for _, c in ipairs(list) do if c.guid == selected then return c end end
  return list[1]
end

-- Paints one tab button for its current state; shared by every refresh path
-- (both tab loops in Panel.Refresh below) and by repaintTheme(), so a theme
-- switch alone repaints them too. "Default" keeps the plain text + underline
-- look; "Blizzard" draws each tab as a bordered box instead, filled gold
-- with dark text when active. forceUnselected is for the "Find an item"
-- search bar, which visually deselects every tab without changing cfg.tab.
local function paintTabButton(b, forceUnselected)
  local isSelected = not forceUnselected and b.key == cfg.tab
  if cfg.settings.theme == "Blizzard" then
    b.selected:Hide()
    if b.SetBackdrop then
      b:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
      if isSelected then
        b:SetBackdropColor(THEME.tabActiveBg[1], THEME.tabActiveBg[2], THEME.tabActiveBg[3], 0.95)
        b.fs:SetTextColor(THEME.tabActiveText[1], THEME.tabActiveText[2], THEME.tabActiveText[3])
      else
        b:SetBackdropColor(0, 0, 0, 0.3)
        b.fs:SetTextColor(0.7, 0.7, 0.72)
      end
    end
  else
    if b.SetBackdrop then b:SetBackdropColor(0, 0, 0, 0); b:SetBackdropBorderColor(0, 0, 0, 0) end
    if isSelected then b.fs:SetTextColor(1, 1, 1); b.selected:Show() else b.fs:SetTextColor(0.6, 0.64, 0.72); b.selected:Hide() end
  end
end

-- The persistent level/XP header shown above the tabs, for every tab.
local function updateProgressBar(c)
  if c.maxLevel or c.xpDisabled or not c.xpMax or c.xpMax == 0 then
    progressBar.bar:Hide()
    progressBar.left:SetText("Level " .. (c.level or "?") .. (c.xpDisabled and GREY .. "  (XP off)|r" or ""))
    progressBar.right:SetText("")
  else
    progressBar.bar:Show()
    progressBar.bar:SetMinMaxValues(0, c.xpMax)
    progressBar.bar:SetValue(math.min(c.xpMax, math.max(0, c.xp or 0)))
    progressBar.bar:SetStatusBarColor(THEME.accent[1], THEME.accent[2], THEME.accent[3])
    progressBar.left:SetText(("%d / %d XP (%d%%)"):format(c.xp or 0, c.xpMax, (c.xp or 0) * 100 / c.xpMax))
    progressBar.right:SetText((c.restXP or 0) > 0 and (c.restXP .. " rested") or "")
  end
end

function Panel.Refresh(keepScroll)
  if not frame or not frame:IsShown() then return end
  listCol.viewToggle.Paint()
  -- Built lazily here (not in build()) so this new widget never counts
  -- toward build()'s own upvalue list — that closure sits right at Lua's
  -- 60-upvalue ceiling already (see makeViewToggle's own history above).
  listCol.gearView = listCol.gearView or gearPaperdoll(frame)
  listCol.gearView.frame:Hide()
  local list = characters()
  local current = selectedCharacter(list)
  selected = current and current.guid

  -- Character list
  local specs, total = {}, 0
  for _, c in ipairs(list) do
    total = total + (c.money or 0)
    local r, g, b = classColor(c.classToken)
    local isMe = c.guid == API.GetCurrentGUID()
    local tooltip = { c.name, ("Level %s %s %s"):format(c.level or "?", c.race or "", c.class or ""),
                       (c.realm or "") .. (c.faction and (" — " .. c.faction) or ""),
                       isMe and "Playing now" or ("Last played " .. ago(lastPlayed(c))) }
    if hasRestBonus(c) then tooltip[#tooltip + 1] = "+" .. math.floor(restNow(c)) .. " rested XP" end
    if hasMail(c) then
      tooltip[#tooltip + 1] = c.mail.count .. " item" .. (c.mail.count == 1 and "" or "s") .. " in the mailbox"
    end
    specs[#specs + 1] = {
      kind = "character", text = c.name .. (isMe and GREY .. " (you)|r" or ""), r = r, g = g, b = b,
      classToken = c.classToken, profIcons = profIcons(c),
      right = WHITE .. (c.level or "?") .. "|r", rightBottom = goldShort(c.money), rxp = restPctText(c),
      selected = c.guid == selected, barColor = { r, g, b },
      rested = hasRestBonus(c), mail = hasMail(c),
      onClick = function()
        selected = c.guid; cfg.selected = c.guid
        if cfg.tab == "settings" then cfg.tab = lastTab end
        Panel.Refresh()
      end,
      tooltip = tooltip,
    }
  end
  charList.SetRows(specs, true)

  local wb = API.GetDB().warband
  local wbText = (wb and wb.money and wb.money > 0) and ("\n" .. GREY .. "Warband bank|r  " .. money(wb.money)) or ""
  totalText:SetText(("%d character%s  " .. money(total)):format(#list, #list == 1 and "" or "s") .. wbText)
  sortButton:SetText("Sort: " .. sortSpec().label)

  -- Detail pane
  for _, b in pairs(tabButtons) do
    if cfg.tab == "settings" then
      b:Hide()
    else
      b:Show()
      local label = b.label
      if b.key == "bags" and current then
        local used, bagTotal = bagUsedTotal(current)
        -- An inline colour code wins over the FontString's own SetTextColor,
        -- so the active tab's own text colour has to be picked here too —
        -- otherwise this suffix stays grey even when paintTabButton below
        -- recolours the rest of the label.
        local suffixColor = GREY
        if b.key == cfg.tab and cfg.settings.theme == "Blizzard" then
          local c = THEME.tabActiveText
          suffixColor = ("|cff%02x%02x%02x"):format(c[1] * 255, c[2] * 255, c[3] * 255)
        end
        if bagTotal > 0 then label = label .. "  " .. suffixColor .. used .. "/" .. bagTotal .. "|r" end
      end
      b.fs:SetText(label)
      b:SetWidth(math.max(48, b.fs:GetStringWidth() + 16))
      paintTabButton(b)
      if EUI_Skin and EUI_Skin.SetTabSelection then EUI_Skin.SetTabSelection(b, b.key == cfg.tab) end
    end
  end
  recalcDetailMinWidth()
  if cfg.tab == "settings" then
    overviewGrid.frame:Hide()
    detail.scroll:Hide()
    detailGrid.scroll:Hide()
    progressBar:Hide()
    detailGold:SetText("")
    detailLastSeen:SetText("")
    settingsView:Show()
    settingsView.Sync()
    detailTitle:SetText("Settings")
    detailSub:SetText(GREY .. "Saved for every character on this account.|r")
    return
  end
  settingsView:Hide()

  -- The search bar is a standing top-bar field, not a tab: typing in it
  -- overrides whatever tab is open, same as the desktop app.
  local query = findBox:GetText()
  if query ~= "" then
    for _, b in pairs(tabButtons) do paintTabButton(b, true) end
    overviewGrid.frame:Hide()
    detailGrid.scroll:Hide()
    progressBar:Hide()
    detailGold:SetText("")
    detailLastSeen:SetText("")
    detail.scroll:Show()
    detailTitle:SetText("Find an item")
    detailSub:SetText(GREY .. "Across every character's gear, bags and bank" .. (wb and ", and the Warband bank" or "") .. ". Shift-click an item to link it.|r")
    detail.scroll:ClearAllPoints()
    detail.scroll:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
    detail.scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -32, 14)
    detail.SetRows(findItems(query), keepScroll)
    return
  end

  if not current then
    overviewGrid.frame:Hide()
    detailGrid.scroll:Hide()
    progressBar:Hide()
    detailGold:SetText("")
    detailLastSeen:SetText("")
    detail.scroll:Show()
    detail.scroll:ClearAllPoints()
    detail.scroll:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
    detail.scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -32, 14)
    detailTitle:SetText("No characters yet")
    detailSub:SetText("")
    detail.SetRows({ line("Log in on each character once to add it.", "") })
    return
  end

  progressBar:Show()
  updateProgressBar(current)
  detailGold:SetText(money(current.money))
  detailLastSeen:SetText(GREY .. "Last seen " .. (current.guid == API.GetCurrentGUID() and "now" or ago(lastPlayed(current))) .. "|r")

  if cfg.tab == "opportunities" and not (RosterbookOpportunities and RosterbookOpportunities.GetGeneratedAt()) then
    overviewGrid.frame:Hide()
    detailGrid.scroll:Hide()
    detail.scroll:Hide()
    oppInstallMsg:Show()
    local _, _, _, hex = classColor(current.classToken)
    detailTitle:SetText("|c" .. hex .. current.name .. "|r")
    detailSub:SetText(("Level %s %s %s  " .. GREY .. "%s%s|r"):format(current.level or "?", current.race or "", current.class or "",
      current.realm or "", current.faction and (" — " .. current.faction) or ""))
    return
  end
  oppInstallMsg:Hide()

  local GRID_TABS = { bags = true, bank = true }
  if cfg.tab == "gear" then
    overviewGrid.frame:Hide()
    detail.scroll:Hide()
    detailGrid.scroll:Hide()
    listCol.gearView.frame:Show()
    listCol.gearView.frame:ClearAllPoints()
    listCol.gearView.frame:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
    listCol.gearView.SetGear(current, frame:GetWidth() - listW - 60)
  elseif GRID_TABS[cfg.tab] then
    overviewGrid.frame:Hide()
    detail.scroll:Hide()
    detailGrid.scroll:Show()
    detailGrid.scroll:ClearAllPoints()
    detailGrid.scroll:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
    detailGrid.scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -32, 14)
    detailGrid.SetSections(Tabs[cfg.tab](current), keepScroll)
  elseif cfg.tab == "overview" then
    detailGrid.scroll:Hide()
    detail.scroll:Show()
    overviewGrid.SetTiles(overviewTiles(current), frame:GetWidth() - listW - 60)
    overviewGrid.frame:Show()
    detail.scroll:ClearAllPoints()
    detail.scroll:SetPoint("TOPLEFT", overviewGrid.frame, "BOTTOMLEFT", 0, -14)
    detail.scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -32, 14)
    detail.SetRows(Tabs.overview(current), keepScroll)
  else
    detailGrid.scroll:Hide()
    overviewGrid.frame:Hide()
    detail.scroll:Show()
    detail.scroll:ClearAllPoints()
    detail.scroll:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
    detail.scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -32, 14)
    detail.SetRows((Tabs[cfg.tab] or Tabs.overview)(current), keepScroll)
  end

  local _, _, _, hex = classColor(current.classToken)
  detailTitle:SetText("|c" .. hex .. current.name .. "|r")
  detailSub:SetText(("Level %s %s %s  " .. GREY .. "%s%s|r"):format(current.level or "?", current.race or "", current.class or "",
    current.realm or "", current.faction and (" — " .. current.faction) or ""))
end

-- ---------------------------------------------------------------------------
-- Settings view
-- ---------------------------------------------------------------------------
local STRATA = {
  { key = "MEDIUM", label = "Normal" },
  { key = "HIGH", label = "Above most windows" },
  { key = "DIALOG", label = "On top of everything" },
}

-- Names registered with LibSharedMedia for the given media type (e.g. other
-- UI add-ons' border or font packs), alphabetical, with `none` first.
local function mediaList(mtype, none)
  local list = { none }
  if LSM then
    local names = {}
    for name in pairs(LSM:HashTable(mtype)) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do list[#list + 1] = name end
  end
  return list
end

-- A scrollable dropdown: a toggle button plus a floating list popup, for
-- picking one of a (possibly long) list of names, e.g. shared-media borders
-- or fonts. `getList` is called fresh each time the popup opens.
local DROPDOWN_ROW_H = 20
local openDropdown
local function dropdown(parent, width, visibleRows, getList, onSelect)
  local toggle = button(parent, "", width, nil)
  toggle.fs:ClearAllPoints()
  toggle.fs:SetPoint("LEFT", 8, 0)
  toggle.fs:SetPoint("RIGHT", -18, 0)
  toggle.fs:SetJustifyH("LEFT")
  local arrow = toggle:CreateFontString(nil, "OVERLAY")
  arrow:SetFontObject(Fonts.row)
  arrow:SetPoint("RIGHT", -6, 0)
  arrow:SetText(GREY .. "v|r")

  local popup = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
  popup:SetFrameStrata("TOOLTIP")
  popup:SetWidth(width)
  popup:SetHeight(visibleRows * DROPDOWN_ROW_H + 8)
  popup:Hide()
  if popup.SetBackdrop then
    popup:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
    popup:SetBackdropColor(THEME.bg[1], THEME.bg[2], THEME.bg[3], 0.98)
    popup:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
  end
  if EUI_Skin then EUI_Skin.Panel(popup) end

  local catcher = CreateFrame("Button", nil, UIParent)
  catcher:SetAllPoints(UIParent)
  catcher:SetFrameStrata("FULLSCREEN_DIALOG")
  catcher:Hide()
  catcher:SetScript("OnClick", function() popup:Hide() end)
  popup:SetScript("OnHide", function() catcher:Hide(); if openDropdown == popup then openDropdown = nil end end)

  local scroll = tryCreate("ScrollFrame", nil, popup, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 4, -4)
  scroll:SetPoint("BOTTOMRIGHT", -24, 4)
  local child = CreateFrame("Frame", nil, scroll)
  child:SetSize(width - 30, 1)
  scroll:SetScrollChild(child)
  scroll:EnableMouseWheel(true)
  scroll:SetScript("OnMouseWheel", function(self, delta)
    local max = math.max(0, child:GetHeight() - self:GetHeight())
    self:SetVerticalScroll(math.min(max, math.max(0, self:GetVerticalScroll() - delta * (DROPDOWN_ROW_H * 2))))
  end)
  if EUI_Skin and scroll.ScrollBar then EUI_Skin.ScrollBar(scroll.ScrollBar) end

  local optionButtons = {}
  local function rebuild()
    local list = getList()
    for _, b in ipairs(optionButtons) do b:Hide() end
    for i, name in ipairs(list) do
      local b = optionButtons[i]
      if not b then
        b = CreateFrame("Button", nil, child)
        b:SetHeight(DROPDOWN_ROW_H)
        b.hl = b:CreateTexture(nil, "HIGHLIGHT")
        b.hl:SetAllPoints()
        b.hl:SetColorTexture(1, 1, 1, 0.08)
        b.fs = b:CreateFontString(nil, "OVERLAY")
        b.fs:SetFontObject(Fonts.row)
        b.fs:SetPoint("LEFT", 4, 0)
        b.fs:SetPoint("RIGHT", -4, 0)
        b.fs:SetJustifyH("LEFT")
        b.fs:SetWordWrap(false)
        optionButtons[i] = b
      end
      b:SetWidth(child:GetWidth())
      b:SetPoint("TOPLEFT", 0, -(i - 1) * DROPDOWN_ROW_H)
      b.fs:SetText(name)
      b:SetScript("OnClick", function()
        onSelect(name)
        popup:Hide()
      end)
      b:Show()
    end
    child:SetHeight(math.max(1, #list * DROPDOWN_ROW_H))
  end

  toggle:SetScript("OnClick", function()
    if popup:IsShown() then popup:Hide(); return end
    if openDropdown and openDropdown ~= popup then openDropdown:Hide() end
    rebuild()
    popup:ClearAllPoints()
    popup:SetPoint("TOPLEFT", toggle, "BOTTOMLEFT", 0, -2)
    popup:Show()
    catcher:Show()
    openDropdown = popup
  end)

  return toggle
end

-- Repaints the handful of persistent widgets whose colour is normally set
-- once at creation (everything else reads THEME fresh on every Panel.Refresh
-- already). Cheap and small, so it's fine to call on every settings change
-- rather than only when the theme itself changes.
local function repaintTheme()
  if listCol.divider then listCol.divider:SetColorTexture(THEME.border[1], THEME.border[2], THEME.border[3], 1) end
  for _, b in ipairs(tabButtons or {}) do
    b.selected:SetColorTexture(THEME.accent[1], THEME.accent[2], THEME.accent[3], 0.9)
    paintTabButton(b)
  end
end

-- How much to nudge the "Text size" setting up or down based on the
-- window's own current size, so a bigger window shows visibly bigger text
-- and rows (not just more of the same-size content with extra dead space
-- around it), and a smaller one shrinks instead of just clipping. Purely
-- additive on top of the user's own Text size slider; reflow() re-applies
-- settings live while the resize grip is dragged, which re-runs this too.
local function autoFontDelta()
  if not frame then return 0 end
  local scale = ((frame:GetWidth() / WIDTH) + (frame:GetHeight() / HEIGHT)) / 2
  scale = math.max(0.8, math.min(scale, 1.6))
  return math.floor((scale - 1) * 10 + 0.5)
end

local function applySettings()
  local o = cfg.settings
  THEME = THEMES[o.theme] or THEMES.Default
  -- An explicit LibSharedMedia pick always wins; otherwise match EllesmereUI's
  -- own font when it's skinning us, else the Blizzard theme's own base UI
  -- font, else the game's default.
  local fontPath = (LSM and o.fontStyle ~= "Default" and LSM:Fetch("font", o.fontStyle))
    or (EUI_Skin and EUI_Skin.GetFont())
    or (o.theme == "Blizzard" and BLIZZARD_FONT)
    or nil
  applyFonts(o.fontSize + autoFontDelta(), fontPath)
  local barTexture = statusBarTexture()
  for _, bar in ipairs(StatusBars) do bar:SetStatusBarTexture(barTexture) end
  if not frame then return end
  repaintTheme()
  refitButtons()
  -- The Blizzard theme shows the real in-game dialog border/background
  -- instead of our own — an explicit LibSharedMedia border still wins over
  -- it, same as it wins over the flat default border.
  local useNativeBorder = o.theme == "Blizzard" and not EUI_Skin and not (LSM and o.borderStyle ~= "None")
    and listCol.nativeBorder
  if listCol.nativeBorder then
    if useNativeBorder then listCol.nativeBorder:Show() else listCol.nativeBorder:Hide() end
  end
  -- The native frame has its own title/portrait/close button, so ours are
  -- redundant under it — and the search bar moves from beside our title to
  -- centered below the native one, same layout as the real bag window.
  -- Everything below (tabs, grids, settings view, the "N characters" line)
  -- shifts down to make room via setHeaderExtra + positionColumns.
  if listCol.title then
    if useNativeBorder then listCol.title:Hide() else listCol.title:Show() end
  end
  if listCol.close then
    if useNativeBorder then listCol.close:Hide() else listCol.close:Show() end
  end
  -- The settings gear sits left of whichever close button is showing. The
  -- native one is nested deeper (inside the native border's own frames),
  -- so it's drawn above a plain sibling button at the default frame level —
  -- raise the gear above it explicitly or the native close button covers it.
  if settingsButton then
    settingsButton:ClearAllPoints()
    if useNativeBorder and listCol.nativeBorder then
      settingsButton:SetPoint("RIGHT", listCol.nativeBorder.CloseButton, "LEFT", -4, 0)
      settingsButton:SetFrameLevel(listCol.nativeBorder.CloseButton:GetFrameLevel() + 1)
    else
      settingsButton:SetPoint("RIGHT", listCol.close, "LEFT", -2, 0)
    end
  end
  -- Fixed regardless of theme — only the window's style (background,
  -- borders, fonts) should change between themes, never where things sit.
  searchBarCentered = true
  setHeaderExtra(useNativeBorder and 66 or 0)
  positionColumns()
  -- EllesmereUI already painted the window's backdrop/border via S.Shell;
  -- don't fight it with our own flat or LibSharedMedia border.
  if frame.SetBackdrop and not EUI_Skin then
    local borderTex = LSM and o.borderStyle ~= "None" and LSM:Fetch("border", o.borderStyle)
    if borderTex then
      frame:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = borderTex,
        edgeSize = 16, insets = { left = 4, right = 4, top = 4, bottom = 4 },
      })
      frame:SetBackdropBorderColor(1, 1, 1, 1)
    elseif o.theme == "Blizzard" and not useNativeBorder then
      -- Blizzard theme requested but the native border template isn't
      -- available on this client (see nativeBorderOk) — fall back to the
      -- real dialog art instead of our own flat backdrop.
      frame:SetBackdrop(BLIZZARD_DIALOG_BACKDROP)
      frame:SetBackdropBorderColor(1, 1, 1, 1)
    elseif useNativeBorder then
      frame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
      frame:SetBackdropBorderColor(THEME.border[1], THEME.border[2], THEME.border[3], 1)
    else
      -- Default theme's own long-standing flat backdrop — the real dialog
      -- art isn't fully opaque (hence the opacity slider doing nothing
      -- useful at 100%), so Default never uses it, only Blizzard does.
      frame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
      frame:SetBackdropBorderColor(0, 0, 0, 0)
    end
  end
  if frame.SetBackdropColor and not EUI_Skin then
    local hasLSMBorder = LSM and o.borderStyle ~= "None"
    if not hasLSMBorder and o.theme == "Blizzard" and not useNativeBorder then
      -- Real dialog art carries its own colour — tint it white so it shows
      -- unmodified instead of getting double-darkened by THEME.bg.
      frame:SetBackdropColor(1, 1, 1, o.opacity)
    elseif useNativeBorder then
      frame:SetBackdropColor(THEME.bg[1], THEME.bg[2], THEME.bg[3], o.opacity)
    else
      -- Default's own long-standing flat shade; also used for the Blizzard
      -- theme when an explicit LSM border texture is chosen instead of the
      -- native border or the dialog-art fallback.
      local bg = (o.theme == "Blizzard" and hasLSMBorder) and THEME.bg or { 0.05, 0.05, 0.07 }
      frame:SetBackdropColor(bg[1], bg[2], bg[3], o.opacity)
    end
  end
  if useNativeBorder then
    -- DialogBorderDarkTemplate is border art only, no opaque fill behind it,
    -- so our own flat fill stays (at o.opacity) to make the window solid;
    -- only the EDGE is zeroed, to avoid a second ring next to its own trim.
    frame:SetBackdropBorderColor(0, 0, 0, 0)
  end
  frame:SetScale(o.scale)
  frame:SetFrameStrata(o.strata)
  frame:SetClampedToScreen(o.clamp)
  for i = #UISpecialFrames, 1, -1 do
    if UISpecialFrames[i] == "RosterbookPanel" then table.remove(UISpecialFrames, i) end
  end
  if o.escape then tinsert(UISpecialFrames, "RosterbookPanel") end
  notifyAppearanceChanged()
end

local function showTooltip(owner, title, text)
  GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
  GameTooltip:AddLine(title)
  GameTooltip:AddLine(text, 0.85, 0.85, 0.85, true)
  GameTooltip:Show()
end

-- A plain horizontal slider; built by hand so it looks the same on every client.
local function slider(parent, label, tip, lo, hi, step, format, get, set, onRelease)
  local holder = CreateFrame("Frame", nil, parent)
  holder:SetSize(220, 44)
  holder.label = holder:CreateFontString(nil, "OVERLAY")
  holder.label:SetFontObject(GameFontHighlightSmall)
  holder.label:SetPoint("TOPLEFT", 2, 0)

  local s = tryCreate("Slider", nil, holder, "BackdropTemplate")
  s:SetOrientation("HORIZONTAL")
  s:SetSize(210, 16)
  s:SetPoint("TOPLEFT", 0, -16)
  if s.SetBackdrop then
    s:SetBackdrop({
      bgFile = "Interface\\Buttons\\UI-SliderBar-Background",
      edgeFile = "Interface\\Buttons\\UI-SliderBar-Border",
      tile = true, tileSize = 8, edgeSize = 8,
      insets = { left = 3, right = 3, top = 6, bottom = 6 },
    })
  end
  s:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
  s:SetMinMaxValues(lo, hi)
  s:SetValueStep(step)
  if s.SetObeyStepOnDrag then s:SetObeyStepOnDrag(true) end
  s:EnableMouseWheel(true)

  local function round(v) return math.floor(v / step + 0.5) * step end
  local function show(v) holder.label:SetText(label .. ":  " .. WHITE .. format(v) .. "|r") end
  local syncing = false
  s:SetScript("OnValueChanged", function(_, v)
    v = round(v)
    show(v)
    if syncing or v == get() then return end
    set(v)
    if not onRelease then applySettings(); Panel.Refresh(true) end
  end)
  -- Window scale is applied when you let go, so the slider doesn't move
  -- out from under the cursor while you drag it.
  if onRelease then
    s:SetScript("OnMouseUp", function() applySettings(); Panel.Refresh(true) end)
  end
  s:SetScript("OnMouseWheel", function(self, delta)
    self:SetValue(math.min(hi, math.max(lo, round(self:GetValue() + delta * step))))
    if onRelease then applySettings(); Panel.Refresh(true) end
  end)
  s:SetScript("OnEnter", function(self) showTooltip(self, label, tip) end)
  s:SetScript("OnLeave", function() GameTooltip:Hide() end)

  function holder.Sync()
    syncing = true
    s:SetValue(get())
    show(get())
    syncing = false
  end
  holder.slider = s
  return holder
end

local function checkbox(parent, label, tip, get, set)
  local cb = CreateFrame("CheckButton", nil, parent)
  cb:SetSize(24, 24)
  cb:SetNormalTexture("Interface\\Buttons\\UI-CheckBox-Up")
  cb:SetPushedTexture("Interface\\Buttons\\UI-CheckBox-Down")
  cb:SetHighlightTexture("Interface\\Buttons\\UI-CheckBox-Highlight", "ADD")
  cb:SetCheckedTexture("Interface\\Buttons\\UI-CheckBox-Check")
  cb.label = cb:CreateFontString(nil, "OVERLAY")
  cb.label:SetFontObject(GameFontHighlightSmall)
  cb.label:SetPoint("LEFT", cb, "RIGHT", 2, 1)
  cb.label:SetText(label)
  cb:SetScript("OnClick", function(self)
    set(self:GetChecked() and true or false)
    applySettings()
    Panel.Refresh(true)
  end)
  cb:SetScript("OnEnter", function(self) showTooltip(self, label, tip) end)
  cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
  function cb.Sync() cb:SetChecked(get() and true or false) end
  if EUI_Skin then EUI_Skin.Checkbox(cb) end
  return cb
end

local function buildSettingsView()
  local v = CreateFrame("Frame", nil, frame)
  v:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 30, SETTINGSVIEW_TOP)
  v:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -20, 14)
  -- Every control inside is at a fixed offset from the top, with no scroll
  -- frame to shrink into — on a short window (or the taller Blizzard-theme
  -- header) the bottom rows would otherwise draw past the window's own
  -- edge and over whatever sits below it, instead of just disappearing.
  if v.SetClipsChildren then v:SetClipsChildren(true) end
  v:Hide()
  local o = function() return cfg.settings end
  local controls = {}
  local function add(c) controls[#controls + 1] = c; return c end

  local function heading(text, x, y)
    local h = v:CreateFontString(nil, "OVERLAY")
    h:SetFontObject(GameFontNormal)
    h:SetPoint("TOPLEFT", x, y)
    h:SetText(text)
  end

  -- Left column: how the window looks
  heading("Appearance", 0, 0)
  add(slider(v, "Background opacity", "How see-through the window's background is. Text and borders stay solid.",
    0, 1, 0.05, function(x) return ("%d%%"):format(x * 100 + 0.5) end,
    function() return o().opacity end, function(x) o().opacity = x end)):SetPoint("TOPLEFT", 0, -24)
  add(slider(v, "Text size", "Size of the text in the character list and tabs.",
    8, 18, 1, function(x) return x .. (x == BASE_FONT_SIZE and GREY .. "  (game default)|r" or "") end,
    function() return o().fontSize end, function(x) o().fontSize = x end)):SetPoint("TOPLEFT", 0, -72)
  add(slider(v, "Window scale", "Makes the whole window bigger or smaller.",
    0.6, 1.5, 0.05, function(x) return ("%d%%"):format(x * 100 + 0.5) end,
    function() return o().scale end, function(x) o().scale = x end, true)):SetPoint("TOPLEFT", 0, -120)

  local layer = button(v, "", 210, function()
    local idx = 1
    for i, st in ipairs(STRATA) do if st.key == o().strata then idx = i end end
    o().strata = STRATA[idx % #STRATA + 1].key
    applySettings()
    v.Sync()
  end)
  layer:SetPoint("TOPLEFT", 0, -186)
  layer:SetScript("OnEnter", function(self)
    showTooltip(self, "Window layer", "Whether the window sits above or below other windows such as your bags and the map.")
  end)
  layer:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local layerLabel = v:CreateFontString(nil, "OVERLAY")
  layerLabel:SetFontObject(GameFontHighlightSmall)
  layerLabel:SetPoint("BOTTOMLEFT", layer, "TOPLEFT", 2, 3)
  layerLabel:SetText("Window layer")
  add({ Sync = function()
    for _, st in ipairs(STRATA) do if st.key == o().strata then layer:SetText(st.label) end end
  end })

  -- Colour preset: recolours borders/accents/selection to a bundled look.
  -- "Default" is this window's own flat theme; an explicit Border pick below
  -- still overrides a preset's own border art.
  local theme = dropdown(v, 210, 10, function() return THEME_ORDER end, function(name)
    o().theme = name
    -- "Match current UI" hands the window to EllesmereUI's own skin (today's
    -- only supported provider); any other choice paints it ourselves, and
    -- EllesmereUI's skin would otherwise draw over that and hide it.
    o().useEUISkin = (name == "Match current UI")
    applySettings()
    Panel.Refresh(true)
    v.Sync()
  end)
  theme:SetPoint("TOPLEFT", 0, -232)
  theme:SetScript("OnEnter", function(self)
    showTooltip(self, "Theme", "A bundled colour preset for the whole window. \"Blizzard\" matches the game's own default UI look. \"Match current UI\" instead hands the window to a skinning add-on you have installed — today that's EllesmereUI only; KkthnxUI and ElvUI aren't wired in yet, so it falls back to \"Default\" without EllesmereUI. Takes effect after /reload; a few buttons and tiles under \"Blizzard\" only pick up the new colours after /reload too.")
  end)
  theme:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local themeLabel = v:CreateFontString(nil, "OVERLAY")
  themeLabel:SetFontObject(GameFontHighlightSmall)
  themeLabel:SetPoint("BOTTOMLEFT", theme, "TOPLEFT", 2, 3)
  themeLabel:SetText("Theme")
  add({ Sync = function() theme.fs:SetText(o().theme) end })

  -- Border and font come from LibSharedMedia, so any media pack another
  -- add-on (ElvUI, Ellesmere UI, a standalone shared-media library, ...)
  -- registers shows up here too — no per-add-on skin support needed.
  local border = dropdown(v, 210, 10, function() return mediaList("border", "None") end, function(name)
    o().borderStyle = name
    applySettings()
    v.Sync()
  end)
  border:SetPoint("TOPLEFT", 0, -280)
  border:SetScript("OnEnter", function(self)
    showTooltip(self, "Border", "The window's edge texture. Shows anything another add-on has registered with LibSharedMedia, such as an ElvUI or Ellesmere UI skin pack."
      .. (EUI_Skin and " Ignored while \"Match EllesmereUI skin\" is on — that skin draws the border instead." or ""))
  end)
  border:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local borderLabel = v:CreateFontString(nil, "OVERLAY")
  borderLabel:SetFontObject(GameFontHighlightSmall)
  borderLabel:SetPoint("BOTTOMLEFT", border, "TOPLEFT", 2, 3)
  borderLabel:SetText("Border")
  add({ Sync = function() border.fs:SetText(o().borderStyle) end })

  local fontBtn = dropdown(v, 210, 10, function() return mediaList("font", "Default") end, function(name)
    o().fontStyle = name
    applySettings()
    v.Sync()
  end)
  fontBtn:SetPoint("TOPLEFT", 0, -328)
  fontBtn:SetScript("OnEnter", function(self)
    showTooltip(self, "Font", "The typeface used throughout the window, from any add-on's registered font pack.")
  end)
  fontBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local fontLabel = v:CreateFontString(nil, "OVERLAY")
  fontLabel:SetFontObject(GameFontHighlightSmall)
  fontLabel:SetPoint("BOTTOMLEFT", fontBtn, "TOPLEFT", 2, 3)
  fontLabel:SetText("Font")
  add({ Sync = function() fontBtn.fs:SetText(o().fontStyle) end })

  local statusbarBtn = dropdown(v, 210, 10, function() return mediaList("statusbar", "Default") end, function(name)
    o().statusbarStyle = name
    applySettings()
    v.Sync()
  end)
  statusbarBtn:SetPoint("TOPLEFT", 0, -376)
  statusbarBtn:SetScript("OnEnter", function(self)
    showTooltip(self, "Status bar", "The texture used for XP and rest bars. Shows anything another add-on has registered with LibSharedMedia, such as an ElvUI or kkthnxUI statusbar.")
  end)
  statusbarBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)
  local statusbarLabel = v:CreateFontString(nil, "OVERLAY")
  statusbarLabel:SetFontObject(GameFontHighlightSmall)
  statusbarLabel:SetPoint("BOTTOMLEFT", statusbarBtn, "TOPLEFT", 2, 3)
  statusbarLabel:SetText("Status bar")
  add({ Sync = function() statusbarBtn.fs:SetText(o().statusbarStyle) end })

  -- Bank-alt mail defaults — only shown when RosterbookMailRunner is
  -- installed and enabled; it owns RosterbookMailRunnerDB (account-wide, so
  -- these choices apply to every character), this is just a second, more
  -- discoverable editor for the same saved variable the mail panel beside
  -- the mailbox already reads and writes. Kept in sync with mail::Kind via
  -- RosterbookMailRunner.KIND_FILTERS rather than a second hardcoded list.
  if RosterbookMailRunner then
    local mailSettings = RosterbookMailRunner.Settings
    heading("Mail", 0, -400)
    local bankAlt = dropdown(v, 210, 10, function()
      local names = { "None" }
      for _, c in ipairs(RosterbookMailRunner.OtherCharacters()) do names[#names + 1] = c.name end
      return names
    end, function(name)
      if name == "None" then
        mailSettings().bankAltKey = nil
      else
        for _, c in ipairs(RosterbookMailRunner.OtherCharacters()) do
          if c.name == name then mailSettings().bankAltKey = c.guid; break end
        end
      end
      v.Sync()
    end)
    bankAlt:SetPoint("TOPLEFT", 0, -424)
    bankAlt:SetScript("OnEnter", function(self)
      showTooltip(self, "Bank alt", "The character other alts' usual mail categories (below) get sent to, when \"Send Usual\" is clicked in the mail panel beside the mailbox.")
    end)
    bankAlt:SetScript("OnLeave", function() GameTooltip:Hide() end)
    local bankAltLabel = v:CreateFontString(nil, "OVERLAY")
    bankAltLabel:SetFontObject(GameFontHighlightSmall)
    bankAltLabel:SetPoint("BOTTOMLEFT", bankAlt, "TOPLEFT", 2, 3)
    bankAltLabel:SetText("Bank alt")
    add({ Sync = function()
      local guid = mailSettings().bankAltKey
      local db = API.GetDB()
      local c = guid and db and db.characters and db.characters[guid]
      bankAlt.fs:SetText(c and c.name or "None")
    end })

    local catLabel = v:CreateFontString(nil, "OVERLAY")
    catLabel:SetFontObject(GameFontHighlightSmall)
    catLabel:SetPoint("TOPLEFT", 0, -460)
    catLabel:SetText("Usual categories")

    -- Same 2-column grid the mail panel itself uses, and the same
    -- abbreviated labels — one source (RosterbookMailRunner.KIND_FILTERS)
    -- for both, so they can't drift apart.
    local MAIL_COLS, MAIL_COL_WIDTH, MAIL_ROW_H = 2, 115, 22
    for i, kind in ipairs(RosterbookMailRunner.KIND_FILTERS) do
      local col = (i - 1) % MAIL_COLS
      local row = math.floor((i - 1) / MAIL_COLS)
      add(checkbox(v, kind.label, "Mailed to the bank alt by \"Send Usual\" in the mail panel, without ticking it there every time.",
        function() return mailSettings().kinds[kind.key] end, function(val) mailSettings().kinds[kind.key] = val or nil end))
        :SetPoint("TOPLEFT", col * MAIL_COL_WIDTH, -484 - row * MAIL_ROW_H)
    end
  end

  -- Right column: behaviour
  local x = 250
  heading("Behaviour", x, 0)
  local checks = {
    { "Lock window position", "Stops the window being dragged by accident.", "locked" },
    { "Keep window on screen", "Stops the window being dragged partly off the screen.", "clamp" },
    { "Close with Escape", "Pressing Escape closes the window, like the game's own windows.", "escape" },
    { "Only this realm's characters", "Hides characters from other realms in the list and gold total.", "thisRealmOnly" },
  }
  for i, c in ipairs(checks) do
    add(checkbox(v, c[1], c[2], function() return o()[c[3]] end, function(val) o()[c[3]] = val end))
      :SetPoint("TOPLEFT", x, -20 - (i - 1) * 26)
  end
  add(checkbox(v, "Show minimap button", "The minimap button opens this window. /rb and the add-on compartment always work.",
    function() return API.IsMinimapButtonShown() end, function(val) API.SetMinimapButtonShown(val) end))
    :SetPoint("TOPLEFT", x, -20 - #checks * 26)

  local reset = button(v, "Reset position", 110, function()
    frame:ClearAllPoints()
    frame:SetPoint("CENTER")
    cfg.point = nil
  end)
  reset:SetPoint("TOPLEFT", x, -186)
  local defaults = button(v, "Restore defaults", 110, function()
    for k, val in pairs(DEFAULTS) do cfg.settings[k] = val end
    API.SetMinimapButtonShown(true)
    applySettings()
    Panel.Refresh()
  end)
  defaults:SetPoint("LEFT", reset, "RIGHT", 6, 0)

  local hint = v:CreateFontString(nil, "OVERLAY")
  hint:SetFontObject(GameFontDisableSmall)
  hint:SetPoint("BOTTOMLEFT", 0, 6)
  hint:SetPoint("RIGHT", v, "RIGHT", 0, 0)
  hint:SetJustifyH("LEFT")
  hint:SetText("/rb opens this window  ·  /rb scan rescans  ·  /rb status  ·  /rb minimap  ·  click a character to close settings")

  local close = button(v, "Close settings", 110, function()
    cfg.tab = lastTab
    Panel.Refresh()
  end)
  close:SetPoint("TOPRIGHT", v, "TOPRIGHT", 0, 4)

  function v.Sync() for _, c in ipairs(controls) do c.Sync() end end
  return v
end

local function savePosition()
  local point, _, relPoint, x, y = frame:GetPoint(1)
  cfg.point = { point, relPoint, x, y }
end

-- Re-fits both panes (listW is a fixed fraction of the frame's own width,
-- not user-draggable) to the frame's current size, and re-applies fonts
-- for the new size (see autoFontDelta). Called after the frame itself
-- resizes, live while dragging the resize grip.
local reflowPending = false
local function reflow()
  if not frame then return end
  updateListWidth()
  applySettings()
  Panel.Refresh(true)
end

-- Re-anchors everything whose x position depends on listW: the character
-- list itself, its column headers, the divider/split grip, and the first
-- widget in each right-hand-pane row (the rest chain off that one). Called
-- once at build time and again, live, while dragging the split grip.
function positionColumns()
  if not frame then return end
  totalText:ClearAllPoints()
  totalText:SetPoint("TOPLEFT", 18, TOTALTEXT_TOP)
  if findBox then
    findBox:ClearAllPoints()
    if searchBarCentered then
      local detailCenterX = listW + (frame:GetWidth() - listW) / 2
      findBox:SetPoint("TOP", frame, "TOPLEFT", detailCenterX, -78)
    else
      findBox:SetPoint("LEFT", listCol.title, "RIGHT", 18, 0)
    end
  end
  -- Shrunk by CHAR_GRID_RIGHT_PAD so the scrollbar (anchored to the scroll
  -- frame's own right edge) sits inset from the list/detail divider
  -- instead of right against it.
  charList.SetWidth(listW - 24 - CHAR_GRID_RIGHT_PAD)
  charList.scroll:SetWidth(listW - 24 - CHAR_GRID_RIGHT_PAD)
  -- Matches the character row's own icon/name indent math (see "character"
  -- kind in SetRows) so the headers sit directly above their columns.
  recalcCharCols(listW - 24 - CHAR_GRID_RIGHT_PAD)
  listCol.classHeader:ClearAllPoints()
  listCol.classHeader:SetPoint("BOTTOMLEFT", charList.scroll, "TOPLEFT", CHAR_COL.class.left + 4, 4)
  listCol.classHeader:SetWidth(CHAR_COL.class.right - CHAR_COL.class.left - 4)
  listCol.nameHeader:ClearAllPoints()
  listCol.nameHeader:SetPoint("BOTTOMLEFT", charList.scroll, "TOPLEFT", CHAR_COL.name.left + NAME_LEFT_PAD, 4)
  listCol.levelHeader:ClearAllPoints()
  listCol.levelHeader:SetPoint("BOTTOMLEFT", charList.scroll, "TOPLEFT", CHAR_COL.lvl.left, 4)
  listCol.levelHeader:SetWidth(CHAR_COL.lvl.right - CHAR_COL.lvl.left - 6)
  listCol.profHeader:ClearAllPoints()
  listCol.profHeader:SetPoint("BOTTOMLEFT", charList.scroll, "TOPLEFT", CHAR_COL.prof.left + PROF_LEFT_PAD, 4)
  listCol.profHeader:SetWidth(CHAR_COL.prof.right - CHAR_COL.prof.left - PROF_LEFT_PAD - 6)
  listCol.rxpHeader:ClearAllPoints()
  listCol.rxpHeader:SetPoint("BOTTOMLEFT", charList.scroll, "TOPLEFT", CHAR_COL.rxp.left, 4)
  listCol.rxpHeader:SetWidth(CHAR_COL.rxp.right - CHAR_COL.rxp.left - 6)
  listCol.goldHeader:ClearAllPoints()
  listCol.goldHeader:SetPoint("BOTTOMLEFT", charList.scroll, "TOPLEFT", CHAR_COL.gold.left, 4)
  listCol.goldHeader:SetWidth(CHAR_COL.gold.right - CHAR_COL.gold.left - 6)
  listCol.mailHeader:ClearAllPoints()
  listCol.mailHeader:SetPoint("BOTTOMLEFT", charList.scroll, "TOPLEFT", CHAR_COL.mail.left, 4)
  listCol.mailHeader:SetWidth(CHAR_COL.mail.right - CHAR_COL.mail.left - 6)
  listCol.divider:ClearAllPoints()
  listCol.divider:SetPoint("TOPLEFT", listW + 14, -40)
  listCol.divider:SetPoint("BOTTOMLEFT", listW + 14, 12)
  tabButtons[1]:ClearAllPoints()
  tabButtons[1]:SetPoint("TOPLEFT", listW + 26, TABS_TOP)
  detailTitle:ClearAllPoints()
  detailTitle:SetPoint("TOPLEFT", listW + 30, TITLE_TOP)
  overviewGrid.frame:ClearAllPoints()
  overviewGrid.frame:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
  oppInstallMsg:ClearAllPoints()
  oppInstallMsg:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
  oppInstallMsg:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -32, CONTENT_TOP)
  if settingsView then
    settingsView:ClearAllPoints()
    settingsView:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 30, SETTINGSVIEW_TOP)
    settingsView:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -20, 14)
  end
end

local function clampListW(w)
  if not frame then return w end
  local maxW = math.max(MIN_LIST_W, frame:GetWidth() - 60 - detailMinWidth)
  return math.max(MIN_LIST_W, math.min(maxW, w))
end

local function setFrameMinWidth(w)
  if not frame then return end
  if frame.SetResizeBounds then frame:SetResizeBounds(w, MIN_HEIGHT)
  elseif frame.SetMinResize then frame:SetMinResize(w, MIN_HEIGHT) end
end

-- listW is always LIST_RATIO of the frame's current width, clamped so the
-- right-hand pane keeps at least detailMinWidth. Called whenever the frame
-- resizes and whenever detailMinWidth itself changes.
function updateListWidth()
  if not frame then return end
  local w = clampListW(math.floor(frame:GetWidth() * LIST_RATIO))
  if w == listW then return end
  listW = w
  local detailW = math.max(1, frame:GetWidth() - listW - 60)
  detail.SetWidth(detailW)
  detailGrid.SetWidth(detailW)
  positionColumns()
end

-- Tab labels change width (the Bags tab grows an "x/y" suffix once bag data
-- loads), so the tab row's real width — and with it detailMinWidth — can
-- only be known after Panel.Refresh sets each tab's text. Raising the
-- frame's own minimum resize width to match means WoW's resize grip simply
-- won't let the window get too small for its own tabs, on top of
-- re-deriving listW immediately if the floor grew.
function recalcDetailMinWidth()
  if not frame then return end
  local total = 0
  for _, b in ipairs(tabButtons) do total = total + b:GetWidth() + 2 end
  detailMinWidth = math.max(MIN_DETAIL_W, total + 46)
  setFrameMinWidth(MIN_LIST_W + 60 + detailMinWidth)
  updateListWidth()
end

local function build()
  EUI_Skin = nil
  if cfg.settings.useEUISkin and EllesmereUI and EllesmereUI.RegisterSkin then
    -- Fires synchronously here: we're a load-on-demand add-on built well
    -- after PLAYER_LOGIN, which is the "register later" case the API docs
    -- call out, so EUI_Skin is already set by the time build() continues.
    EllesmereUI.RegisterSkin("RosterBook", function(skin) EUI_Skin = skin end)
  end

  frame = tryCreate("Frame", "RosterbookPanel", UIParent, "BackdropTemplate")
  -- The same frame Blizzard's own Combined Backpack is built from — real
  -- NineSlice border, flat dialog background, portrait circle top-left and
  -- a native red-X close button — laid over our own flat backdrop, shown
  -- only by the Blizzard theme (see applySettings). Our own tabs/content
  -- still draw on top of this child frame; only the title bar and close
  -- button are replaced by its own (hidden/shown together, below).
  local nativeBorderOk
  listCol.nativeBorder, nativeBorderOk = tryCreate("Frame", nil, frame, "PortraitFrameFlatTemplate")
  if nativeBorderOk then
    listCol.nativeBorder:SetAllPoints(frame)
    listCol.nativeBorder.PortraitContainer.portrait:SetTexture("Interface\\Icons\\INV_Misc_Bag_08")
    listCol.nativeBorder.TitleContainer.TitleText:SetText("RosterBook")
    listCol.nativeBorder.CloseButton:SetScript("OnClick", function() frame:Hide() end)
    -- The template's own backdrop region is mouse-enabled over the whole
    -- window, blocking drag/resize on the real frame underneath; disabling
    -- it on the border itself leaves the CloseButton (its own child) click
    -- still working since child mouse state is independent of the parent's.
    listCol.nativeBorder:EnableMouse(false)
    listCol.nativeBorder:Hide()
  else
    -- Template doesn't exist on this client — nothing to show; applySettings
    -- falls back to the hand-painted border (see BLIZZARD_DIALOG_BACKDROP).
    listCol.nativeBorder = nil
  end
  frame:SetSize(cfg.size[1] or WIDTH, cfg.size[2] or HEIGHT)
  -- Bootstrap value: detailMinWidth is still just MIN_DETAIL_W here (the
  -- tab row isn't built yet), so this gets refined by recalcDetailMinWidth
  -- once it is, and again every refresh after that.
  listW = clampListW(math.floor(frame:GetWidth() * LIST_RATIO))
  frame:SetToplevel(true)
  frame:SetMovable(true)
  frame:SetResizable(true)
  if frame.SetResizeBounds then frame:SetResizeBounds(MIN_WIDTH, MIN_HEIGHT)
  elseif frame.SetMinResize then frame:SetMinResize(MIN_WIDTH, MIN_HEIGHT) end
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", function(self)
    if not cfg.settings.locked then self:StartMoving() end
  end)
  frame:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); savePosition() end)
  frame:SetScript("OnSizeChanged", function()
    if reflowPending then return end
    reflowPending = true
    C_Timer.After(0, function() reflowPending = false; reflow() end)
  end)
  setBackdrop(frame)
  if EUI_Skin then EUI_Skin.Shell(frame) end
  if cfg.point then
    frame:SetPoint(cfg.point[1], UIParent, cfg.point[2], cfg.point[3], cfg.point[4])
  else
    frame:SetPoint("CENTER")
  end

  local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 16, -14)
  title:SetText(ACCENT_HEX .. "RosterBook|r")
  listCol.title = title

  -- A plain "x", not UIPanelCloseButton, so a button-reskinning add-on has
  -- no stock close-button texture of ours to recolour.
  local close = CreateFrame("Button", nil, frame)
  close:SetSize(20, 20)
  close:SetPoint("TOPRIGHT", -6, -6)
  local closeFs = close:CreateFontString(nil, "OVERLAY")
  closeFs:SetFontObject(Fonts.header)
  closeFs:SetPoint("CENTER")
  closeFs:SetText(WHITE .. "x|r")
  close.hl = close:CreateTexture(nil, "HIGHLIGHT")
  close.hl:SetAllPoints()
  close.hl:SetColorTexture(1, 1, 1, 0.1)
  close:SetScript("OnClick", function() frame:Hide() end)
  if EUI_Skin then EUI_Skin.CloseButton(close); closeFs:Hide() end
  listCol.close = close

  local resizeGrip = CreateFrame("Button", nil, frame)
  resizeGrip:SetSize(16, 16)
  resizeGrip:SetPoint("BOTTOMRIGHT", -4, 4)
  resizeGrip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
  resizeGrip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight", "ADD")
  resizeGrip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
  resizeGrip:SetScript("OnMouseDown", function()
    if not cfg.settings.locked then frame:StartSizing("BOTTOMRIGHT") end
  end)
  resizeGrip:SetScript("OnMouseUp", function()
    frame:StopMovingOrSizing()
    cfg.size = { frame:GetWidth(), frame:GetHeight() }
  end)

  settingsButton = CreateFrame("Button", nil, frame)
  settingsButton:SetSize(18, 18)
  settingsButton:SetPoint("RIGHT", close, "LEFT", -2, 0)
  settingsButton:SetNormalTexture("Interface\\Icons\\INV_Misc_Gear_01")
  settingsButton:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
  settingsButton:SetScript("OnClick", function()
    if cfg.tab == "settings" then cfg.tab = lastTab else lastTab = cfg.tab; cfg.tab = "settings" end
    Panel.Refresh()
  end)
  settingsButton:SetScript("OnEnter", function(self) showTooltip(self, "Settings", "Opacity, text size, scale, lock and more.") end)
  settingsButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  -- Icon-only button (the gear), not a labeled one S.Button expects — skip
  -- skinning it so the icon isn't faded out with nothing put in its place.

  -- Left: totals summary first, then sort/filter, then the character list —
  -- same top-to-bottom order as the desktop app's sidebar.
  totalText = frame:CreateFontString(nil, "OVERLAY")
  totalText:SetFontObject(Fonts.row)
  totalText:SetPoint("TOPLEFT", 18, TOTALTEXT_TOP)
  totalText:SetJustifyH("LEFT")

  sortButton = button(frame, "Sort", 120, function()
    local _, i = sortSpec()
    cfg.sort = SORTS[i % #SORTS + 1].key
    Panel.Refresh()
  end)
  sortButton:SetPoint("TOPLEFT", totalText, "BOTTOMLEFT", -4, -10)

  local rescan = button(frame, "Rescan", 80, function() API.Rescan(); Panel.Refresh(true) end)
  rescan:SetPoint("LEFT", sortButton, "RIGHT", 6, 0)

  charList = rowList(frame, listW - 24)
  charList.scroll:SetPoint("TOPLEFT", sortButton, "BOTTOMLEFT", 4, -22)
  charList.scroll:SetPoint("BOTTOMLEFT", 14, 12)
  charList.scroll:SetWidth(listW - 24 - CHAR_GRID_RIGHT_PAD)
  if EUI_Skin and charList.scroll.ScrollBar then EUI_Skin.ScrollBar(charList.scroll.ScrollBar) end

  -- Column headers for the RXP/Gold/mail columns each row's bottom line
  -- shows, anchored at the same fixed x offsets as the row columns
  -- themselves. Positioned (along with the divider and everything on the
  -- right-hand side) by positionColumns(), below, since they all shift
  -- together whenever listW is re-derived.
  listCol.classHeader = frame:CreateFontString(nil, "OVERLAY")
  listCol.classHeader:SetFontObject(Fonts.row)
  listCol.classHeader:SetJustifyH("LEFT")
  listCol.classHeader:SetWordWrap(false)
  listCol.classHeader:SetTextColor(0.6, 0.64, 0.72)
  listCol.classHeader:SetText("Class")

  listCol.nameHeader = frame:CreateFontString(nil, "OVERLAY")
  listCol.nameHeader:SetFontObject(Fonts.row)
  listCol.nameHeader:SetJustifyH("LEFT")
  listCol.nameHeader:SetWordWrap(false)
  listCol.nameHeader:SetTextColor(0.6, 0.64, 0.72)
  listCol.nameHeader:SetText("Name")

  listCol.levelHeader = frame:CreateFontString(nil, "OVERLAY")
  listCol.levelHeader:SetFontObject(Fonts.row)
  listCol.levelHeader:SetJustifyH("RIGHT")
  listCol.levelHeader:SetWordWrap(false)
  listCol.levelHeader:SetTextColor(0.6, 0.64, 0.72)
  listCol.levelHeader:SetText("Level")

  listCol.profHeader = frame:CreateFontString(nil, "OVERLAY")
  listCol.profHeader:SetFontObject(Fonts.row)
  listCol.profHeader:SetJustifyH("LEFT")
  -- Word wrap would push the whole string onto a second line that grows
  -- upward off its BOTTOMLEFT anchor (looking like it floats a row above
  -- everything else) whenever "Profession" doesn't fit the column; clip
  -- it instead of wrapping it.
  listCol.profHeader:SetWordWrap(false)
  listCol.profHeader:SetTextColor(0.6, 0.64, 0.72)
  listCol.profHeader:SetText("Profession")

  listCol.rxpHeader = frame:CreateFontString(nil, "OVERLAY")
  listCol.rxpHeader:SetFontObject(Fonts.row)
  listCol.rxpHeader:SetJustifyH("RIGHT")
  listCol.rxpHeader:SetWordWrap(false)
  listCol.rxpHeader:SetTextColor(0.6, 0.64, 0.72)
  listCol.rxpHeader:SetText("RXP")

  listCol.goldHeader = frame:CreateFontString(nil, "OVERLAY")
  listCol.goldHeader:SetFontObject(Fonts.row)
  listCol.goldHeader:SetJustifyH("RIGHT")
  listCol.goldHeader:SetWordWrap(false)
  listCol.goldHeader:SetTextColor(0.6, 0.64, 0.72)
  listCol.goldHeader:SetText("Gold")

  listCol.mailHeader = frame:CreateFontString(nil, "OVERLAY")
  listCol.mailHeader:SetFontObject(Fonts.row)
  listCol.mailHeader:SetJustifyH("CENTER")
  listCol.mailHeader:SetWordWrap(false)
  listCol.mailHeader:SetTextColor(0.6, 0.64, 0.72)
  listCol.mailHeader:SetText("Mail")

  -- Purely a visual divider — listW isn't user-draggable, so there's
  -- nothing to grab here (see LIST_RATIO/updateListWidth): resize the
  -- whole window instead, which grows or shrinks both panes together.
  -- On its own child frame (not a texture directly on `frame`) so it can
  -- out-rank the native border frame above: a child frame's own layers
  -- always draw above its parent's, regardless of draw-layer, so a plain
  -- texture on `frame` itself would stay hidden under the border's art;
  -- here, created after it, same default level, it wins on tie-break.
  local dividerFrame = CreateFrame("Frame", nil, frame)
  dividerFrame:SetAllPoints(frame) -- keeps the divider's own anchors (below) in `frame`'s own coordinate space
  listCol.divider = dividerFrame:CreateTexture(nil, "ARTWORK")
  listCol.divider:SetColorTexture(THEME.border[1], THEME.border[2], THEME.border[3], 1)
  listCol.divider:SetWidth(1)

  -- Right: tabs, header, content
  tabButtons = {}
  local prev
  for _, t in ipairs(TAB_ORDER) do
    -- Plain text + underline, not UIPanelButtonTemplate, so a button-reskinning
    -- add-on has no stock button texture of ours to recolour. BackdropTemplate
    -- is only actually drawn on by paintTabButton() under the Blizzard theme;
    -- every other theme leaves this backdrop fully transparent.
    local b = tryCreate("Button", nil, frame, "BackdropTemplate")
    b:SetHeight(22)
    if b.SetBackdrop then
      b:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
      b:SetBackdropColor(0, 0, 0, 0)
      b:SetBackdropBorderColor(0, 0, 0, 0)
    end
    b.fs = b:CreateFontString(nil, "OVERLAY")
    b.fs:SetFontObject(Fonts.row)
    b.fs:SetPoint("CENTER")
    b.fs:SetText(t.label)
    b._text = t.label
    b.label = t.label
    b:SetWidth(math.max(48, b.fs:GetStringWidth() + 16))
    b.key = t.key
    b.selected = b:CreateTexture(nil, "OVERLAY")
    b.selected:SetColorTexture(THEME.accent[1], THEME.accent[2], THEME.accent[3], 0.9)
    b.selected:SetPoint("BOTTOMLEFT", 6, 2)
    b.selected:SetPoint("BOTTOMRIGHT", -6, 2)
    b.selected:SetHeight(2)
    b:SetScript("OnClick", function()
      cfg.tab = t.key
      lastTab = t.key
      Panel.Refresh()
    end)
    if prev then b:SetPoint("LEFT", prev, "RIGHT", 2, 0) else b:SetPoint("TOPLEFT", listW + 26, TABS_TOP) end
    prev = b
    if EUI_Skin then EUI_Skin.Tab(b) end
    tabButtons[#tabButtons + 1] = b
  end

  -- detailMinWidth (and, if needed, listW) gets its real value from
  -- recalcDetailMinWidth(), called by Panel.Refresh on the frame's OnShow
  -- below — detail/detailGrid don't exist yet at this point in build().

  -- Name + gold, then subtitle + last-seen, then the level/XP bar — same
  -- order as the desktop app, all above the tab row.
  detailTitle = frame:CreateFontString(nil, "OVERLAY")
  detailTitle:SetFontObject(Fonts.title)
  detailTitle:SetPoint("TOPLEFT", listW + 30, TITLE_TOP)
  detailGold = frame:CreateFontString(nil, "OVERLAY")
  detailGold:SetFontObject(Fonts.row)
  detailGold:SetJustifyH("RIGHT")
  detailGold:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -32, TITLE_TOP - 6)
  detailSub = frame:CreateFontString(nil, "OVERLAY")
  detailSub:SetFontObject(Fonts.row)
  detailSub:SetPoint("TOPLEFT", detailTitle, "BOTTOMLEFT", 0, -3)
  detailSub:SetPoint("RIGHT", detailGold, "LEFT", -10, 0)
  detailSub:SetJustifyH("LEFT")
  detailLastSeen = frame:CreateFontString(nil, "OVERLAY")
  detailLastSeen:SetFontObject(Fonts.row)
  detailLastSeen:SetJustifyH("RIGHT")
  detailLastSeen:SetTextColor(0.6, 0.64, 0.72)
  detailLastSeen:SetPoint("TOPRIGHT", detailGold, "BOTTOMRIGHT", 0, -3)

  progressBar = CreateFrame("Frame", nil, frame)
  progressBar:SetPoint("TOPLEFT", detailSub, "BOTTOMLEFT", 0, -10)
  progressBar:SetPoint("RIGHT", frame, "RIGHT", -32, 0)
  progressBar:SetHeight(32)
  progressBar.bar = CreateFrame("StatusBar", nil, progressBar)
  registerStatusBar(progressBar.bar)
  progressBar.bar:SetHeight(10)
  progressBar.bar:SetPoint("TOPLEFT", 0, 0)
  progressBar.bar:SetPoint("RIGHT", 0, 0)
  progressBar.bar.bg = progressBar.bar:CreateTexture(nil, "BACKGROUND")
  progressBar.bar.bg:SetAllPoints()
  progressBar.bar.bg:SetColorTexture(0, 0, 0, 0.5)
  progressBar.left = progressBar:CreateFontString(nil, "OVERLAY")
  progressBar.left:SetFontObject(Fonts.row)
  progressBar.left:SetJustifyH("LEFT")
  progressBar.left:SetPoint("TOPLEFT", progressBar.bar, "BOTTOMLEFT", 0, -3)
  progressBar.right = progressBar:CreateFontString(nil, "OVERLAY")
  progressBar.right:SetFontObject(Fonts.row)
  progressBar.right:SetJustifyH("RIGHT")
  progressBar.right:SetTextColor(0.6, 0.64, 0.72)
  progressBar.right:SetPoint("TOPRIGHT", progressBar.bar, "BOTTOMRIGHT", 0, -3)

  -- Sits in the gap opened up above (see BASE_TABS_TOP), right under the
  -- "rested" text and right-aligned with the tab row below it, so it reads
  -- as belonging to the tabs/grid rather than the gold/rested header.
  listCol.viewToggle = makeViewToggle(frame)
  listCol.viewToggle:SetPoint("TOPRIGHT", progressBar.right, "BOTTOMRIGHT", 0, -6)

  -- A standing search bar next to the title, not a tab: typing in it
  -- overrides whatever tab is open with cross-character results, like the
  -- desktop app's search field.
  findBox = tryCreate("EditBox", nil, frame, "InputBoxTemplate")
  findBox:SetSize(330, 39) -- 50% bigger than the template's own 220x26
  findBox:SetFontObject(Fonts.row) -- matches the hint text, and scales with it (see autoFontDelta)
  findBox:SetAutoFocus(false)
  -- Anchored off the title's own right edge (not fixed numbers), so it sits
  -- right next to "RosterBook" and shares its vertical centre.
  findBox:SetPoint("LEFT", title, "RIGHT", 18, 0)
  if findBox.SetTextInsets then findBox:SetTextInsets(18, 4, 0, 0) end
  local findIcon = frame:CreateTexture(nil, "OVERLAY")
  findIcon:SetSize(14, 14)
  findIcon:SetTexture("Interface\\Common\\UI-Searchbox-Icon")
  findIcon:SetPoint("LEFT", findBox, "LEFT", 4, 0)
  findHint = frame:CreateFontString(nil, "OVERLAY")
  findHint:SetFontObject(Fonts.row)
  findHint:SetTextColor(0.5, 0.54, 0.6)
  findHint:SetPoint("LEFT", findIcon, "RIGHT", 4, 0)
  -- Clipped to the box's own right edge (not left to grow freely) and never
  -- wrapped, so a bigger box or a bigger auto-scaled font (see
  -- autoFontDelta) never pushes this placeholder text outside the box.
  findHint:SetPoint("RIGHT", findBox, "RIGHT", -6, 0)
  findHint:SetWordWrap(false)
  findHint:SetText("Find an item on any character")
  local function syncFindHint() if findBox:GetText() == "" then findHint:Show() else findHint:Hide() end end
  findBox:SetScript("OnTextChanged", function() syncFindHint(); Panel.Refresh() end)
  findBox:SetScript("OnEscapePressed", function(self) self:SetText(""); self:ClearFocus() end)
  findBox:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
  syncFindHint()
  if EUI_Skin then EUI_Skin.EditBox(findBox, { padInput = true }) end

  overviewGrid = tileGrid(frame)
  overviewGrid.frame:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
  overviewGrid.frame:Hide()

  detail = rowList(frame, frame:GetWidth() - listW - 60)
  detailGrid = sectionList(frame, frame:GetWidth() - listW - 60)
  detailGrid.scroll:Hide()
  if EUI_Skin then
    if detail.scroll.ScrollBar then EUI_Skin.ScrollBar(detail.scroll.ScrollBar) end
    if detailGrid.scroll.ScrollBar then EUI_Skin.ScrollBar(detailGrid.scroll.ScrollBar) end
  end
  settingsView = buildSettingsView()

  -- Shown instead of the Opportunities tab's row list until the desktop
  -- app (RosterbookOpportunities's only possible data source) has synced
  -- at least once.
  oppInstallMsg = CreateFrame("Frame", nil, frame)
  oppInstallMsg:SetPoint("TOPLEFT", frame, "TOPLEFT", listW + 28, CONTENT_TOP)
  oppInstallMsg:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -32, CONTENT_TOP)
  oppInstallMsg:Hide()
  local oppMsgText = oppInstallMsg:CreateFontString(nil, "OVERLAY")
  oppMsgText:SetFontObject(Fonts.row)
  oppMsgText:SetPoint("TOPLEFT", 0, 0)
  oppMsgText:SetPoint("RIGHT", 0, 0)
  oppMsgText:SetJustifyH("LEFT")
  oppMsgText:SetWordWrap(true)
  oppMsgText:SetText(GREY .. "The desktop app hasn't synced yet. Install it, then log in or /reload. Grab it here:|r")
  local oppMsgLink = urlBox(oppInstallMsg, "https://github.com/Brunur/Rosterbook")
  oppMsgLink:SetPoint("TOPLEFT", oppMsgText, "BOTTOMLEFT", 0, -10)
  oppMsgLink:SetPoint("RIGHT", 0, 0)

  positionColumns()

  frame:SetScript("OnShow", function() Panel.Refresh() end)
  frame:Hide()
  applySettings()
end

StaticPopupDialogs = StaticPopupDialogs or {}
StaticPopupDialogs.ROSTERBOOK_FORGET = {
  text = "Remove %s from RosterBook?\n\nLogging in on that character records it again.",
  button1 = YES or "Yes",
  button2 = NO or "No",
  OnAccept = function(_, guid)
    if API.ForgetCharacter(guid) then
      selected = API.GetCurrentGUID()
      Panel.Refresh()
    end
  end,
  timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
}

function Panel.ShowSettings()
  Panel.Show("settings")
end

function Panel.Toggle()
  if not cfg then loadSettings() end
  if not frame then build() end
  if frame:IsShown() then frame:Hide() else frame:Show() end
end

function Panel.Show(tab)
  if not cfg then loadSettings() end
  if not frame then build() end
  if tab then cfg.tab = tab end
  frame:Show()
  Panel.Refresh()
end

-- A load-on-demand add-on's saved variables arrive after its files have run,
-- just before ADDON_LOADED (which fires inside the LoadAddOn call).
local loader = CreateFrame("Frame")
loader:RegisterEvent("ADDON_LOADED")
loader:SetScript("OnEvent", function(self, _, name)
  if name ~= "Rosterbook_UI" then return end
  self:UnregisterEvent("ADDON_LOADED")
  loadSettings()
  selected = cfg.selected
  applyFonts(cfg.settings.fontSize)
end)
API.RegisterCallback(function() Panel.Refresh(true) end)
